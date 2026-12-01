package engine

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/openfactory-org/openfactory/internal/core"
)

// approvalStageBeforeOf returns the stage_before recorded in the
// approval_requested timeline event of inboxID.
func approvalStageBeforeOf(t *testing.T, env *TestEnv, workItemID, inboxID string) core.Stage {
	t.Helper()
	events, err := env.Store.ListWorkItemEvents(context.Background(), workItemID)
	if err != nil {
		t.Fatal(err)
	}
	for _, ev := range events {
		if ev.Kind != "approval_requested" {
			continue
		}
		var data struct {
			InboxID     string     `json:"inbox_id"`
			StageBefore core.Stage `json:"stage_before"`
		}
		if err := json.Unmarshal(ev.Data, &data); err != nil || data.InboxID != inboxID {
			continue
		}
		return data.StageBefore
	}
	return ""
}

// TestApprovalResolutionRestoresStage checks that resolving an approval moves
// the work item back to the stage it had before awaiting_approval, unless the
// agent already moved it on. A question does not change the stage.
func TestApprovalResolutionRestoresStage(t *testing.T) {
	tests := []struct {
		name       string
		kind       core.InboxKind
		resolution string
		agentStage core.Stage // set by the agent before the resolution; empty = none
		wantStage  core.Stage
	}{
		{name: "approve restores planning", kind: core.InboxApproval, resolution: "approve", wantStage: core.StagePlanning},
		{name: "reject restores planning", kind: core.InboxApproval, resolution: "reject", wantStage: core.StagePlanning},
		{name: "agent moved to building", kind: core.InboxApproval, resolution: "approve", agentStage: core.StageBuilding, wantStage: core.StageBuilding},
		{name: "question keeps the stage", kind: core.InboxQuestion, resolution: "yes", wantStage: core.StagePlanning},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			env := NewTestEnv(t)
			ctx := context.Background()
			root := foremanRun(t, env)
			if err := env.Engine.SetStage(ctx, root.WorkItemID, core.StagePlanning, "run:"+root.ID, "spec ready"); err != nil {
				t.Fatal(err)
			}
			it, err := env.Engine.RequestHuman(ctx, root.ID, tt.kind, "Decision", "Body", nil)
			if err != nil {
				t.Fatal(err)
			}

			if tt.kind == core.InboxApproval {
				wi, _ := env.Store.GetWorkItem(ctx, root.WorkItemID)
				if wi.Stage != core.StageAwaitingApproval {
					t.Fatalf("stage after request = %s, want awaiting_approval", wi.Stage)
				}
				if prior := approvalStageBeforeOf(t, env, root.WorkItemID, it.ID); prior != core.StagePlanning {
					t.Fatalf("recorded stage_before = %q, want planning", prior)
				}
			}
			if tt.agentStage != "" {
				if err := env.Engine.SetStage(ctx, root.WorkItemID, tt.agentStage, "run:"+root.ID, "agent moved on"); err != nil {
					t.Fatal(err)
				}
			}

			before, _ := env.Store.ListRunMessages(ctx, root.ID, 0)
			rctx := core.WithResolver(ctx, core.Resolver{UserID: "usr_dana", Via: core.InboxViaDashboard})
			if err := env.Engine.ResolveInbox(rctx, it.ID, tt.resolution, "user:usr_dana"); err != nil {
				t.Fatal(err)
			}

			wi, _ := env.Store.GetWorkItem(ctx, root.WorkItemID)
			if wi.Stage != tt.wantStage {
				t.Fatalf("stage after resolution = %s, want %s", wi.Stage, tt.wantStage)
			}
			after, _ := env.Store.ListRunMessages(ctx, root.ID, 0)
			if len(after) != len(before)+1 {
				t.Fatalf("resolution did not resume the run: %d -> %d messages", len(before), len(after))
			}
		})
	}
}
