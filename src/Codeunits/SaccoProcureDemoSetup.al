// This company-specific marker makes the accounting bootstrap and each opening balance
// durable in BC. Inventory can change after day one, so today's balance cannot identify a retry.
table 50401 "GC Procure Seed Marker"
{
    DataClassification = CustomerContent;
    fields
    {
        // INITIALIZE marks the setup transaction. Item numbers identify independent journals.
        field(1; Code; Code[20]) { }
        // Retain the original quantity so a conflicting retry cannot silently revalue inventory.
        field(2; Quantity; Decimal) { }
    }
    keys { key(PK; Code) { Clustered = true; } }
}

// The explicit bootstrap POST precedes master creation. Standard field validation for
// Vendor."No." reads Purchases & Payables Setup before an API page reaches OnInsertRecord.
page 50407 "GC Procure Demo Setup API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'demoSetup';
    EntitySetName = 'demoSetups';
    SourceTable = "GC Procure Seed Marker";
    SourceTableView = where(Code = const('INITIALIZE'));
    // SystemId addresses the BC entity independently of its marker code or SQL key layout.
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    ModifyAllowed = false;
    DeleteAllowed = false;
    layout
    {
        area(content)
        {
            repeater(Markers)
            {
                // An immutable GUID lets the client read the committed company-specific receipt.
                field(id; Rec.SystemId) { Editable = false; }
                // Only the single setup operation is addressable from this endpoint.
                field(code; Rec.Code) { }
            }
        }
    }

    // Keeping the marker and setup changes in the same AL transaction enables a safe retry
    // after either an OData timeout or a failed setup validation.
    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    var
        Setup: Codeunit "GC Procure Demo Setup";
    begin
        Rec.TestField(Code, 'INITIALIZE');
        Setup.Initialize();
        exit(true);
    end;
}

// This routine supports only the named demonstration company and the named sample SKUs
// and suppliers. All operational data and posting validations stay in BC's standard tables.
codeunit 50404 "GC Procure Demo Setup"
{
    // Setup is invoked explicitly by the seeder, never by opening a page or installing the app.
    procedure Initialize()
    var
        CompanyInit: Codeunit "Company-Initialize";
        GLSetup: Record "General Ledger Setup";
        CompanyInfo: Record "Company Information";
        StockLocation: Record Location;
        UOM: Record "Unit of Measure";
    begin
        CheckCompany();
        CompanyInit.InitSetupTables();
        GLSetup.Get();
        if GLSetup."LCY Code" = '' then begin
            GLSetup.Validate("LCY Code", 'KES');
            GLSetup.Modify(true);
        end;
        GLSetup.TestField("LCY Code", 'KES');
        CompanyInfo.Get();
        if CompanyInfo.Name = '' then begin
            CompanyInfo.Validate(Name, 'Umoja SACCO Ltd');
            CompanyInfo.Modify(true);
        end;
        if not UOM.Get('PCS') then begin
            UOM.Code := 'PCS';
            UOM.Description := 'Pieces';
            UOM.Insert(true);
        end;
        if not StockLocation.Get('HQ') then begin
            StockLocation.Code := 'HQ';
            StockLocation.Name := 'Umoja SACCO head office';
            StockLocation.Insert(true);
        end;
        SetupNumbering();
        SetupAccountsAndGroups();
        SetupSourceCodes();
    end;

    // Do not silently provision these objects in another tenant company selected by an operator.
    local procedure CheckCompany()
    begin
        if CompanyName() <> 'Umoja SACCO Ltd' then
            Error('This demo setup is restricted to Umoja SACCO Ltd.');
    end;

    // Each series uses its own prefix so posted numbers and unposted document numbers
    // cannot accidentally overlap. Existing company series always take precedence.
    local procedure SetupNumbering()
    var
        PurchSetup: Record "Purchases & Payables Setup";
        InvtSetup: Record "Inventory Setup";
    begin
        PurchSetup.Get();
        if PurchSetup."Vendor Nos." = '' then
            PurchSetup.Validate("Vendor Nos.", NewSeries('GC-VEND', 'GCV00001', true));
        if PurchSetup."Order Nos." = '' then
            PurchSetup.Validate("Order Nos.", NewSeries('GC-ORDER', 'GCPO00001', false));
        if PurchSetup."Invoice Nos." = '' then
            PurchSetup.Validate("Invoice Nos.", NewSeries('GC-INVOICE', 'GCPI00001', false));
        if PurchSetup."Posted Invoice Nos." = '' then
            PurchSetup.Validate("Posted Invoice Nos.", NewSeries('GC-POSTED-INV', 'GCIV00001', false));
        if PurchSetup."Posted Receipt Nos." = '' then
            PurchSetup.Validate("Posted Receipt Nos.", NewSeries('GC-RECEIPT', 'GCRC00001', false));
        PurchSetup.Modify(true);
        InvtSetup.Get();
        if InvtSetup."Item Nos." = '' then begin
            InvtSetup.Validate("Item Nos.", NewSeries('GC-ITEM', 'GCI00001', true));
            InvtSetup.Modify(true);
        end;
    end;

    // The No. Series engine allocates document numbers under its own transaction locks.
    // Only master series allow the explicit stable business keys in the supplier documents.
    local procedure NewSeries(SeriesCode: Code[20]; FirstNo: Code[20]; Manual: Boolean): Code[20]
    var
        Series: Record "No. Series";
        SeriesLine: Record "No. Series Line";
    begin
        if not Series.Get(SeriesCode) then begin
            Series.Code := SeriesCode;
            Series.Description := 'Umoja procurement demo ' + SeriesCode;
            Series."Default Nos." := true;
            Series."Manual Nos." := Manual;
            Series.Insert(true);
            SeriesLine.Validate("Series Code", SeriesCode);
            SeriesLine."Line No." := 10000;
            SeriesLine.Validate("Starting No.", FirstNo);
            SeriesLine.Validate("Increment-by No.", 1);
            SeriesLine.Insert(true);
        end;
        exit(SeriesCode);
    end;

    // A positive adjustment and a purchase have different ledger counterparts. Use named,
    // dedicated demo accounts. Preserve any existing account balance and account configuration.
    local procedure EnsureAccount(AccountNo: Code[20]; AccountName: Text[100]; BalanceSheet: Boolean)
    var
        Account: Record "G/L Account";
    begin
        if Account.Get(AccountNo) then
            exit;
        Account.Validate("No.", AccountNo);
        Account.Validate(Name, AccountName);
        if BalanceSheet then
            Account.Validate("Income/Balance", Account."Income/Balance"::"Balance Sheet")
        else
            Account.Validate("Income/Balance", Account."Income/Balance"::"Income Statement");
        Account.Insert(true);
    end;

    // Use a separate posting combination for the sample invoice's illustrative 16% VAT.
    // The company can retain other purchase/stock/tax groups alongside this demonstration.
    local procedure SetupAccountsAndGroups()
    var
        GenBus: Record "Gen. Business Posting Group";
        GenProd: Record "Gen. Product Posting Group";
        VatBus: Record "VAT Business Posting Group";
        VatProd: Record "VAT Product Posting Group";
        VatSetup: Record "VAT Posting Setup";
        VendorGroup: Record "Vendor Posting Group";
        StockGroup: Record "Inventory Posting Group";
    begin
        EnsureAccount('GC-INVENTORY', 'Demo inventory at cost', true);
        EnsureAccount('GC-INV-ADJ', 'Demo inventory adjustments', false);
        EnsureAccount('GC-PURCHASES', 'Demo procurement expense', false);
        EnsureAccount('GC-PAYABLES', 'Demo vendor payables', true);
        EnsureAccount('GC-VAT-IN', 'Demo input VAT', true);
        if not VatBus.Get('GC-DOMESTIC') then begin
            VatBus.Code := 'GC-DOMESTIC';
            VatBus.Description := 'Demo domestic purchases';
            VatBus.Insert(true);
        end;
        if not VatProd.Get('GC-STD16') then begin
            VatProd.Code := 'GC-STD16';
            VatProd.Description := 'Demo standard 16% VAT';
            VatProd.Insert(true);
        end;
        if not VatSetup.Get(VatBus.Code, VatProd.Code) then begin
            VatSetup.Validate("VAT Bus. Posting Group", VatBus.Code);
            VatSetup.Validate("VAT Prod. Posting Group", VatProd.Code);
            VatSetup.Validate("VAT Identifier", 'GC16');
            VatSetup.Validate("VAT %", 16);
            VatSetup.Validate("Purchase VAT Account", 'GC-VAT-IN');
            VatSetup.Insert(true);
        end;
        if not GenBus.Get('GC-LOCAL') then begin
            GenBus.Code := 'GC-LOCAL';
            GenBus.Description := 'Demo Kenyan suppliers';
            GenBus.Validate("Def. VAT Bus. Posting Group", VatBus.Code);
            GenBus.Insert(true);
        end;
        if not GenProd.Get('GC-GOODS') then begin
            GenProd.Code := 'GC-GOODS';
            GenProd.Description := 'Demo SACCO equipment and supplies';
            GenProd.Validate("Def. VAT Prod. Posting Group", VatProd.Code);
            GenProd.Insert(true);
        end;
        if not VendorGroup.Get('GC-VENDOR') then begin
            VendorGroup.Code := 'GC-VENDOR';
            VendorGroup.Validate("Payables Account", 'GC-PAYABLES');
            VendorGroup.Insert(true);
        end;
        if not StockGroup.Get('GC-STOCK') then begin
            StockGroup.Code := 'GC-STOCK';
            StockGroup.Description := 'Demo SACCO opening stock';
            StockGroup.Insert(true);
        end;
        EnsureGenPosting('', GenProd.Code);
        EnsureGenPosting(GenBus.Code, GenProd.Code);
        EnsureInventoryPosting('HQ', StockGroup.Code);
        EnsureInventoryPosting('', StockGroup.Code);
    end;

    // Journals have a blank business posting group, whereas purchase lines carry the vendor's group.
    local procedure EnsureGenPosting(Business: Code[20]; Product: Code[20])
    var
        GenPosting: Record "General Posting Setup";
    begin
        if GenPosting.Get(Business, Product) then
            exit;
        GenPosting.Validate("Gen. Bus. Posting Group", Business);
        GenPosting.Validate("Gen. Prod. Posting Group", Product);
        GenPosting.Validate("Purch. Account", 'GC-PURCHASES');
        GenPosting.Validate("Direct Cost Applied Account", 'GC-PURCHASES');
        GenPosting.Validate("Inventory Adjmt. Account", 'GC-INV-ADJ');
        GenPosting.Insert(true);
    end;

    // The inventory ledger resolves the asset account by the combination of location and stock group.
    local procedure EnsureInventoryPosting(LocationCode: Code[10]; StockGroup: Code[20])
    var
        Posting: Record "Inventory Posting Setup";
    begin
        if Posting.Get(LocationCode, StockGroup) then
            exit;
        Posting.Validate("Location Code", LocationCode);
        Posting.Validate("Invt. Posting Group Code", StockGroup);
        Posting.Validate("Inventory Account", 'GC-INVENTORY');
        Posting.Insert(true);
    end;

    // Supply identifiable source codes even in a company never opened in the graphical client.
    local procedure SetupSourceCodes()
    var
        Source: Record "Source Code";
        SourceSetup: Record "Source Code Setup";
    begin
        if not Source.Get('GC-OPEN') then begin
            Source.Code := 'GC-OPEN';
            Source.Description := 'Umoja demo opening inventory';
            Source.Insert(true);
        end;
        if not SourceSetup.Get() then
            SourceSetup.Insert(true);
        if SourceSetup."Item Journal" = '' then
            SourceSetup.Validate("Item Journal", Source.Code);
        if SourceSetup."Inventory Post Cost" = '' then
            SourceSetup.Validate("Inventory Post Cost", Source.Code);
        SourceSetup.Modify(true);
    end;

    // BC's table trigger creates item-specific PCS conversion rows when the base unit
    // is validated after inserting the item. Only the five seeded items receive these defaults.
    procedure ItemDefaults(var Item: Record Item)
    begin
        if not IsDemoItem(Item."No.") then
            exit;
        CheckCompany();
        Item.Validate("Inventory Posting Group", 'GC-STOCK');
        Item.Validate("Gen. Prod. Posting Group", 'GC-GOODS');
        Item.Validate("VAT Prod. Posting Group", 'GC-STD16');
        if Item."Base Unit of Measure" = '' then
            Item.Validate("Base Unit of Measure", 'PCS');
    end;

    // Vendors carry the business-side posting groups, so a PO inherits accounting context from BC.
    procedure VendorDefaults(var Vendor: Record Vendor)
    begin
        if not (Vendor."No." in ['V-KE001', 'V-KE002', 'V-KE003', 'V-KE004']) then
            exit;
        CheckCompany();
        Vendor.Validate("Vendor Posting Group", 'GC-VENDOR');
        Vendor.Validate("Gen. Bus. Posting Group", 'GC-LOCAL');
        Vendor.Validate("VAT Bus. Posting Group", 'GC-DOMESTIC');
    end;

    // Explicit identities bound the opening-stock action to the installed demonstration assets.
    local procedure IsDemoItem(ItemNo: Code[20]): Boolean
    begin
        exit(ItemNo in ['SACCO-PRT01', 'SACCO-BIO01', 'SACCO-ATM01', 'SACCO-CAM01', 'SACCO-UPS01']);
    end;

    // Post one item-journal movement at HQ. Lock the item before checking the marker
    // so simultaneous requests cannot post the same balance. The marker for zero-quantity
    // items also prevents a later run from confusing operational receipts with opening stock.
    procedure OpeningStock(var Item: Record Item; Quantity: Decimal)
    var
        Marker: Record "GC Procure Seed Marker";
        Jnl: Record "Item Journal Line";
        PostLine: Codeunit "Item Jnl.-Post Line";
        Expected: Decimal;
    begin
        CheckCompany();
        case Item."No." of
            'SACCO-PRT01': Expected := 3;
            'SACCO-BIO01': Expected := 0;
            'SACCO-ATM01': Expected := 12;
            'SACCO-CAM01': Expected := 1;
            'SACCO-UPS01': Expected := 2;
            else Error('Only the five demonstration items accept an opening balance.');
        end;
        if Quantity <> Expected then
            Error('The specified demo opening balance for %1 is %2.', Item."No.", Expected);
        Item.LockTable();
        Item.Get(Item."No.");
        if Marker.Get(Item."No.") then begin
            Marker.TestField(Quantity, Quantity);
            exit;
        end;
        if Item.ExistsItemLedgerEntry() then
            Error('%1 already has item ledger entries. Reconcile its opening balance in Business Central.', Item."No.");
        if Quantity > 0 then begin
            Jnl.Init();
            Jnl.Validate("Entry Type", Jnl."Entry Type"::"Positive Adjmt.");
            Jnl.Validate("Posting Date", WorkDate());
            Jnl.Validate("Document No.", 'GC-OPEN-' + Item."No.");
            Jnl.Validate("Item No.", Item."No.");
            Jnl.Validate("Location Code", 'HQ');
            Jnl.Validate(Quantity, Quantity);
            Jnl.Validate("Unit Amount", Item."Last Direct Cost");
            Jnl.Validate("Source Code", 'GC-OPEN');
            PostLine.RunWithCheck(Jnl);
        end;
        Marker.Code := Item."No.";
        Marker.Quantity := Quantity;
        Marker.Insert(true);
    end;
}
