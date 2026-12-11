package workbench

import (
	"context"
	"encoding/json"
	"fmt"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/google/uuid"
)

func TestMobileSessionStateDerivation(t *testing.T) {
	approval := &mobileApproval{ID: "a", Tool: "Bash"}
	turn := func(status string, approval *mobileApproval) *mobileTurn {
		return &mobileTurn{ID: "t", Status: status, Approval: approval}
	}
	for _, tc := range []struct {
		name        string
		in          sessionStateInput
		state, tool string
	}{
		{"new session", sessionStateInput{}, "idle", ""},
		{"archived running", sessionStateInput{Archived: true, Last: turn("running", nil)}, "idle", ""},
		{"mobile running", sessionStateInput{Last: turn("running", nil)}, "running", ""},
		{"mobile queued", sessionStateInput{Last: turn("queued", nil)}, "running", ""},
		{"mobile stopping", sessionStateInput{Last: turn("stopping", nil)}, "running", ""},
		{"mobile approval", sessionStateInput{Last: turn("running", approval)}, "waiting", "Bash"},
		{"mobile completed", sessionStateInput{Last: turn("completed", nil)}, "done", ""},
		{"mobile failed", sessionStateInput{Last: turn("failed", nil)}, "error", ""},
		{"mobile interrupted", sessionStateInput{Last: turn("interrupted", nil)}, "error", ""},
		{"mobile stopped", sessionStateInput{Last: turn("stopped", nil)}, "idle", ""},
		{"terminal discovered history", sessionStateInput{Terminal: true, HasHistory: true}, "done", ""},
		{"terminal without history", sessionStateInput{Terminal: true}, "idle", ""},
		{"terminal busy", sessionStateInput{Terminal: true, Active: true, Last: turn("completed", nil)}, "running", ""},
		{"terminal approval", sessionStateInput{Terminal: true, Active: true, ApprovalTool: "Edit", Last: turn("running", approval)}, "waiting", "Edit"},
		{"terminal stale approval", sessionStateInput{Terminal: true, ApprovalTool: "Edit", Last: turn("running", approval)}, "done", ""},
		{"terminal stale running turn", sessionStateInput{Terminal: true, Last: turn("running", nil)}, "done", ""},
		{"terminal account failure", sessionStateInput{Terminal: true, AccountFailure: "rate_limit", Last: turn("failed", nil)}, "error", ""},
		{"terminal stop failure without turns", sessionStateInput{Terminal: true, HasHistory: true, AccountFailure: "server_error"}, "error", ""},
		{"terminal stopped", sessionStateInput{Terminal: true, Last: turn("stopped", nil)}, "idle", ""},
		{"terminal phone send pending", sessionStateInput{Terminal: true, Running: true, Last: turn("queued", nil)}, "running", ""},
		{"terminal interrupted send", sessionStateInput{Terminal: true, Last: turn("interrupted", nil)}, "error", ""},
		{"terminal archived busy", sessionStateInput{Terminal: true, Archived: true, Active: true}, "idle", ""},
	} {
		state, tool := deriveSessionState(tc.in)
		if state != tc.state || tool != tc.tool {
			t.Errorf("%s: got %q/%q, want %q/%q", tc.name, state, tool, tc.state, tc.tool)
		}
	}
}

func TestMobileSessionStateSinceFollowsTransitions(t *testing.T) {
	record := &mobileRecord{mobileSession: mobileSession{Turns: []mobileTurn{}}}
	start := time.Date(2026, 1, 2, 3, 4, 5, 0, time.UTC)
	record.refreshState(start, time.Time{})
	if record.State != "idle" || !record.StateSince.Equal(start) {
		t.Fatalf("initial state: %+v", record.mobileSummary)
	}
	record.Turns = append(record.Turns, mobileTurn{ID: "1", Status: "running"})
	record.changed()
	running := record.StateSince
	if record.State != "running" || running.IsZero() {
		t.Fatalf("running: %+v", record.mobileSummary)
	}
	record.Turns[0].Text = "partial"
	record.changed()
	if !record.StateSince.Equal(running) {
		t.Fatal("an unchanged state moved state_since")
	}
	record.Turns[0].Approval = &mobileApproval{ID: "a", Tool: "Bash"}
	record.changed()
	if record.State != "waiting" || record.WaitingTool != "Bash" {
		t.Fatalf("waiting: %+v", record.mobileSummary)
	}
	record.Turns[0].Approval, record.Turns[0].Status = nil, "completed"
	record.changed()
	if record.State != "done" || record.WaitingTool != "" || record.StateSince.Before(running) {
		t.Fatalf("done: %+v", record.mobileSummary)
	}
	// A terminal turn observed late by polling is dated by its transcript.
	terminal := &mobileRecord{Terminal: true, mobileSession: mobileSession{Turns: []mobileTurn{}}}
	terminal.Active = true
	terminal.refreshState(start, start)
	terminal.Active = false
	terminal.Resume = true
	finished := start.Add(time.Minute)
	terminal.refreshState(start.Add(time.Hour), finished)
	if terminal.State != "done" || !terminal.StateSince.Equal(finished) {
		t.Fatalf("late observation: %+v", terminal.mobileSummary)
	}
	data, _ := json.Marshal(terminal.summary())
	var wire map[string]any
	_ = json.Unmarshal(data, &wire)
	if wire["state"] != "done" || wire["state_since"] != finished.Format(time.RFC3339) || wire["waiting_tool"] != nil {
		t.Fatalf("wire summary: %s", data)
	}
}

func TestMobileStateInListAndDetail(t *testing.T) {
	s := testServer(t)
	project, _ := filepath.EvalSymlinks(t.TempDir())
	if err := writePrivate(filepath.Join(s.profile, "environment.json"), map[string]string{"directory": project}); err != nil {
		t.Fatal(err)
	}
	if err := s.rememberSharedProject(project); err != nil {
		t.Fatal(err)
	}
	id := uuid.NewString()
	if _, err := s.mobileCLI.create(s.profile, project, id); err != nil {
		t.Fatal(err)
	}
	s.mobileCLI.mu.Lock()
	record, err := s.mobileCLI.record(s.profile, id)
	if err == nil {
		record.Turns = append(record.Turns, mobileTurn{ID: uuid.NewString(), Prompt: "p", Status: "failed", Error: "boom"})
		record.changed()
		err = writePrivate(mobileRecordPath(s.profile, id), record)
		s.mobileCLI.catalog = nil
	}
	s.mobileCLI.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	w := request(s, "GET", "/api/mobile/cli/sessions/"+id, "", "", true)
	var view map[string]any
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &view) != nil || view["state"] != "error" || view["state_since"] == nil {
		t.Fatalf("detail: %d %s", w.Code, w.Body)
	}
	list, err := s.mobileCLI.summaries(s.profile, map[string]bool{project: true}, false)
	if err != nil || len(list) != 1 || list[0].State != "error" {
		t.Fatalf("list: %+v %v", list, err)
	}
	w = request(s, "GET", "/api/mobile/cli/projects", "", "", true)
	var projects map[string]any
	if json.Unmarshal(w.Body.Bytes(), &projects) != nil || projects["changes"] != true || projects["usage"] != true || projects["states"] != true || projects["uploads"] != true {
		t.Fatalf("capabilities: %s", w.Body)
	}
}

func TestMobileChangesClampKeepsWorkspacePathsAndBound(t *testing.T) {
	line := func(kind, text string) changeLine { return changeLine{Kind: kind, Text: text} }
	big := strings.Repeat("y", 60<<10)
	changes := sessionChanges{Files: []changedFile{
		{Path: "ok.txt", Added: 1, Hunks: []changeHunk{{Lines: []changeLine{line("add", "a")}}}},
		{Path: "../escape", Added: 9},
		{Path: "/etc/passwd", Added: 9},
		{Path: "C:/x", Added: 9},
		{Path: "a//b", Added: 9},
		{Path: "odd.txt", Added: 1, Hunks: []changeHunk{{Lines: []changeLine{line("evil", "a")}}}},
	}}
	for i := 0; i < 12; i++ {
		changes.Files = append(changes.Files, changedFile{Path: fmt.Sprintf("big%d.txt", i), Added: 1, Hunks: []changeHunk{{Lines: []changeLine{line("add", big)}}}})
	}
	changes.clamp()
	data, _ := json.Marshal(changes)
	if len(data) > mobileChangesLimit || !changes.Truncated {
		t.Fatalf("response %d bytes, truncated=%v", len(data), changes.Truncated)
	}
	if changes.Files[0].Path != "ok.txt" || changes.Files[1].Path != "odd.txt" || !changes.Files[1].Truncated || len(changes.Files[1].Hunks) != 0 {
		t.Fatalf("unexpected files: %+v", changes.Files[:2])
	}
	if len(changes.Files) != 14 || changes.Added != 14 || !changes.Files[13].Truncated || changes.Files[2].Truncated {
		t.Fatalf("bounded files: %d added=%d", len(changes.Files), changes.Added)
	}
	if strings.Contains(string(data), "passwd") || strings.Contains(string(data), "escape") {
		t.Fatal("outside path kept")
	}
}

func TestMobileUsageQuota(t *testing.T) {
	s, list := usageServer(t, 2)
	var calls atomic.Int32
	now := time.Now().Unix()
	s.claudeAccounts.usageProbe = func(_ context.Context, id, _ string) (claudeGuestSnapshot, error) {
		calls.Add(1)
		return claudeGuestSnapshot{LoggedIn: true, Email: id + "@example.org", UsageStatus: "reported",
			Quota: &claudeQuota{ObservedAt: now, FiveHour: &claudeWindow{UsedPercentage: 12.5, ResetsAt: now + 3600}, SevenDay: &claudeWindow{UsedPercentage: 40, ResetsAt: now + 86400}}}, nil
	}
	get := func(path string) mobileQuota {
		t.Helper()
		w := request(s, "GET", path, "", "", true)
		var view mobileQuota
		if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &view) != nil {
			t.Fatalf("%s: %d %s", path, w.Code, w.Body)
		}
		return view
	}
	// No cached quota: answer at once, refresh in the background once.
	if view := get("/api/mobile/cli/usage"); view.Available || !view.Refreshing {
		t.Fatalf("no quota: %+v", view)
	}
	if view := get("/api/mobile/cli/usage"); view.Refreshing {
		t.Fatal("a second poll started another refresh")
	}
	s.activities.Wait()
	if calls.Load() != 1 {
		t.Fatalf("probe ran %d times", calls.Load())
	}
	view := get("/api/mobile/cli/usage")
	if !view.Available || view.AccountID != list.Accounts[0].ID || view.FiveHour == nil || view.FiveHour.UsedPercentage != 12.5 ||
		view.FiveHour.ResetsAt != time.Unix(now+3600, 0).UTC().Format(time.RFC3339) || view.SevenDay.UsedPercentage != 40 ||
		view.Status != "reported" || view.ObservedAt == "" || view.Refreshing {
		t.Fatalf("cached quota: %+v", view)
	}
	// A session answers for its own account.
	project, _ := filepath.EvalSymlinks(t.TempDir())
	if err := writePrivate(filepath.Join(s.profile, "environment.json"), map[string]string{"directory": project}); err != nil {
		t.Fatal(err)
	}
	if err := s.rememberSharedProject(project); err != nil {
		t.Fatal(err)
	}
	id := uuid.NewString()
	if _, err := s.mobileCLI.create(s.profile, project, id); err != nil {
		t.Fatal(err)
	}
	s.mobileCLI.mu.Lock()
	record, err := s.mobileCLI.record(s.profile, id)
	if err == nil {
		record.Account = claudeSelection{ID: list.Accounts[1].ID, GuestID: list.Accounts[1].ID}
		err = writePrivate(mobileRecordPath(s.profile, id), record)
	}
	s.mobileCLI.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	stored, _ := s.loadClaudeAccounts()
	stored.Accounts[1].Label = "Second"
	stored.Accounts[1].UsageCheckedAt = now
	stored.Accounts[1].UsageStatus = "partial"
	stored.Accounts[1].Quota = &claudeQuota{ObservedAt: now, SevenDay: &claudeWindow{UsedPercentage: 99, ResetsAt: now + 60}}
	if err := s.saveClaudeAccounts(stored); err != nil {
		t.Fatal(err)
	}
	view = get("/api/mobile/cli/usage?session=" + id)
	if !view.Available || view.AccountID != list.Accounts[1].ID || view.AccountLabel != "Second" || view.FiveHour != nil || view.SevenDay.UsedPercentage != 99 || view.Status != "partial" || view.Refreshing {
		t.Fatalf("session quota: %+v", view)
	}
	for _, path := range []string{"/api/mobile/cli/usage?session=bad", "/api/mobile/cli/usage?other=1", "/api/mobile/cli/usage?session=" + id + "&session=" + id} {
		if w := request(s, "GET", path, "", "", true); w.Code != 400 {
			t.Fatalf("%s: %d", path, w.Code)
		}
	}
	if w := request(s, "GET", "/api/mobile/cli/usage?session="+uuid.NewString(), "", "", true); w.Code != 404 {
		t.Fatalf("unknown session: %d", w.Code)
	}
	if calls.Load() != 1 {
		t.Fatalf("fresh readings were refreshed: %d", calls.Load())
	}
}

func TestMobileUsageWithoutAccounts(t *testing.T) {
	s, _ := usageServer(t, 0)
	w := request(s, "GET", "/api/mobile/cli/usage", "", "", true)
	if w.Code != 200 || strings.TrimSpace(w.Body.String()) != `{"available":false}` {
		t.Fatalf("no accounts: %d %s", w.Code, w.Body)
	}
}
