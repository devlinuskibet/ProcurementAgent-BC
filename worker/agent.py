"""Loopback procurement gateway. Business Central owns all durable state, workflow transitions and ERP transactions."""
import hashlib
import json
import logging
import os
from contextlib import asynccontextmanager
from datetime import datetime, timedelta, timezone
from pathlib import Path
from threading import Event, Thread
from typing import Literal
from urllib.parse import urlsplit
from uuid import UUID

import uvicorn
from fastapi import BackgroundTasks, FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel, Field
from starlette.middleware.trustedhost import TrustedHostMiddleware

from activity import activity_logger, recent_events, record_event, start_activity_log, worker_log_config
from bc import BC, BCError, literal
from extraction import EvidenceError, document_text, encoded, llm_enabled
from stages import EVALUATORS, decision, order_state

ROOT = Path(__file__).resolve().parents[1]
TASKS = "procureTasks"
def recover_claims(stop):
    """A 202 callback may precede a crash. BC retains the claim and its version across worker restarts."""
    while not stop.wait(60):
        cutoff = datetime.now(timezone.utc) - timedelta(minutes=10)
        try:
            bc = BC()
            # Restrict the scan to abandoned states and old modification times on the server.
            for state in ("Queued", "Processing"):
                rows = bc.rows(TASKS, {"$filter": f"status eq '{state}' and modifiedAt lt {cutoff.isoformat()}",
                                      "$select": "id,status,modifiedAt"})
                for row in rows:
                    if stop.is_set():
                        return
                    process_task(row["id"], abandoned_version=row["@odata.etag"])
        except (BCError, ValueError):
            log.warning("Unable to inspect abandoned BC tasks; will retry.")
            record_event("Recovery could not read the BC queue. The worker will retry.", level="WARNING")


@asynccontextmanager
async def lifespan(application):
    """BC is the durable queue. The watchdog only recovers old tasks; scheduled callbacks normally dispatch immediately."""
    activity_handler = start_activity_log()
    record_event("Worker started. Listening for Business Central procurement tasks.")
    stop = Event()
    recovery = Thread(target=recover_claims, args=(stop,), daemon=True)
    recovery.start()
    try:
        yield
    finally:
        stop.set()
        record_event("Worker stopping.")
        activity_logger.removeHandler(activity_handler)
        activity_handler.close()


app = FastAPI(title="Umoja SACCO Procurement", version="1.0", lifespan=lifespan)
app.add_middleware(TrustedHostMiddleware, allowed_hosts=["127.0.0.1", "localhost", "[::1]", "testserver"])
app.mount("/sample_docs", StaticFiles(directory=ROOT / "sample_docs"), name="sample documents")
app.mount("/portal-assets", StaticFiles(directory=ROOT / "portal"), name="portal assets")
log = logging.getLogger("uvicorn.error")


@app.middleware("http")
async def local_origin(request: Request, call_next):
    """Browser forms run with the worker's Windows privileges. Accept browser mutations only from this local portal."""
    origin = request.headers.get("origin")
    if request.method not in ("GET", "HEAD", "OPTIONS") and origin and origin != str(request.base_url).rstrip("/"):
        return JSONResponse({"detail": "Open the portal on this local worker to submit a change."}, status_code=403)
    return await call_next(request)


@app.exception_handler(BCError)
async def bc_error(request, exc):
    """Preserve meaningful validation/concurrency errors without giving the browser Windows credentials."""
    route = request.scope.get("route")
    record_event(f"BC returned HTTP {exc.status} during {request.method} {getattr(route, 'path', 'portal request')}.",
                 level="ERROR" if exc.status >= 500 else "WARNING")
    return JSONResponse({"detail": str(exc)}, status_code=exc.status if 400 <= exc.status < 600 else 502)


class Webhook(BaseModel):
    # AL may send a brace-wrapped GUID. Pydantic normalizes it before the authoritative OData GET.
    taskSystemId: UUID


class Requisition(BaseModel):
    branchCode: Literal["HQ", "NAKURU", "MOMBASA"]
    request: str = Field(min_length=1, max_length=4000)


class DeliveryLine(BaseModel):
    lineNo: int = Field(gt=0)
    quantity: float = Field(ge=0, le=1e10, allow_inf_nan=False)


class Delivery(BaseModel):
    referenceNo: str = Field(min_length=1, max_length=20)
    deliveryNote: str = Field(min_length=1, max_length=120)
    lines: list[DeliveryLine] = Field(min_length=1, max_length=500)


class Review(BaseModel):
    # A non-wildcard revision is required even if the operator and service are running on the same workstation.
    etag: str = Field(min_length=1, max_length=256)


class Intervention(Review):
    note: str = Field(min_length=1, max_length=1024)


def process_task(record, abandoned_version=None):
    """Duplicate webhook deliveries race on the queued ETag. Only the winner can persist a result for its claim."""
    bc = BC()
    try:
        task = bc.get(TASKS, record)
        if task["status"] == "Queued":
            claimed = bc.patch(TASKS, record, task["@odata.etag"], {"status": "Processing"})
            if not claimed.get("@odata.etag"):
                claimed = bc.get(TASKS, record)
        elif task["status"] == "Processing" and task["@odata.etag"] == abandoned_version:
            # Evaluation has no document side effects. Concurrent recoveries can compute but only one ETag can win.
            claimed = task
        else:
            return
        record_event("Evaluating procurement evidence.", task=claimed)
        try:
            result = EVALUATORS[claimed["stage"]](bc, claimed, json.loads(claimed["inboundContextJson"]))
        except EvidenceError as exc:
            result = decision(str(exc), [], alert=True)
        except Exception as exc:
            log.exception("Evaluation failed on task %s", record)
            result = {"status": "Failed", "errorMessage": str(exc)[:500] or "Evaluation failed."}
        bc.patch(TASKS, record, claimed["@odata.etag"], result)
        # Emit a transition only after BC accepts the conditional update.
        status = result["status"]
        outcome = {"InterventionRequired": "Intervention required. Open Reviews to inspect the evidence.",
                   "PendingReview": "Evaluation complete. The proposal is ready for human approval.",
                   "Failed": "Evaluation failed. Open the task or worker diagnostics for details."}
        severity = {"Failed": "ERROR", "InterventionRequired": "WARNING"}
        record_event(outcome.get(status, status), level=severity.get(status, "INFO"), task=claimed)
    except BCError as exc:
        if exc.status not in (409, 412):
            log.exception("Could not claim or complete task %s", record)
            record_event(f"Worker could not read or update task {record} in BC (HTTP {exc.status}).", level="ERROR")


@app.post("/webhook/procure-task", status_code=202)
def webhook(payload: Webhook, background: BackgroundTasks):
    """Acknowledge promptly so the BC scheduled session does not wait on PDF extraction or a model invocation."""
    background.add_task(process_task, str(payload.taskSystemId))
    record_event(f"Received BC webhook for {payload.taskSystemId}.")
    return {"accepted": True}


@app.get("/")
def portal():
    """Serve the UI from the API origin so the browser never negotiates SSPI or holds company credentials."""
    return FileResponse(ROOT / "portal" / "index.html")


# Browser history, bookmarks and reloads enter through ordinary HTTP routes. Each
# page loads its own workspace inside the same local, Windows-authenticated gateway.
for page_path in ("/requisition", "/quotes", "/receiving", "/invoice", "/reviews", "/records", "/logs"):
    app.add_api_route(page_path, portal, methods=["GET"], include_in_schema=False)


@app.get("/api/portal/logs")
def portal_logs():
    """Serve recent operational events even when BC is offline. This endpoint only reads the local activity file."""
    return JSONResponse({"events": recent_events()}, headers={"Cache-Control": "no-store"})


@app.get("/api/health")
def health():
    """Probe the custom API as well as company resolution. Distinguish configured extraction from local built-in rules."""
    bc = BC()
    local = urlsplit(os.environ["LLM_BASE_URL"]).hostname in ("127.0.0.1", "::1", "localhost")
    data = {"company": bc.company, "runtime": "LOCAL" if local or not llm_enabled() else "CLOUD_HYBRID",
            "extractor": os.environ["LLM_MODEL"] if llm_enabled() else "built-in document rules"}
    try:
        bc.rows("items", {"$select": "id", "$top": 1})
        return {**data, "bcConnected": True}
    except BCError as exc:
        return {**data, "bcConnected": False, "error": str(exc)}


@app.get("/api/portal/overview")
def overview():
    """Read ERP master data and document ledgers live so changes made in the BC client appear on refresh."""
    bc = BC()
    items, vendors = bc.lookup_items(), bc.lookup_vendors()
    orders, invoices = bc.lookup_purchase_orders(), bc.lookup_purchase_invoices()
    states = bc.rows(TASKS, {"$select": "status"})
    return {"items": items, "vendors": vendors, "purchaseOrders": orders, "purchaseInvoices": invoices,
            "kpis": {"pendingReview": sum(t["status"] == "PendingReview" for t in states),
                     "interventions": sum(t["status"] == "InterventionRequired" for t in states),
                     "purchaseOrders": len(orders), "purchaseInvoices": len(invoices)}}


@app.get("/api/portal/tasks")
def tasks():
    """Return evidence, current state and @odata.etag together so the review card identifies the exact version approved."""
    return BC().rows(TASKS, {"$orderby": "entryNo desc"})


@app.get("/api/portal/purchase-orders/{number}/lines")
def order_lines(number: str):
    """Expose the effective confirmed balance for the form while retaining the separately posted BC quantity."""
    try:
        _, lines, received, _ = order_state(BC(), number)
    except EvidenceError as exc:
        raise HTTPException(404, str(exc)) from exc
    return [{**r, "postedQuantityReceived": r["quantityReceived"], "quantityReceived": received[n]} for n, r in lines.items()]


@app.get("/api/portal/items")
def portal_items():
    """Read stock for the requisition form without querying the purchase ledgers."""
    return BC().lookup_items()


@app.get("/api/portal/purchase-orders")
def portal_orders():
    """Fill order selectors from one BC lookup on the receiving and invoice pages."""
    return BC().lookup_purchase_orders()


def submit(bc, stage, context, branch, reference="", vendor=""):
    """One insert persists all input evidence. BC schedules dispatch in that transaction, avoiding uncommitted GUID lookups."""
    task = bc.create(TASKS, {"stage": stage, "branchCode": branch, "referenceNo": reference, "vendorNo": vendor,
                             "inboundContextJson": encoded(context)})
    record_event("Submission saved to the BC queue.", task=task)
    return task


@app.post("/api/portal/stage1/requisition", status_code=201)
def stage_one(payload: Requisition):
    """Keep the request verbatim for comparing parsed intent with the branch's original words."""
    if not payload.request.strip():
        raise HTTPException(422, "Enter a branch request.")
    return submit(BC(), "Requisition", payload.model_dump(), payload.branchCode)


def upstream_branch(bc, reference, stage):
    """Copy branch identity from an executed upstream record. API callers cannot change branches inside a document chain."""
    rows = bc.rows(TASKS, {"$filter": "createdBcDocumentNo eq " + literal(reference)})
    for row in rows:
        if row["stage"] == stage and row["status"] == "Executed":
            return row["branchCode"]
    if stage == "Sourcing3Quote" and bc.lookup_purchase_orders(reference):
        return "HQ"  # A BC order created outside the portal has no staging branch.
    raise HTTPException(422, "Choose a valid approved upstream reference in this company.")


def attachment(file, extensions):
    """Persist the extracted source, original filename and digest in BC. Reject unsupported or unreadable uploads before enqueue."""
    name = Path(file.filename or "").name
    if Path(name).suffix.lower() not in extensions:
        raise HTTPException(422, "Unsupported supplier document type.")
    data = file.file.read(5 * 1024**2 + 1)
    if not data or len(data) > 5 * 1024**2:
        raise HTTPException(422, "Each document must be nonempty and at most 5 MiB.")
    try:
        text = document_text(name, data)
    except Exception as exc:
        raise HTTPException(422, f"Cannot read {name} as a supported document.") from exc
    if not text.strip() or len(text) > 125000:
        raise HTTPException(422, f"{name} needs selectable text, up to 125,000 characters.")
    return {"name": name, "sha256": hashlib.sha256(data).hexdigest(), "text": text}


@app.post("/api/portal/stage2/upload-quotes", status_code=201)
def stage_two(referenceNo: str = Form(min_length=1, max_length=20), files: list[UploadFile] = File()):
    """Stage all three bids as one immutable comparison input. Vendor identity comes from each document's contents."""
    if len(files) != 3:
        raise HTTPException(422, "Upload exactly three supplier quotes.")
    bc = BC()
    branch = upstream_branch(bc, referenceNo, "Requisition")
    return submit(bc, "Sourcing3Quote", {"documents": [attachment(f, {".pdf", ".xlsx"}) for f in files]}, branch, referenceNo)


@app.post("/api/portal/stage3/receive", status_code=201)
def stage_three(payload: Delivery):
    """Preserve the physical delivery note and counts for variance review before changing any PO line."""
    if not payload.deliveryNote.strip():
        raise HTTPException(422, "Enter the supplier delivery-note reference.")
    bc = BC()
    return submit(bc, "GoodsReceiving", payload.model_dump(), upstream_branch(bc, payload.referenceNo, "Sourcing3Quote"), payload.referenceNo)


@app.post("/api/portal/stage4/upload-invoice", status_code=201)
def stage_four(referenceNo: str = Form(min_length=1, max_length=20), file: UploadFile = File()):
    """Limit invoice intake to PDF so CU and line evidence remain attributable to the submitted tax document."""
    bc = BC()
    return submit(bc, "Invoice3WayMatch", {"document": attachment(file, {".pdf"})},
                  upstream_branch(bc, referenceNo, "Sourcing3Quote"), referenceNo)


def reviewed(bc, record, expected, etag):
    """BC bound actions also lock/recheck in AL. Reject stale browser tabs before submitting the action."""
    row = bc.get(TASKS, record)
    if row["@odata.etag"] != etag:
        raise HTTPException(412, "This task changed. Refresh and review the latest evidence.")
    if row["status"] != expected:
        raise HTTPException(409, f"Expected {expected}. The task is {row['status']}.")
    return row


@app.post("/api/portal/tasks/{record}/approve")
def approve(record: UUID, payload: Review):
    """Only an explicit reviewer request may call the atomic ERP document executor."""
    bc = BC()
    reviewed(bc, record, "PendingReview", payload.etag)
    bc.action(TASKS, record, "ApproveAndExecuteStage", payload.etag)
    task = bc.get(TASKS, record)
    record_event(f"Approval executed in BC. Reference {task['createdBcDocumentNo']}.", task=task)
    return task


@app.post("/api/portal/tasks/{record}/intervene")
def intervene(record: UUID, payload: Intervention):
    """Save the human note under If-Match, then requeue that exact revision via the AL bound action."""
    bc = BC()
    reviewed(bc, record, "InterventionRequired", payload.etag)
    if not payload.note.strip():
        raise HTTPException(422, "Enter the reviewer's justification.")
    saved = bc.patch(TASKS, record, payload.etag, {"humanOverrideNote": payload.note.strip()})
    if not saved.get("@odata.etag"):
        saved = bc.get(TASKS, record)
        if saved["humanOverrideNote"] != payload.note.strip():
            raise HTTPException(412, "Another reviewer edited the reply.")
    bc.action(TASKS, record, "SubmitInterventionReply", saved["@odata.etag"])
    record_event("Reviewer reply submitted. BC requeued the task for evaluation.", task=saved)
    return bc.get(TASKS, record)


if __name__ == "__main__":
    # SSPI inherits the interactive Windows identity. Binding only loopback keeps that authority local to the workstation.
    uvicorn.run(app, host="127.0.0.1", port=int(os.getenv("PORT", "8030")), log_config=worker_log_config())

