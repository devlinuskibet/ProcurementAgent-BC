// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50400 "GC Procure Task API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'procureTask';
    EntitySetName = 'procureTasks';
    SourceTable = "GC Procure Staging";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    DeleteAllowed = false;
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC Entry No. value using the portal contract.
                field(entryNo; Rec."Entry No.") { Editable = false; }
                // Recovery reads the BC timestamp to identify abandoned worker claims after a workstation restart.
                field(modifiedAt; Rec.SystemModifiedAt) { Editable = false; }
                // Expose the BC Stage value using the portal contract.
                field(stage; Rec."Stage") {  }
                // Expose the BC Status value using the portal contract.
                field(status; Rec."Status") {  }
                // Expose the BC Branch Code value using the portal contract.
                field(branchCode; Rec."Branch Code") {  }
                // Expose the BC Reference No. value using the portal contract.
                field(referenceNo; Rec."Reference No.") {  }
                // Expose the BC Vendor No. value using the portal contract.
                field(vendorNo; Rec."Vendor No.") {  }
                // Expose the BC Confidence Score value using the portal contract.
                field(confidenceScore; Rec."Confidence Score") {  }
                // Expose the BC Compliance Alert value using the portal contract.
                field(complianceAlert; Rec."Compliance Alert") {  }
                // Expose the BC Agent Reasoning value using the portal contract.
                field(agentReasoning; Rec."Agent Reasoning") {  }
                // Expose the BC Human Override Note value using the portal contract.
                field(humanOverrideNote; Rec."Human Override Note") {  }
                // Expose the BC Created BC Document No. value using the portal contract.
                field(createdBcDocumentNo; Rec."Created BC Document No.") { Editable = false; }
                // Expose the BC Error Message value using the portal contract.
                field(errorMessage; Rec."Error Message") {  }
                // Track presence separately so sparse OData PATCH preserves omitted Inbound evidence.
                field(inboundContextJson; Inbound) { 
                    trigger OnValidate()
                    begin
                        InboundChanged := true;
                    end;
                 }
                // Track presence separately so sparse OData PATCH preserves omitted Audit evidence.
                field(comparisonAuditJson; Audit) { 
                    trigger OnValidate()
                    begin
                        AuditChanged := true;
                    end;
                 }
                // Track presence separately so sparse OData PATCH preserves omitted Proposal evidence.
                field(proposedActionJson; Proposal) { 
                    trigger OnValidate()
                    begin
                        ProposalChanged := true;
                    end;
                 }
            }
        }
    }

    var
        Inbound, Audit, Proposal: Text;
        InboundChanged, AuditChanged, ProposalChanged: Boolean;

    // OData serializes Text as JSON strings. Hydrate on GET so consumers never need a binary media endpoint.
    trigger OnAfterGetRecord()
    begin
        Inbound := Rec.ReadBlobText(Rec.FieldNo("Inbound Context JSON"));
        Audit := Rec.ReadBlobText(Rec.FieldNo("Comparison Audit JSON"));
        Proposal := Rec.ReadBlobText(Rec.FieldNo("Proposed Action JSON"));
    end;

    // DelayedInsert collects all request fields before scheduling the newly persisted Queued entry.
    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    begin
        Rec.TestField(Status, Rec.Status::Queued);
        SavePayloads();
        exit(true);
    end;

    // Only the claim and worker-result transitions may arrive via PATCH. Approval and requeue have dedicated actions.
    trigger OnModifyRecord(): Boolean
    begin
        if (Rec.Stage <> xRec.Stage) or (Rec."Reference No." <> xRec."Reference No.") or (Rec."Branch Code" <> xRec."Branch Code") then
            Error('Stage, branch and upstream reference are immutable.');
        case xRec.Status of
            Rec.Status::Queued: Rec.TestField(Status, Rec.Status::Processing);
            Rec.Status::Processing:
                if not (Rec.Status in [Rec.Status::InterventionRequired, Rec.Status::PendingReview, Rec.Status::Failed]) then
                    Error('Invalid worker result.');
            Rec.Status::InterventionRequired: Rec.TestField(Status, Rec.Status::InterventionRequired);
            else Error('This task is closed to worker updates.');
        end;
        SavePayloads();
        exit(true);
    end;

    // Write only fields present in this request. A status-only result cannot erase a large comparison matrix.
    local procedure SavePayloads()
    begin
        if InboundChanged then
            Rec.WriteBlobText(Rec.FieldNo("Inbound Context JSON"), Inbound);
        if AuditChanged then
            Rec.WriteBlobText(Rec.FieldNo("Comparison Audit JSON"), Audit);
        if ProposalChanged then
            Rec.WriteBlobText(Rec.FieldNo("Proposed Action JSON"), Proposal);
    end;

    // The status lock inside the executor serializes simultaneous approvals from the monitor and the portal.
    [ServiceEnabled]
    procedure ApproveAndExecuteStage(var ActionContext: WebServiceActionContext)
    var
        Executor: Codeunit "GC Procure Stage Executor";
    begin
        Executor.ExecuteApprovedStage(Rec);
        Respond(ActionContext);
    end;

    // A committed note is the input to a new worker run. The modify subscriber observes exactly this transition.
    [ServiceEnabled]
    procedure SubmitInterventionReply(var ActionContext: WebServiceActionContext)
    var
        SeenVersion: BigInteger;
    begin
        SeenVersion := Rec.SystemRowVersion;
        Rec.LockTable();
        Rec.Get(Rec."Entry No.");
        if Rec.SystemRowVersion <> SeenVersion then
            Error('Task changed. Refresh the review.');
        Rec.TestField(Status, Rec.Status::InterventionRequired);
        Rec.TestField("Human Override Note");
        Rec.Status := Rec.Status::Queued;
        Rec.Modify(true);
        Respond(ActionContext);
    end;

    // Return the GUID URL of the updated entity to OData clients.
    local procedure Respond(var Context: WebServiceActionContext)
    begin
        Context.SetObjectType(ObjectType::Page);
        Context.SetObjectId(Page::"GC Procure Task API");
        Context.AddEntityKey(Rec.FieldNo(SystemId), Rec.SystemId);
        Context.SetResultCode(WebServiceActionResultCode::Updated);
    end;
}

// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50401 "GC Procure Item API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'item';
    EntitySetName = 'items';
    SourceTable = "Item";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    DeleteAllowed = false;
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC No. value using the portal contract.
                field(no; Rec."No.") {  }
                // Expose the BC Description value using the portal contract.
                field(description; Rec."Description") {  }
                // BC's native UOM trigger can insert an item during OData field validation. Defer it until the complete POST has its item number.
                field(baseUnitOfMeasure; RequestedUnit)
                {
                    trigger OnValidate()
                    begin
                        UnitSupplied := true;
                    end;
                }
                // Expose the BC Last Direct Cost value using the portal contract.
                field(lastDirectCost; Rec."Last Direct Cost") {  }
                // Expose the BC Unit Cost value using the portal contract.
                field(unitCost; Rec."Unit Cost") {  }
                // Expose the BC Inventory value using the portal contract.
                field(inventory; Rec."Inventory") { Editable = false; }
                // Expose the BC Blocked value using the portal contract.
                field(blocked; Rec."Blocked") {  }
                // Filter the inventory FlowField by location to avoid treating stock at another branch as HQ supply.
                field(hqInventory; HQInventory) { Editable = false; }
            }
        }
    }

    var
        HQInventory: Decimal;
        RequestedUnit: Code[10];
        UnitSupplied: Boolean;

    // Unfiltered inventory is the company total. Use a second record to expose HQ without changing the total.
    trigger OnAfterGetRecord()
    var
        HQItem: Record Item;
    begin
        HQItem := Rec;
        HQItem.SetRange("Location Filter", 'HQ');
        HQItem.CalcFields(Inventory);
        HQInventory := HQItem.Inventory;
        RequestedUnit := Rec."Base Unit of Measure";
        Rec.CalcFields(Inventory);
    end;

    // Select configured posting groups before the new master can be used in a journal or purchase line.
    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    var
        Seed: Codeunit "GC Procure Demo Setup";
    begin
        Rec.Insert(true);
        if UnitSupplied then
            Rec.Validate("Base Unit of Measure", RequestedUnit);
        Seed.ItemDefaults(Rec);
        Rec.Modify(true);
        exit(false);
    end;

    // PATCH retains BC's checks for existing ledger entries and open documents when the caller explicitly changes the base unit.
    trigger OnModifyRecord(): Boolean
    begin
        if UnitSupplied then
            Rec.Validate("Base Unit of Measure", RequestedUnit);
        exit(true);
    end;

    // Opening inventory is a posted item ledger movement. A client cannot assign the read-only inventory FlowField.
    [ServiceEnabled]
    procedure SeedOpeningStock(quantity: Decimal; var ActionContext: WebServiceActionContext)
    var
        Seed: Codeunit "GC Procure Demo Setup";
    begin
        Seed.OpeningStock(Rec, quantity);
        ActionContext.SetObjectType(ObjectType::Page);
        ActionContext.SetObjectId(Page::"GC Procure Item API");
        ActionContext.AddEntityKey(Rec.FieldNo(SystemId), Rec.SystemId);
        ActionContext.SetResultCode(WebServiceActionResultCode::Updated);
    end;
}

// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50402 "GC Procure Vendor API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'vendor';
    EntitySetName = 'vendors';
    SourceTable = "Vendor";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    DeleteAllowed = false;
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC No. value using the portal contract.
                field(no; Rec."No.") {  }
                // Expose the BC Name value using the portal contract.
                field(name; Rec."Name") {  }
                // Expose the BC Address value using the portal contract.
                field(address; Rec."Address") {  }
                // Expose the BC City value using the portal contract.
                field(city; Rec."City") {  }
                // Expose the BC VAT Registration No. value using the portal contract.
                field(vatRegistrationNo; Rec."VAT Registration No.") {  }
                // Expose the BC Payment Terms Code value using the portal contract.
                field(paymentTermsCode; Rec."Payment Terms Code") {  }
                // Expose the BC Blocked value using the portal contract.
                field(blocked; Rec."Blocked") {  }
            }
        }
    }

    // Demo vendors inherit valid local purchase posting groups from an existing configured supplier.
    trigger OnInsertRecord(BelowxRec: Boolean): Boolean
    var
        Seed: Codeunit "GC Procure Demo Setup";
    begin
        Seed.VendorDefaults(Rec);
        exit(true);
    end;
}

// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50403 "GC Procure Purchase Order API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'purchaseOrder';
    EntitySetName = 'purchaseOrders';
    SourceTable = "Purchase Header";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    Editable = false;
    SourceTableView = where("Document Type" = const(Order));
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC No. value using the portal contract.
                field(no; Rec."No.") {  }
                // Expose the BC Buy-from Vendor No. value using the portal contract.
                field(buyFromVendorNo; Rec."Buy-from Vendor No.") {  }
                // Expose the BC Buy-from Vendor Name value using the portal contract.
                field(buyFromVendorName; Rec."Buy-from Vendor Name") {  }
                // Expose the BC Order Date value using the portal contract.
                field(orderDate; Rec."Order Date") {  }
                // Expose the BC Status value using the portal contract.
                field(status; Rec."Status") {  }
                // Expose the BC Amount Including VAT value using the portal contract.
                field(amountIncludingVat; Rec."Amount Including VAT") {  }
                // Expose the BC Your Reference value using the portal contract.
                field(yourReference; Rec."Your Reference") {  }
            }
        }
    }

}

// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50404 "GC Procure Purchase Line API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'purchaseLine';
    EntitySetName = 'purchaseLines';
    SourceTable = "Purchase Line";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    Editable = false;
    SourceTableView = where("Document Type" = const(Order));
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC Document No. value using the portal contract.
                field(documentNo; Rec."Document No.") {  }
                // Expose the BC Line No. value using the portal contract.
                field(lineNo; Rec."Line No.") {  }
                // Expose the BC Type value using the portal contract.
                field(type; Rec."Type") {  }
                // Expose the BC No. value using the portal contract.
                field(no; Rec."No.") {  }
                // Expose the BC Description value using the portal contract.
                field(description; Rec."Description") {  }
                // Expose the BC Quantity value using the portal contract.
                field(quantity; Rec."Quantity") {  }
                // Expose the BC Quantity Received value using the portal contract.
                field(quantityReceived; Rec."Quantity Received") {  }
                // Posted invoices created outside the portal also consume the confirmed delivery.
                field(quantityInvoiced; Rec."Quantity Invoiced") { }
                // Expose the BC Qty. to Receive value using the portal contract.
                field(quantityToReceive; Rec."Qty. to Receive") {  }
                // Expose the BC Direct Unit Cost value using the portal contract.
                field(directUnitCost; Rec."Direct Unit Cost") {  }
                // Expose the BC Line Amount value using the portal contract.
                field(lineAmount; Rec."Line Amount") {  }
            }
        }
    }

}

// SystemId gives every entity one immutable GUID in OData v4, including purchase lines whose SQL keys have three parts.
page 50405 "GC Procure Purchase Inv API"
{
    PageType = API;
    APIPublisher = 'greencom';
    APIGroup = 'saccoProcure';
    APIVersion = 'v1.0';
    EntityName = 'purchaseInvoice';
    EntitySetName = 'purchaseInvoices';
    SourceTable = "Purchase Header";
    ODataKeyFields = SystemId;
    DelayedInsert = true;
    Editable = false;
    SourceTableView = where("Document Type" = const(Invoice));
    layout
    {
        area(content)
        {
            repeater(records)
            {
                // Expose the BC SystemId value using the portal contract.
                field(id; Rec.SystemId) { Editable = false; }
                // Expose the BC No. value using the portal contract.
                field(no; Rec."No.") {  }
                // Expose the BC Buy-from Vendor No. value using the portal contract.
                field(buyFromVendorNo; Rec."Buy-from Vendor No.") {  }
                // Expose the BC Buy-from Vendor Name value using the portal contract.
                field(buyFromVendorName; Rec."Buy-from Vendor Name") {  }
                // Expose the BC Vendor Invoice No. value using the portal contract.
                field(vendorInvoiceNo; Rec."Vendor Invoice No.") {  }
                // Expose the BC Posting Date value using the portal contract.
                field(postingDate; Rec."Posting Date") {  }
                // Expose the BC Status value using the portal contract.
                field(status; Rec."Status") {  }
                // Expose the BC Amount Including VAT value using the portal contract.
                field(amountIncludingVat; Rec."Amount Including VAT") {  }
            }
        }
    }

}
