// BC operators may review the same immutable proposal and use the same transactional executor as the portal.
page 50406 "Greencom SACCO Procure Monitor"
{
    PageType = List;
    SourceTable = "GC Procure Staging";
    SourceTableView = sorting("Entry No.") order(descending);
    ApplicationArea = All;
    UsageCategory = Lists;
    Editable = false;
    layout
    {
        area(Content)
        {
            // Keep identity, exception and evidence together so a reviewer can inspect a case before execution.
            repeater(Tasks)
            {
                field(Entry; Rec."Entry No.") { ToolTip = 'Shows the Entry No. recorded for this procurement stage.'; }
                field(Stage; Rec."Stage") { ToolTip = 'Shows the Stage recorded for this procurement stage.'; }
                field(Status; Rec."Status") { ToolTip = 'Shows the Status recorded for this procurement stage.'; }
                field(Branch; Rec."Branch Code") { ToolTip = 'Shows the Branch Code recorded for this procurement stage.'; }
                field(Reference; Rec."Reference No.") { ToolTip = 'Shows the Reference No. recorded for this procurement stage.'; }
                field(Vendor; Rec."Vendor No.") { ToolTip = 'Shows the Vendor No. recorded for this procurement stage.'; }
                field(Confidence; Rec."Confidence Score") { ToolTip = 'Shows the Confidence Score recorded for this procurement stage.'; }
                field(Alert; Rec."Compliance Alert") { ToolTip = 'Shows the Compliance Alert recorded for this procurement stage.'; }
                field(Reasoning; Rec."Agent Reasoning") { ToolTip = 'Shows the Agent Reasoning recorded for this procurement stage.'; }
                field(Reply; Rec."Human Override Note") { ToolTip = 'Shows the Human Override Note recorded for this procurement stage.'; }
                field(Document; Rec."Created BC Document No.") { ToolTip = 'Shows the Created BC Document No. recorded for this procurement stage.'; }
                field(Failure; Rec."Error Message") { ToolTip = 'Shows the Error Message recorded for this procurement stage.'; }
                field(Comparison; Audit) { Caption = 'Comparison audit'; }
                field(Proposed; Proposal) { Caption = 'Proposed action'; }
            }
        }
    }
    actions
    {
        area(Processing)
        {
            // The executor rechecks review state under lock even if the list has become stale.
            action(Approve)
            {
                Caption = 'Approve & Execute Stage';
                Image = Approve;
                Enabled = Rec.Status = Rec.Status::PendingReview;
                trigger OnAction()
                var
                    Executor: Codeunit "GC Procure Stage Executor";
                begin
                    Executor.ExecuteApprovedStage(Rec);
                    CurrPage.Update(false);
                end;
            }
        }
        area(Promoted) { actionref(ApproveStage; Approve) { } }
    }
    trigger OnAfterGetRecord()
    begin
        Audit := Rec.ReadBlobText(Rec.FieldNo("Comparison Audit JSON"));
        Proposal := Rec.ReadBlobText(Rec.FieldNo("Proposed Action JSON"));
    end;
    var
        Audit, Proposal: Text;
}
