"""Deterministic decision rules. Each proposal is evidence for a human reviewer, and only AL creates documents."""
import json
import os
import re
from decimal import Decimal
from bc import literal
from extraction import EvidenceError, encoded, number, parse_document, request_lines


def decision(reason, rows, proposal=None, *, alert=False, vendor="", confidence=None, **audit):
    """Preserve exception evidence after override. Scores express extraction/rule completeness, not statistical probabilities."""
    ready = proposal is not None
    return {"status": "PendingReview" if ready else "InterventionRequired", "agentReasoning": reason[:2048],
            "comparisonAuditJson": encoded({"rows": rows, **audit}), "proposedActionJson": encoded(proposal or {}),
            "confidenceScore": confidence if confidence is not None else (0.98 if ready else 0.65),
            "complianceAlert": alert, "vendorNo": vendor, "errorMessage": ""}


def line_map(lines, *, costs=False):
    """A unique SKU per supplier line makes like-for-like comparisons possible. Reject duplicates instead of dropping them."""
    if not isinstance(lines, list) or not lines:
        raise EvidenceError("The document contains no identifiable item lines.")
    result = {}
    for row in lines:
        if not isinstance(row, dict):
            raise EvidenceError("Malformed document line.")
        sku = str(row.get("itemNo") or "").strip().upper()
        if not sku or sku in result:
            raise EvidenceError("Item numbers must be present and unique on this document.")
        result[sku] = {"itemNo": sku, "quantity": number(row.get("quantity"))}
        if costs:
            result[sku]["unitCost"] = number(row.get("unitCost"), zero=True)
    return result


def requisition(bc, task, ctx):
    """Split demand against the HQ location FlowField. The external portion alone counts toward the demo purchase ceiling."""
    catalog = {i["no"]: i for i in bc.lookup_items() if not i["blocked"]}
    note = task["humanOverrideNote"].strip()
    try:
        lines = line_map(request_lines(ctx["request"], list(catalog.values())))
    except EvidenceError:
        if not note:
            raise
        lines = line_map(request_lines(note, list(catalog.values())))
    rows, external = [], []
    estimate = Decimal(0)
    for sku, line in lines.items():
        if sku not in catalog:
            raise EvidenceError(f"{sku} is unknown or blocked in BC280.")
        item = catalog[sku]
        available = max(Decimal(0), Decimal(str(item["hqInventory"])))
        transfer = min(available, line["quantity"])
        needed = line["quantity"] - transfer
        baseline = number(item["lastDirectCost"], zero=True)
        rows.append({"itemNo": sku, "requested": line["quantity"], "hqAvailable": available,
                     "fromHq": transfer, "externalPurchase": needed, "unitCostKES": baseline})
        if needed:
            if baseline == 0:
                raise EvidenceError(f"Set a historical cost for {sku} before checking the budget.")
            external.append({"itemNo": sku, "quantity": needed})
            estimate += needed * baseline
    limit = number(json.loads(os.environ["BRANCH_BUDGETS"])[task["branchCode"]])
    excess = estimate > limit
    why = f"External purchase estimate KES {estimate:,.2f} against the {task['branchCode']} ceiling of KES {limit:,.2f}."
    if excess:
        why += " Budget exception acknowledged." if note else " A budget exception needs a reviewer reply."
    return decision(why, rows, {"lines": external, "allocation": rows} if not excess or note else None,
                    alert=excess, estimatedKES=estimate, budgetKES=limit)


def sourcing(bc, task, ctx):
    """Require three distinct active BC vendors quoting the entire approved external basket in identical quantities."""
    reference = task["referenceNo"]
    upstream = bc.rows("procureTasks", {"$filter": "createdBcDocumentNo eq " + literal(reference)})
    req = next((r for r in upstream if r["stage"] == "Requisition" and r["status"] == "Executed"), None)
    if not req:
        raise EvidenceError("Select an executed requisition as the RFQ reference.")
    if bc.related("Sourcing3Quote", reference):
        raise EvidenceError("This requisition already has an approved purchase order.")
    needs = line_map(json.loads(req["proposedActionJson"])["lines"])
    items, vendors = bc.lookup_items(), bc.lookup_vendors()
    catalog = {i["no"]: i for i in items if not i["blocked"]}
    active = {v["no"] for v in vendors if str(v["blocked"]).strip() in ("", "_x0020_", "None")}
    bids, rows = {}, []
    alert = False
    for doc in ctx["documents"]:
        bid = parse_document(doc, items, vendors)
        vendor = bid.get("vendorNo")
        if vendor not in active or vendor in bids:
            raise EvidenceError("Three different, unblocked BC vendors must submit quotes.")
        lines = line_map(bid.get("lines"), costs=True)
        if lines.keys() != needs.keys() or any(lines[k]["quantity"] != needs[k]["quantity"] for k in needs):
            raise EvidenceError(f"{vendor} did not quote the complete approved quantities.")
        total = Decimal(0)
        for sku, line in lines.items():
            if sku not in catalog:
                raise EvidenceError(f"Item {sku} is unknown or blocked.")
            last = number(catalog[sku]["lastDirectCost"])
            variance = (line["unitCost"] - last) * 100 / last
            high = variance > 5
            alert |= high
            total += line["unitCost"] * line["quantity"]
            rows.append({"vendorNo": vendor, "itemNo": sku, "quantity": line["quantity"], "quotedKES": line["unitCost"],
                         "historicalKES": last, "variancePct": round(variance, 3), "over5Pct": high,
                         "deliveryDays": bid.get("deliveryDays"), "source": doc["name"]})
        bids[vendor] = (total, list(lines.values()))
    if len(bids) != 3:
        raise EvidenceError("A complete comparison requires exactly three supplier quotes.")
    winner = min(bids, key=lambda v: (bids[v][0], v))
    total, lines = bids[winner]
    paused = alert and not task["humanOverrideNote"].strip()
    reason = f"{winner} submitted the lowest complete bid at KES {total:,.2f}."
    if alert:
        reason += " At least one quoted price exceeds historical cost by more than 5%."
        reason += " Review the variance and reply before approval." if paused else " Reviewer justification is recorded."
    return decision(reason, rows, None if paused else {"vendorNo": winner, "lines": lines}, vendor=winner, alert=alert,
                    totalsKES={v: entry[0] for v, entry in bids.items()}, winningVendor=winner)


def order_state(bc, reference):
    """Combine posted quantities with executed confirmations. Staged receipt quantities have not yet posted to the item ledger."""
    orders = bc.lookup_purchase_orders(reference)
    if len(orders) != 1:
        raise EvidenceError("Purchase order was not found in this company.")
    lines = {int(r["lineNo"]): r for r in bc.lookup_purchase_lines(reference) if r["type"] == "Item"}
    received = {n: Decimal(str(r["quantityReceived"])) for n, r in lines.items()}
    billed = {n: Decimal(0) for n in lines}
    for stage in ("GoodsReceiving", "Invoice3WayMatch"):
        for task in bc.related(stage, reference):
            for row in json.loads(task["proposedActionJson"])["lines"]:
                n = row["lineNo"]
                if n not in lines:
                    continue
                qty = Decimal(str(row["quantity"]))
                if stage == "GoodsReceiving":
                    received[n] = max(received[n], qty + Decimal(str(row["receivedBefore"])))
                else:
                    billed[n] += qty
    for n, r in lines.items():
        billed[n] = max(billed[n], Decimal(str(r.get("quantityInvoiced", 0))))
    return orders[0], lines, received, billed


def receiving(bc, task, ctx):
    """Compare every outstanding item line, including omissions, before accepting partial deliveries or capping an over-delivery."""
    order, lines, received, _ = order_state(bc, task["referenceNo"])
    quantities = {int(r["lineNo"]): number(r["quantity"], zero=True) for r in ctx["lines"]}
    if len(quantities) != len(ctx["lines"]) or quantities.keys() - lines.keys():
        raise EvidenceError("Delivery note contains repeated or unknown PO line numbers.")
    for old in bc.related("GoodsReceiving", task["referenceNo"]):
        if json.loads(old["inboundContextJson"])["deliveryNote"].strip().casefold() == ctx["deliveryNote"].strip().casefold():
            raise EvidenceError("This delivery note has already been confirmed.")
    audit, proposal, variance = [], [], False
    for n, row in lines.items():
        outstanding = max(Decimal(0), Decimal(str(row["quantity"])) - received[n])
        qty = quantities.get(n, Decimal(0))
        accepted = min(outstanding, qty)
        variance |= qty != outstanding
        audit.append({"lineNo": n, "itemNo": row["no"], "outstanding": outstanding, "delivered": qty,
                      "accepted": accepted, "excess": qty - accepted})
        if accepted:
            proposal.append({"lineNo": n, "itemNo": row["no"], "quantity": accepted, "receivedBefore": received[n]})
    ready = proposal and (not variance or task["humanOverrideNote"].strip())
    why = "Delivery quantities match the outstanding PO." if not variance else "Delivery differs from the PO. Only accepted units up to the outstanding quantity can be confirmed."
    if not proposal:
        why = "There are no outstanding delivered units to confirm."
    return decision(why, audit, {"lines": proposal, "deliveryNote": ctx["deliveryNote"]} if ready else None,
                    vendor=order["buyFromVendorNo"], alert=variance or not proposal)


def invoice(bc, task, ctx):
    """A reviewer cannot waive a missing CU, vendor mismatch, price difference or unconfirmed quantity with an override note."""
    order, lines, received, billed = order_state(bc, task["referenceNo"])
    doc = parse_document(ctx["document"], bc.lookup_items(), bc.lookup_vendors())
    vendor = order["buyFromVendorNo"]
    cu = str(doc.get("cuInvoiceNo") or "").strip()
    issues = []
    # Syntactic CU presence check only. There is no external KRA verification service in this local integration.
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9/-]{5,34}", cu) or not re.search(r"\d", cu):
        issues.append("Missing or malformed eTIMS CU invoice number")
    elif not re.search(r"(?<![A-Za-z0-9])" + re.escape(cu) + r"(?![A-Za-z0-9])", ctx["document"]["text"], re.I):
        # A plausible model-generated identifier is insufficient evidence for a supplier invoice.
        issues.append("CU invoice number does not appear in the uploaded supplier document")
    if doc.get("vendorNo") != vendor:
        issues.append("Supplier differs from the purchase order")
    if any(i["vendorInvoiceNo"] == cu and i["buyFromVendorNo"] == vendor for i in bc.lookup_purchase_invoices()):
        issues.append("Supplier CU already exists on a purchase invoice")
    audit, proposal = [], []
    for sku, row in line_map(doc.get("lines"), costs=True).items():
        matches = [(n, r) for n, r in lines.items() if r["no"] == sku]
        if len(matches) != 1:
            issues.append(f"{sku} does not identify one PO line")
            continue
        n, po = matches[0]
        cost = Decimal(str(po["directUnitCost"]))
        available = received[n] - billed[n]
        match = row["quantity"] == available and row["unitCost"] == cost and available > 0
        audit.append({"itemNo": sku, "poLine": n, "poCost": cost, "invoiceCost": row["unitCost"],
                      "received": received[n], "previouslyBilled": billed[n], "invoiceQty": row["quantity"], "matched": match})
        if not match:
            issues.append(f"{sku} price or quantity differs from the unbilled confirmed delivery")
        proposal.append({**row, "lineNo": n})
    invoice_lines = {r["lineNo"] for r in proposal}
    if any(received[n] > billed[n] and n not in invoice_lines for n in lines):
        issues.append("Invoice omits a confirmed unbilled PO line")
    return decision(". ".join(issues) + ". Submit corrected evidence." if issues else "PO prices, confirmed delivery and supplier invoice agree. CU is present.",
                    audit, None if issues else {"cuInvoiceNo": cu, "lines": proposal}, alert=bool(issues), vendor=vendor,
                    cuInvoiceNo=cu, kraPin=doc.get("kraPin"), source=ctx["document"]["name"])


EVALUATORS = {"Requisition": requisition, "Sourcing3Quote": sourcing, "GoodsReceiving": receiving, "Invoice3WayMatch": invoice}

