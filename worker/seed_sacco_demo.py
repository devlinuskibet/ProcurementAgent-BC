"""Create the Umoja demonstration masters in BC and the suppliers' four source documents.

Run with --documents-only to regenerate the attachments independently of BC availability.
The default mode writes to the company resolved by the shared SSPI client. Inventory in
BC28 is a FlowField over posted entries. The dedicated AL item action owns the posting
transaction and remembers opening balances, so rerunning this script after a receipt
does not reset operational stock. Supplier documents deliberately carry the same item
codes and quantities across formats to allow an exact three-way reconciliation.
"""

import argparse
from datetime import date, timedelta
from pathlib import Path

from openpyxl import Workbook
from openpyxl.styles import Alignment, Font, PatternFill
from reportlab.lib import colors
from reportlab.lib.pagesizes import A4
from reportlab.pdfgen.canvas import Canvas


DOCS = Path(__file__).resolve().parents[1] / "sample_docs"

# Business keys are recognizable on supplier forms. OData calls that mutate an existing
# record use its SystemId, which survives number changes and fits BC's GUID action route.
VENDORS = [
    ("V-KE001", "Mfano Office & IT Supplies Ltd", "14 Enterprise Road", "Nairobi"),
    ("V-KE002", "Rift Valley Tech Solutions", "27 Kenyatta Avenue", "Nakuru"),
    ("V-KE003", "Savannah Biometrics & Security", "8 Moi Avenue", "Mombasa"),
    ("V-KE004", "Nairobi Stationery & ATM Rolls Ltd", "32 Kirinyaga Road", "Nairobi"),
]
ITEMS = [
    ("SACCO-PRT01", "Epson TM-T20III Thermal Receipt Printer", 24500, 3),
    ("SACCO-BIO01", "SecuGen Hamster Pro 20 Fingerprint Scanner", 14800, 0),
    ("SACCO-ATM01", "80mm Thermal ATM Paper Rolls (Box of 50)", 6200, 12),
    ("SACCO-CAM01", "Hikvision 8-Ch Branch CCTV NVR Kit", 48000, 1),
    ("SACCO-UPS01", "APC Back-UPS 1100VA Branch Teller Unit", 16500, 2),
]


def supply_lines(prices):
    """Mirror the residual requirement after 3 of the 5 requested printers come from HQ."""
    return [
        (ITEMS[0][0], ITEMS[0][1], 2, prices[0]),
        (ITEMS[1][0], ITEMS[1][1], 1, prices[1]),
    ]


def render_pdf(path, vendor, reference, prices, days, invoice=False):
    """Draw selectable text in reading order so pypdf and a human see identical evidence.

    Numeric values use ungrouped digits on detail rows. The CU number is always a
    string because converting it to a number would remove its significant leading zeros
    before BC validates the supplier's Vendor Invoice No.
    """
    number, name, address, city = vendor
    issued = date.today()
    navy = colors.HexColor("#163a42")
    moss = colors.HexColor("#096957" if number == VENDORS[0][0] else "#704321")
    muted = colors.HexColor("#405a60")
    page = Canvas(str(path), pagesize=A4)
    width, height = A4
    page.setTitle(f"{reference} | {name}")
    page.setAuthor(name)

    def label(x, y, value, size=10, font="Helvetica", color=navy):
        """Use absolute placement for the details; each text operation is a PDF text run."""
        page.setFillColor(color)
        page.setFont(font, size)
        page.drawString(x, y, str(value))

    # Supplier identity and form purpose remain distinct when printed in grayscale.
    page.setFillColor(moss)
    page.rect(0, height - 145, width, 145, stroke=0, fill=1)
    label(42, height - 46, name, 18, "Helvetica-Bold", colors.white)
    label(42, height - 67, f"{address}, {city}, Kenya", 10, color=colors.white)
    title = "Supplier tax invoice" if invoice else "Supplier quotation"
    label(42, height - 116, title, 28, "Helvetica-Bold", colors.white)

    # Explicit supplier and document identifiers allow the reviewer to inspect the
    # same metadata used by the worker, without reading a filename or inferring a vendor.
    label(42, 659, "PREPARED FOR", 9, "Helvetica-Bold", moss)
    label(42, 637, "Umoja SACCO Ltd", 16, "Helvetica-Bold")
    label(42, 617, "Branch operations / Procurement office", 10, color=muted)
    label(340, 660, f"Vendor No: {number}")
    label(340, 642, f"Document No: {reference}")
    label(340, 624, f"Date: {issued.isoformat()}")
    if invoice:
        label(42, 577, "KRA PIN: P051234567X", 11, "Helvetica-Bold")
        label(42, 557, "CU Invoice No: 004092817000018492", 11, "Helvetica-Bold")
    else:
        label(42, 577, f"Delivery Days: {days}", 11, "Helvetica-Bold")
        label(42, 557, f"Quote valid through: {(issued + timedelta(days=30)).isoformat()}")

    # A single selectable run per data row retains its three column relationships
    # under extraction. Descriptions and extended amounts sit outside the parsed run.
    page.setFillColor(colors.HexColor("#e4eeea"))
    page.rect(42, 513, width - 84, 26, stroke=0, fill=1)
    label(51, 522, "Item No   |   Quantity   |   Unit Cost (KES)", 10, "Helvetica-Bold")
    label(431, 522, "Amount (KES)", 10, "Helvetica-Bold")
    subtotal = 0
    for idx, (code, description, qty, price) in enumerate(supply_lines(prices)):
        y = 487 - idx * 66
        label(51, y, f"{code} | {qty} | {price:.2f}", 12, "Courier-Bold")
        label(51, y - 19, description, 10, color=muted)
        label(431, y, f"{qty * price:,.2f}", 12, "Helvetica-Bold")
        page.setStrokeColor(colors.HexColor("#d6e0df"))
        page.line(42, y - 32, width - 42, y - 32)
        subtotal += qty * price

    # BC's price comparison uses net direct unit cost. Explicitly separate illustrative
    # tax from those figures to keep a PDF total out of the proposed PO unit price.
    vat = subtotal * 16 // 100
    for idx, (caption, amount) in enumerate([
        ("Subtotal excl. VAT", subtotal), ("Illustrative VAT (16%)", vat),
        ("Total incl. VAT", subtotal + vat),
    ]):
        y = 351 - idx * 23
        label(299, y, caption, 10)
        label(431, y, f"{amount:,.2f}", 12, "Helvetica-Bold")

    label(42, 226, "SUPPLY TERMS", 9, "Helvetica-Bold", moss)
    terms = ("Payment within 30 days of acceptance." if invoice else
             "Delivery to the nominated SACCO branch after order confirmation.")
    label(42, 204, terms, 10)
    label(42, 186, "Currency: Kenyan shilling (KES). Unit rates exclude VAT.", 10)
    label(42, 60, "Demonstration document for the Umoja SACCO procurement workflow.", 9, color=muted)
    label(42, 44, "Sample supplier data. No payment due.", 9, color=muted)
    page.save()


def render_workbook(path):
    """Keep each XLSX value in a typed cell so extraction preserves decimals and quantity.

    A non-formula numeric rate is available even to readers that cannot recalculate
    workbooks. Summary values are likewise populated for data_only readers.
    """
    code, name, address, city = VENDORS[1]
    book = Workbook()
    sheet = book.active
    sheet.title = "Quotation"
    rows = [
        [name], [f"{address}, {city}, Kenya"], ["Supplier quotation"], [],
        ["Vendor No", code], ["Document No", "RVT-Q-2914"],
        ["Date", date.today().isoformat()], ["Prepared for", "Umoja SACCO Ltd"],
        ["Delivery Days", 5], ["Currency", "KES"], [],
        ["Item No", "Quantity", "Unit Cost (KES)", "Amount (KES)", "Description"],
    ]
    subtotal = 0
    for item, description, qty, price in supply_lines((27200, 14700)):
        rows.append([item, qty, price, qty * price, description])
        subtotal += qty * price
    vat = subtotal * 16 // 100
    rows.extend([[], ["Subtotal excl. VAT", None, None, subtotal],
                 ["Illustrative VAT (16%)", None, None, vat],
                 ["Total incl. VAT", None, None, subtotal + vat], [],
                 ["Demonstration document. Sample supplier data. No payment due."]])
    for row in rows:
        sheet.append(row)
    # Use print-friendly bands and freeze the column captions while reviewing a bid.
    for row in (1, 2, 3, 20):
        sheet.merge_cells(start_row=row, start_column=1, end_row=row, end_column=5)
    for row_num in (1, 2, 3, 12):
        for cell in sheet[row_num]:
            cell.fill = PatternFill("solid", fgColor="163A42")
            cell.font = Font(name="Calibri", color="FFFFFF",
                             bold=row_num != 2, size=18 if row_num == 1 else 12)
            cell.alignment = Alignment(vertical="center", horizontal="left")
        sheet.row_dimensions[row_num].height = 31 if row_num == 1 else 23
    for col, width in zip("ABCDE", (26, 23, 22, 22, 52)):
        sheet.column_dimensions[col].width = width
    for row in (13, 14, 16, 17, 18):
        for col in ("C", "D"):
            sheet[f"{col}{row}"].number_format = "#,##0.00"
    sheet.sheet_view.showGridLines = False
    sheet.freeze_panes = "A13"
    sheet.sheet_properties.pageSetUpPr.fitToPage = True
    sheet.page_setup.orientation = "landscape"
    sheet.page_setup.fitToWidth = 1
    sheet.print_area = "A1:E20"
    book.save(path)


def generate_documents():
    """Generate the bounded fixtures relative to the project root from any directory."""
    DOCS.mkdir(exist_ok=True)
    render_pdf(DOCS / "Quote_Mfano_IT_Supplies.pdf", VENDORS[0], "MFT-Q-1082",
               (24200, 14500), 3)
    render_workbook(DOCS / "Quote_RiftValley_Tech.xlsx")
    render_pdf(DOCS / "Quote_Savannah_Biometrics.pdf", VENDORS[2], "SBS-Q-4302",
               (24750, 14600), 4)
    render_pdf(DOCS / "Invoice_Mfano_eTIMS_Valid.pdf", VENDORS[0], "MFT-TI-18492",
               (24200, 14500), 3, invoice=True)
    print(f"Generated four supplier documents in {DOCS}")


def ensure_record(bc, entity, payload, key_field="no"):
    """Use the requested business key for discovery and keep existing master data intact.

    A concurrent invocation may insert the row between the GET and POST. Re-read by
    its unique business key on an error, preserving the original exception if creation
    failed. Vendor and item numbers and the one setup code are program-owned literals.
    """
    lookup = {"$filter": f"{key_field} eq '{payload[key_field]}'"}
    matches = bc.rows(entity, lookup)
    if matches:
        return matches[0]
    try:
        bc.create(entity, payload)
    except Exception:
        matches = bc.rows(entity, lookup)
        if not matches:
            raise
        return matches[0]
    return bc.rows(entity, lookup)[0]


def seed_company():
    """Resolve Umoja through SSPI and let BC perform the UOM, posting and stock validation.

    HttpNegotiateAuth negotiates with BC as the current Windows logon, normally
    LINUS\\LINZS on the demo workstation. No service password belongs in seed data.
    Passing the returned @odata.etag to the bound action detects
    concurrent modifications between reading the item and supplying its opening stock.
    """
    from bc import BC

    bc = BC()
    print(f"Seeding company {bc.company_id()}")
    # BC validates vendor and item posting setup when master records are created.
    # A company-scoped marker owns the setup transaction so a retry after a timeout
    # sees the same committed configuration before submitting any supplier or item.
    ensure_record(bc, "demoSetups", {"code": "INITIALIZE"}, key_field="code")
    for code, name, address, city in VENDORS:
        payload = {"no": code, "name": name, "address": address, "city": city}
        if code == "V-KE001":
            payload["vatRegistrationNo"] = "P051234567X"
        ensure_record(bc, "vendors", payload)
        print(f"Vendor ready: {code}")
    for code, desc, cost, _ in ITEMS:
        ensure_record(bc, "items", {"no": code, "description": desc,
                                     "lastDirectCost": cost, "unitCost": cost})
        print(f"Item master ready: {code}")

    # A new company can accept item masters before finance has configured posting
    # groups. Complete master creation first so a missing account cannot hide later
    # items from the portal. Refresh the ETag immediately before each stock action.
    failures = []
    for code, _, _, quantity in ITEMS:
        item = bc.rows("items", {"$filter": f"no eq '{code}'"})[0]
        # Calling the AL action even for zero makes the initial no-stock decision
        # durable. BC's seed marker, not the current inventory, makes a retry safe.
        try:
            bc.action("items", item["id"], "SeedOpeningStock", item["@odata.etag"],
                      {"quantity": quantity})
            print(f"Opening balance ready: {code}")
        except Exception as exc:
            failures.append(f"{code}: {exc}")
    if failures:
        raise SystemExit("BC could not apply every opening balance. Review the item "
                         "posting setup and permissions shown in the BC errors, then "
                         "rerun the seeder.\n" + "\n".join(failures))


def main():
    """Separate portable fixture generation from authenticated company writes."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--documents-only", action="store_true",
                        help="Generate PDFs and workbook without contacting BC.")
    args = parser.parse_args()
    generate_documents()
    if not args.documents_only:
        seed_company()


if __name__ == "__main__":
    main()
