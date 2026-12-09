"""Regression checks for approval boundaries that would otherwise require mutating a live BC purchase ledger."""
import copy
import json
import unittest
from pathlib import Path
from unittest.mock import Mock

from extraction import document_text
from stages import invoice, receiving, requisition, sourcing

DOCS = Path(__file__).resolve().parents[1] / "sample_docs"
REQUEST = "Please supply 5 Epson thermal receipt printers (SACCO-PRT01) and 1 SecuGen fingerprint scanner (SACCO-BIO01) for our Nakuru branch."


def document(path):
    """Exercise the real PDF/XLSX extractor so supplier fixture changes cannot silently invalidate the demo."""
    return {"name": path.name, "text": document_text(path.name, path.read_bytes())}


class EvidenceRules(unittest.TestCase):
    def setUp(self):
        """The mock supplies BC reads only. None of the four evaluators should ever issue an ERP document write."""
        self.bc = Mock()
        self.items = [{"no": i, "description": d, "lastDirectCost": c, "hqInventory": q, "blocked": False}
                      for i, d, c, q in [("SACCO-PRT01", "Printer", 24500, 3), ("SACCO-BIO01", "Scanner", 14800, 0)]]
        self.bc.lookup_items.return_value = self.items
        self.bc.lookup_vendors.return_value = [{"no": f"V-KE00{i}", "name": str(i), "blocked": " "} for i in range(1, 5)]
        self.task = {"branchCode": "NAKURU", "humanOverrideNote": "", "referenceNo": "PO-1"}
        req = requisition(self.bc, self.task, {"request": REQUEST})
        self.need = json.loads(req["proposedActionJson"])["lines"]
        self.bc.rows.return_value = [{**req, "status": "Executed", "stage": "Requisition"}]
        self.bc.related.return_value = []
        self.bc.lookup_purchase_orders.return_value = [{"buyFromVendorNo": "V-KE001"}]
        self.bc.lookup_purchase_invoices.return_value = []
        self.bc.lookup_purchase_lines.return_value = [
            {"lineNo": i * 10000, "no": r["itemNo"], "type": "Item", "quantity": r["quantity"],
             "quantityReceived": 0, "directUnitCost": c} for i, (r, c) in enumerate(zip(self.need, [24200, 14500]), 1)]

    def test_quote_variance_and_approved_price(self):
        """The expensive losing bid must still trigger intervention. Its override must never replace the winning unit cost."""
        self.assertEqual([r["quantity"] for r in self.need], [2, 1])
        ctx = {"documents": [document(p) for p in sorted(DOCS.glob("Quote_*"))]}
        result = sourcing(self.bc, self.task, ctx)
        self.assertEqual(result["status"], "InterventionRequired")
        self.assertTrue(result["complianceAlert"])
        self.assertEqual(len(json.loads(result["comparisonAuditJson"])["rows"]), 6)
        self.task["humanOverrideNote"] = "Reviewed losing quote variance."
        result = sourcing(self.bc, self.task, ctx)
        self.assertTrue(result["complianceAlert"])
        self.assertEqual(result["vendorNo"], "V-KE001")
        self.assertEqual(json.loads(result["proposedActionJson"])["lines"][0]["unitCost"], 24200)

    def test_match_requires_confirmed_units_and_cu_even_after_reply(self):
        """Delivered quantities come from executed confirmations; pending receiving proposals cannot authorize a payable."""
        self.task["humanOverrideNote"] = "Checked by reviewer."
        ctx = {"document": document(DOCS / "Invoice_Mfano_eTIMS_Valid.pdf")}
        self.assertEqual(invoice(self.bc, self.task, ctx)["status"], "InterventionRequired")
        receipt = receiving(self.bc, self.task, {"deliveryNote": "DN-A", "lines": [
            {"lineNo": 10000, "quantity": 2}, {"lineNo": 20000, "quantity": 1}]})
        self.bc.related.side_effect = lambda stage, ref: [receipt] if stage == "GoodsReceiving" else []
        good = invoice(self.bc, self.task, ctx)
        self.assertEqual(good["status"], "PendingReview")
        self.assertEqual(json.loads(good["proposedActionJson"])["cuInvoiceNo"], "004092817000018492")
        for old, new in [("CU Invoice No:", "Other No:"), ("24200.00", "24201.00"), ("| 2 |", "| 1 |")]:
            changed = copy.deepcopy(ctx)
            changed["document"]["text"] = changed["document"]["text"].replace(old, new)
            self.assertEqual(invoice(self.bc, self.task, changed)["status"], "InterventionRequired")

    def test_delivery_exception_caps_accepted_quantity(self):
        """A human can accept a short delivery. Excess physical units are documented separately from the PO receipt."""
        ctx = {"deliveryNote": "DN-B", "lines": [{"lineNo": 10000, "quantity": 3}]}
        self.assertEqual(receiving(self.bc, self.task, ctx)["status"], "InterventionRequired")
        self.task["humanOverrideNote"] = "Accept two printers, return excess, scanner outstanding."
        result = receiving(self.bc, self.task, ctx)
        self.assertTrue(result["complianceAlert"])
        self.assertEqual(json.loads(result["proposedActionJson"])["lines"][0]["quantity"], 2)


if __name__ == "__main__":
    unittest.main()
