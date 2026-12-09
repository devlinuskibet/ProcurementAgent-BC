// Executing in BC keeps the task, document header and every line in one SQL transaction.
// An error on even the final line rolls back all earlier writes and leaves the proposal reviewable.
codeunit 50400 "GC Procure Stage Executor"
{
    procedure ExecuteApprovedStage(var StagingRec: Record "GC Procure Staging")
    var
        Proposal: JsonObject;
        Order: Record "Purchase Header";
        Existing: Record "GC Procure Staging";
        DocumentNo: Code[20];
        Version: BigInteger;
    begin
        Version := StagingRec.SystemRowVersion;
        StagingRec.LockTable();
        StagingRec.Get(StagingRec."Entry No.");
        StagingRec.TestField(Status, StagingRec.Status::PendingReview);
        if StagingRec.SystemRowVersion <> Version then
            Error('The reviewed version changed. Refresh the task.');
        Proposal.ReadFrom(StagingRec.ReadBlobText(StagingRec.FieldNo("Proposed Action JSON")));
        case StagingRec.Stage of
            StagingRec.Stage::Requisition:
                DocumentNo := 'REQ-' + Format(StagingRec."Entry No.", 0, 9);
            StagingRec.Stage::Sourcing3Quote:
                begin
                    Existing.SetRange(Stage, Existing.Stage::Requisition);
                    Existing.SetRange(Status, Existing.Status::Executed);
                    Existing.SetRange("Created BC Document No.", StagingRec."Reference No.");
                    Existing.FindFirst();
                    Existing.Reset();
                    Existing.SetRange(Stage, Existing.Stage::Sourcing3Quote);
                    Existing.SetRange(Status, Existing.Status::Executed);
                    Existing.SetRange("Reference No.", StagingRec."Reference No.");
                    if not Existing.IsEmpty() then
                        Error('A purchase order already exists for this requisition.');
                    DocumentNo := CreateDocument(StagingRec, Proposal, false);
                end;
            StagingRec.Stage::GoodsReceiving, StagingRec.Stage::Invoice3WayMatch:
                begin
                    // Serialize approvals from different tasks against the same PO before checking cumulative quantities.
                    Order.LockTable();
                    Order.Get(Order."Document Type"::Order, StagingRec."Reference No.");
                    Order.TestField("Buy-from Vendor No.", StagingRec."Vendor No.");
                    if StagingRec.Stage = StagingRec.Stage::GoodsReceiving then begin
                        CheckDeliveryReference(Order."No.", Proposal.GetText('deliveryNote'));
                        ApplyOrderLines(Order, Proposal, false);
                        DocumentNo := CopyStr('GRN-' + Order."No.", 1, MaxStrLen(DocumentNo));
                    end else begin
                        ApplyOrderLines(Order, Proposal, true);
                        DocumentNo := CreateDocument(StagingRec, Proposal, true);
                    end;
                end;
        end;
        StagingRec."Created BC Document No." := DocumentNo;
        StagingRec.Status := StagingRec.Status::Executed;
        StagingRec.Modify(true);
    end;

    // Two tasks can stage the same delivery before either reviewer approves. Compare again under the PO lock.
    local procedure CheckDeliveryReference(OrderNo: Code[20]; DeliveryNote: Text)
    var
        Prior: Record "GC Procure Staging";
        Evidence: JsonObject;
    begin
        Prior.SetRange(Stage, Prior.Stage::GoodsReceiving);
        Prior.SetRange(Status, Prior.Status::Executed);
        Prior.SetRange("Reference No.", OrderNo);
        if Prior.FindSet() then repeat
            Clear(Evidence);
            Evidence.ReadFrom(Prior.ReadBlobText(Prior.FieldNo("Proposed Action JSON")));
            if LowerCase(Evidence.GetText('deliveryNote').Trim()) = LowerCase(DeliveryNote.Trim()) then
                Error('This delivery note was already confirmed on this order.');
        until Prior.Next() = 0;
    end;

    // BC assigns the document number from Purchases & Payables Setup. A duplicate CU number must never create a second invoice.
    local procedure CreateDocument(var Task: Record "GC Procure Staging"; Proposal: JsonObject; IsInvoice: Boolean): Code[20]
    var
        Header: Record "Purchase Header";
        Posted: Record "Purch. Inv. Header";
        Line: Record "Purchase Line";
        Lines: JsonArray;
        Token: JsonToken;
        Row: JsonObject;
        Number: Integer;
        CU: Code[35];
    begin
        Header.Init();
        if IsInvoice then begin
            Header."Document Type" := Header."Document Type"::Invoice;
            CU := Proposal.GetText('cuInvoiceNo');
            if CU = '' then Error('Supply the eTIMS CU invoice number.');
            Header.SetRange("Document Type", Header."Document Type");
            Header.SetRange("Buy-from Vendor No.", Task."Vendor No.");
            Header.SetRange("Vendor Invoice No.", CU);
            Posted.SetRange("Buy-from Vendor No.", Task."Vendor No.");
            Posted.SetRange("Vendor Invoice No.", CU);
            if not (Header.IsEmpty() and Posted.IsEmpty()) then Error('This vendor CU invoice number has already been used.');
            Header.Reset();
        end else
            Header."Document Type" := Header."Document Type"::Order;
        Header.Insert(true);
        Header.Validate("Buy-from Vendor No.", Task."Vendor No.");
        Header.Validate("Your Reference", Task."Reference No.");
        if IsInvoice then
            Header.Validate("Vendor Invoice No.", CU);
        Header.Modify(true);
        Lines := Proposal.GetArray('lines');
        if Lines.Count = 0 then Error('Document requires at least one line.');
        foreach Token in Lines do begin
            Row := Token.AsObject();
            Number += 10000;
            Line.Init();
            Line."Document Type" := Header."Document Type";
            Line."Document No." := Header."No.";
            Line."Line No." := Number;
            Line.Validate(Type, Line.Type::Item);
            // Item and quantity validations recalculate vendor pricing. Apply the reviewed direct cost last.
            Line.Validate("No.", Row.GetText('itemNo'));
            if (Row.GetDecimal('quantity') <= 0) or (Row.GetDecimal('unitCost') < 0) then Error('Invalid document quantity or cost.');
            Line.Validate(Quantity, Row.GetDecimal('quantity'));
            Line.Validate("Direct Unit Cost", Row.GetDecimal('unitCost'));
            Line.Insert(true);
        end;
        exit(Header."No.");
    end;

    // Re-read PO values on approval. A stale proposal cannot over-receive or invoice quantities already allocated by another reviewer.
    local procedure ApplyOrderLines(Order: Record "Purchase Header"; Proposal: JsonObject; Invoice: Boolean)
    var
        Line: Record "Purchase Line";
        Lines: JsonArray;
        Token: JsonToken;
        Row: JsonObject;
        Received, Allocated, Qty: Decimal;
        Seen: List of [Integer];
    begin
        Lines := Proposal.GetArray('lines');
        if Lines.Count = 0 then Error('No lines to apply.');
        if not Invoice then begin
            // New orders default Qty. to Receive to the entire outstanding quantity. Clear omitted item lines as well.
            Line.SetRange("Document Type", Order."Document Type");
            Line.SetRange("Document No.", Order."No.");
            Line.SetRange(Type, Line.Type::Item);
            if Line.FindSet(true) then
                repeat
                    Received := ReviewedQuantity(Order."No.", Line."Line No.", false);
                    if Received < Line."Quantity Received" then Received := Line."Quantity Received";
                    Line.Validate("Qty. to Receive", Received - Line."Quantity Received");
                    Line.Modify(true);
                until Line.Next() = 0;
        end;
        foreach Token in Lines do begin
            Row := Token.AsObject();
            Line.Get(Order."Document Type", Order."No.", Row.GetInteger('lineNo'));
            if Seen.Contains(Line."Line No.") then Error('Duplicate purchase line.');
            Seen.Add(Line."Line No.");
            Line.TestField(Type, Line.Type::Item);
            Line.TestField("No.", Row.GetText('itemNo'));
            Qty := Row.GetDecimal('quantity');
            Received := ReviewedQuantity(Order."No.", Line."Line No.", false);
            if Received < Line."Quantity Received" then Received := Line."Quantity Received";
            if Invoice then begin
                Line.TestField("Direct Unit Cost", Row.GetDecimal('unitCost'));
                Allocated := ReviewedQuantity(Order."No.", Line."Line No.", true);
                if Allocated < Line."Quantity Invoiced" then Allocated := Line."Quantity Invoiced";
                if (Qty <= 0) or (Qty + Allocated <> Received) then Error('Invoice no longer matches the unbilled delivery for line %1.', Line."Line No.");
            end else begin
                if (Qty < 0) or (Received + Qty > Line.Quantity) then Error('Delivery exceeds outstanding quantity.');
                // receivedBefore records the actual baseline, including any receipts posted outside this portal.
                if Row.GetDecimal('receivedBefore') <> Received then Error('Received quantities changed. Submit the updated delivery.');
                Line.Validate("Qty. to Receive", Received + Qty - Line."Quantity Received");
                Line.Modify(true);
            end;
        end;
    end;

    // An executed GRN records confirmation, not a posted warehouse receipt. Use the maximum cumulative receipt and sum invoice allocations.
    local procedure ReviewedQuantity(OrderNo: Code[20]; LineNo: Integer; Invoice: Boolean): Decimal
    var
        Task: Record "GC Procure Staging";
        Proposal, Row: JsonObject;
        Token: JsonToken;
        Total, Cumulative: Decimal;
    begin
        if Invoice then Task.SetRange(Stage, Task.Stage::Invoice3WayMatch)
        else Task.SetRange(Stage, Task.Stage::GoodsReceiving);
        Task.SetRange("Reference No.", OrderNo);
        Task.SetRange(Status, Task.Status::Executed);
        if Task.FindSet() then repeat
            Clear(Proposal);
            Proposal.ReadFrom(Task.ReadBlobText(Task.FieldNo("Proposed Action JSON")));
            foreach Token in Proposal.GetArray('lines') do begin
                Row := Token.AsObject();
                if Row.GetInteger('lineNo') = LineNo then
                    if Invoice then Total += Row.GetDecimal('quantity')
                    else begin
                        Cumulative := Row.GetDecimal('receivedBefore') + Row.GetDecimal('quantity');
                        if Cumulative > Total then Total := Cumulative;
                    end;
            end;
        until Task.Next() = 0;
        exit(Total);
    end;
}

// Scheduling participates in the same transaction as the row. BC makes both visible at commit and cancels both on rollback.
codeunit 50401 "GC Procure Events"
{
    [EventSubscriber(ObjectType::Table, Database::"GC Procure Staging", 'OnAfterInsertEvent', '', false, false)]
    local procedure Inserted(var Rec: Record "GC Procure Staging"; RunTrigger: Boolean)
    begin
        if (not Rec.IsTemporary()) and (Rec.Status = Rec.Status::Queued) then Schedule(Rec);
    end;

    // On programmatic Modify, xRec may be copied from the already-edited buffer. Capture the persisted state
    // before the write so the subsequent event sees an intervention reply from both the API and native AL.
    [EventSubscriber(ObjectType::Table, Database::"GC Procure Staging", 'OnBeforeModifyEvent', '', false, false)]
    local procedure CapturePriorState(var Rec: Record "GC Procure Staging"; var xRec: Record "GC Procure Staging"; RunTrigger: Boolean)
    var
        Prior: Record "GC Procure Staging";
    begin
        if not Rec.IsTemporary() and (Rec.Status = Rec.Status::Queued) then
            if Prior.Get(Rec."Entry No.") then
                xRec.Status := Prior.Status;
    end;

    // Restrict callbacks to actual requeues so worker PATCHes never feed an infinite dispatch loop.
    [EventSubscriber(ObjectType::Table, Database::"GC Procure Staging", 'OnAfterModifyEvent', '', false, false)]
    local procedure Changed(var Rec: Record "GC Procure Staging"; var xRec: Record "GC Procure Staging"; RunTrigger: Boolean)
    begin
        if (not Rec.IsTemporary()) and (Rec.Status = Rec.Status::Queued) and (xRec.Status = Rec.Status::InterventionRequired) then Schedule(Rec);
    end;

    local procedure Schedule(Task: Record "GC Procure Staging")
    begin
        TaskScheduler.CreateTask(Codeunit::"GC Procure Webhook", Codeunit::"GC Procure Error", true, CompanyName(), CurrentDateTime(), Task.RecordId);
    end;
}

// A dedicated scheduled session posts only after the creating SQL transaction commits.
// Committing inside the originating API page would prematurely commit unrelated caller writes.
codeunit 50402 "GC Procure Webhook"
{
    TableNo = "GC Procure Staging";
    trigger OnRun()
    var
        Client: HttpClient;
        Content: HttpContent;
        Headers: HttpHeaders;
        Response: HttpResponseMessage;
        Body: JsonObject;
        Serialized: Text;
    begin
        if Rec.Status <> Rec.Status::Queued then exit;
        Body.Add('taskSystemId', Rec.SystemId);
        Body.Add('entryNo', Rec."Entry No.");
        Body.Add('stage', Format(Rec.Stage));
        Body.Add('branchCode', Rec."Branch Code");
        Body.Add('referenceNo', Rec."Reference No.");
        Body.Add('vendorNo', Rec."Vendor No.");
        Body.Add('inboundContextJson', Rec.ReadBlobText(Rec.FieldNo("Inbound Context JSON")));
        Body.Add('humanOverrideNote', Rec."Human Override Note");
        Body.WriteTo(Serialized);
        Content.WriteFrom(Serialized);
        Content.GetHeaders(Headers);
        Headers.Remove('Content-Type');
        Headers.Add('Content-Type', 'application/json');
        // No DB locks span network I/O. Python's first GUID lookup observes the committed staging record.
        Commit();
        if not Client.Post('http://127.0.0.1:8030/webhook/procure-task', Content, Response) then
            Error('Worker unavailable. Check port 8030 and Allow HttpClient Requests on the extension.');
        if not Response.IsSuccessStatusCode() then Error('Worker returned HTTP %1.', Response.HttpStatusCode());
    end;
}

// Late dispatch failures cannot overwrite a task already claimed by a worker or executed by a reviewer.
codeunit 50403 "GC Procure Error"
{
    TableNo = "GC Procure Staging";
    trigger OnRun()
    var
        Reason: Text;
    begin
        Reason := GetLastErrorText();
        Rec.LockTable();
        if not Rec.Get(Rec."Entry No.") then exit;
        if Rec.Status <> Rec.Status::Queued then exit;
        Rec.Status := Rec.Status::Failed;
        Rec."Error Message" := CopyStr(Reason, 1, MaxStrLen(Rec."Error Message"));
        Rec.Modify(true);
    end;
}
