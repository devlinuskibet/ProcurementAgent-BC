# Umoja SACCO procurement portal

Open the portal on the BC280 workstation. The overview shows the next action for work in progress. Each stage has its own page, and the BC review monitor acts on the same staging records. Operations use the Windows identity running the worker. [Procurement portal](http://127.0.0.1:8030/) · [BC review monitor](http://localhost:8080/BC280/?company=Umoja%20SACCO%20Ltd&page=50406)

## Run locally

1. Open this directory in VS Code with the AL extension. Publish with the supplied BC280 launch profile. It opens page 50406 in Umoja SACCO Ltd.
2. In **Extension Management**, open **Greencom SACCO Procurement AI** and enable **Allow HttpClient Requests**. BC280 needs Task Scheduler enabled and its HTTP allowlist must permit 127.0.0.1. Run the worker on the BC service-tier machine.
3. Run the commands below in a PowerShell session signed in as the authorized BC user. For a fresh installation, create the environment with `py -3.11 -m venv .venv` and copy `worker\.env.example` to `worker\.env` if the latter is absent.

```powershell
.\.venv\Scripts\python.exe -m pip install -r worker\requirements.txt
.\.venv\Scripts\python.exe worker\seed_sacco_demo.py
.\.venv\Scripts\python.exe worker\agent.py
```

The seeder initializes Umoja's demo accounting settings, purchase number series, posting groups, sample 16% VAT setup, PCS and HQ. It posts opening stock through item journals. Each SKU receives a durable opening-balance marker, including the zero-stock scanner. Repeating the seed preserves later stock movements. Use `--documents-only` to regenerate the PDF and Excel fixtures independently.

The worker resolves the company by name and uses SSPI under the current Windows identity. Keep its listener on loopback. The supplied samples work with the built-in extractor. For less structured input, configure the desired OpenAI-compatible endpoint, key and deployed model in `worker\.env`. The model receives extracted document text and relevant catalogue data. The example includes local Ollama and vLLM settings. Restart the worker after configuration changes.

## Walk through the four stages

After submitting a stage, open its task using the link in the confirmation message. Review the comparison and proposed action, reply to any intervention, then approve when the task is ready. The completed task links to the next stage with the correct REQ or purchase order selected. To resume existing work, use the overview or open your purchase order from **BC records**.

| Stage | Reviewer input | Expected evidence |
| --- | --- | --- |
| Requisition | Submit the Nakuru preset and approve its allocation. | Five printers and one scanner requested. Three printers can come from HQ. The external purchase estimate is KES 63,800. |
| Three quotes | Use the executed REQ reference. Upload the three files beginning with `Quote_` in `sample_docs`. | Six bid lines. Rift Valley quotes KES 27,200 per printer against KES 24,500 historical cost. A reviewer must acknowledge the variance before approving Mfano’s KES 62,900 bid. |
| Receiving | Select the resulting PO and enter a unique delivery-note reference with two printers and one scanner. | Approval records a GRN and updates **Qty. to Receive**. Delivery differences require review. The audit retains excess units. |
| Invoice match | Select the same PO and upload `Invoice_Mfano_eTIMS_Valid.pdf`. | Matching prices, confirmed units and CU number `004092817000018492` allow the reviewer to create an unposted BC purchase invoice. |

Stage 1 records a stock allocation recommendation. Transfer orders and reservations are separate store operations. Stage 3 confirms delivered units for matching. Posting the receipt and invoice remains a separate accounting action in BC. The CU check validates presence and format from the supplier document. Verification with KRA would require a separate integration.

The configurable demonstration spending ceilings are KES 500,000 for HQ and KES 250,000 each for Nakuru and Mombasa. The portal and BC monitor use the same executor. If a task changes during review, refresh to retrieve its current ETag and evidence.

## Watch logs in VS Code

1. Choose **Terminal → Run Task → Watch procurement logs** to follow submissions, BC webhooks, evaluations, interventions, and approvals.
2. Choose **Watch all procurement logs** to also open the HTTP access log and worker diagnostics in split terminals. Use **Ctrl+C** to stop a watcher.

The portal’s Logs page shows the latest 200 worker events as they arrive, with an event-level filter and links to the related tasks. Earlier approvals remain visible in **Reviews → History** in Business Central. [Live worker logs](http://127.0.0.1:8030/logs)

## Verify

```powershell
Invoke-RestMethod http://127.0.0.1:8030/api/health
.\.venv\Scripts\python.exe -m unittest discover -s worker -v
```

A failed webhook is visible on the BC staging record. Check the worker, the per-extension HTTP permission and the server’s loopback allowlist. The worker also checks for abandoned queued or processing tasks older than ten minutes.
