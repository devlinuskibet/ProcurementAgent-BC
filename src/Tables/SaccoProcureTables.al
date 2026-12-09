// Persisted enum ordinals are stable across upgrades because queued work may outlive a worker release.
enum 50400 "GC Procure Stage"
{
    Extensible = false;
    value(0; Requisition) { Caption = 'Requisition'; }
    value(1; Sourcing3Quote) { Caption = 'Sourcing3Quote'; }
    value(2; GoodsReceiving) { Caption = 'GoodsReceiving'; }
    value(3; Invoice3WayMatch) { Caption = 'Invoice3WayMatch'; }
}

// Persisted enum ordinals are stable across upgrades because queued work may outlive a worker release.
enum 50401 "GC Procure Task Status"
{
    Extensible = false;
    value(0; Queued) { Caption = 'Queued'; }
    value(1; Processing) { Caption = 'Processing'; }
    value(2; InterventionRequired) { Caption = 'InterventionRequired'; }
    value(3; PendingReview) { Caption = 'PendingReview'; }
    value(4; Executed) { Caption = 'Executed'; }
    value(5; Rejected) { Caption = 'Rejected'; }
    value(6; Failed) { Caption = 'Failed'; }
}

// Each company owns its evidence and approval history. No external database can diverge from BC.
table 50400 "GC Procure Staging"
{
    DataClassification = CustomerContent;
    fields
    {
        // SQL assigns the human-readable sequence even with concurrent branch submissions.
        field(1; "Entry No."; BigInteger) { AutoIncrement = true; }
        // The stage chooses the evaluator and the only permitted document operation.
        field(2; Stage; Enum "GC Procure Stage") {  }
        // Review decisions are persisted in the same company and transaction as the ERP action.
        field(3; Status; Enum "GC Procure Task Status") { InitValue = Queued; }
        // Identifies the requesting branch for budget and stock allocation.
        field(4; "Branch Code"; Code[20]) {  }
        // Carries the upstream approved requisition or purchase order across stages.
        field(5; "Reference No."; Code[20]) {  }
        // Links the selected bid to a real company vendor.
        field(6; "Vendor No."; Code[20]) { TableRelation = Vendor."No."; }
        // A worker assessment distinct from the mandatory human approval.
        field(7; "Confidence Score"; Decimal) { DecimalPlaces = 2 : 4; MinValue = 0; MaxValue = 1; }
        // Remains visible after an exception receives a human explanation.
        field(8; "Compliance Alert"; Boolean) {  }
        // Stores a compact decision explanation alongside machine-readable evidence.
        field(9; "Agent Reasoning"; Text[2048]) {  }
        // Records the reviewer’s justification and any corrections for re-evaluation.
        field(10; "Human Override Note"; Text[1024]) {  }
        // Preserves extracted supplier data or branch inputs beyond fixed Text field limits.
        field(11; "Inbound Context JSON"; Blob) {  }
        // Retains the complete quote matrix, delivery variance or invoice match as UTF-8.
        field(12; "Comparison Audit JSON"; Blob) {  }
        // Freezes the document lines reviewed by the human before BC applies its validations.
        field(13; "Proposed Action JSON"; Blob) {  }
        // Assigned by the executor only after all document mutations succeed.
        field(14; "Created BC Document No."; Code[20]) { Editable = false; }
        // Surfaces dispatch and processing failures without storing credentials.
        field(15; "Error Message"; Text[500]) {  }
    }
    keys
    {
        key(PK; "Entry No.") { Clustered = true; }
        key(Upstream; Stage, "Reference No.", Status) { }
        key(Document; "Created BC Document No.", Stage, Status) { }
    }

    // Field numbers keep payload selection explicit. Clearing the destination removes stale trailing bytes.
    procedure WriteBlobText(FieldNo: Integer; Value: Text)
    var
        Output: OutStream;
    begin
        case FieldNo of
            Rec.FieldNo("Inbound Context JSON"): begin Clear(Rec."Inbound Context JSON"); Rec."Inbound Context JSON".CreateOutStream(Output, TextEncoding::UTF8); end;
            Rec.FieldNo("Comparison Audit JSON"): begin Clear(Rec."Comparison Audit JSON"); Rec."Comparison Audit JSON".CreateOutStream(Output, TextEncoding::UTF8); end;
            Rec.FieldNo("Proposed Action JSON"): begin Clear(Rec."Proposed Action JSON"); Rec."Proposed Action JSON".CreateOutStream(Output, TextEncoding::UTF8); end;
            else Error('Unknown procurement payload field.');
        end;
        Output.WriteText(Value);
    end;

    // BC loads Blobs lazily. CopyStream via the stream Text API preserves embedded newlines and Unicode.
    procedure ReadBlobText(FieldNo: Integer): Text
    var
        Input: InStream;
        Content: Text;
        Reader: Codeunit "Type Helper";
    begin
        case FieldNo of
            Rec.FieldNo("Inbound Context JSON"): begin Rec.CalcFields("Inbound Context JSON"); Rec."Inbound Context JSON".CreateInStream(Input, TextEncoding::UTF8); end;
            Rec.FieldNo("Comparison Audit JSON"): begin Rec.CalcFields("Comparison Audit JSON"); Rec."Comparison Audit JSON".CreateInStream(Input, TextEncoding::UTF8); end;
            Rec.FieldNo("Proposed Action JSON"): begin Rec.CalcFields("Proposed Action JSON"); Rec."Proposed Action JSON".CreateInStream(Input, TextEncoding::UTF8); end;
            else Error('Unknown procurement payload field.');
        end;
        Content := Reader.ReadAsTextWithSeparator(Input, Reader.LFSeparator());
        exit(Content);
    end;
}
