//go:build !windows

package workbench

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"
)

// The changes route and the session view's token usage run the real guest
// helper over the test SSH endpoint against a fixture transcript.
func TestMobileSessionChangesAndUsageFromGuestTranscript(t *testing.T) {
	s := testServer(t)
	project, _ := filepath.EvalSymlinks(t.TempDir())
	if err := writePrivate(filepath.Join(s.profile, "environment.json"), map[string]string{"directory": project}); err != nil {
		t.Fatal(err)
	}
	if err := s.rememberSharedProject(project); err != nil {
		t.Fatal(err)
	}
	home, _ := filepath.EvalSymlinks(t.TempDir())
	mobileTestSSH(t, s, home, []string{"HOME=" + home, "PATH=/usr/bin:/bin:/usr/local/bin"})
	s.ready = true
	id := uuid.NewString()
	if _, err := s.mobileCLI.create(s.profile, project, id); err != nil {
		t.Fatal(err)
	}
	s.mobileCLI.mu.Lock()
	record, err := s.mobileCLI.record(s.profile, id)
	if err == nil {
		record.Terminal, record.Resume = true, true
		err = writePrivate(mobileRecordPath(s.profile, id), record)
	}
	s.mobileCLI.mu.Unlock()
	if err != nil {
		t.Fatal(err)
	}
	root := guestPath(project)
	usage := map[string]int{"input_tokens": 3, "output_tokens": 4, "cache_read_input_tokens": 5, "cache_creation_input_tokens": 6}
	rows := []map[string]any{
		{"type": "user", "message": map[string]any{"content": "edit please"}},
		{"type": "assistant", "message": map[string]any{"id": "m1", "model": "claude", "usage": usage, "content": []any{
			map[string]any{"type": "tool_use", "id": "e1", "name": "Edit", "input": map[string]any{"file_path": root + "/main.go", "old_string": "a", "new_string": "b"}}}}},
		{"type": "user", "message": map[string]any{"content": []any{map[string]any{"type": "tool_result", "tool_use_id": "e1", "content": "ok"}}},
			"toolUseResult": map[string]any{"structuredPatch": []any{map[string]any{"oldStart": 7, "oldLines": 1, "newStart": 7, "newLines": 1, "lines": []string{"-a", "+b"}}}}},
		{"type": "assistant", "message": map[string]any{"id": "m1", "model": "claude", "usage": usage, "content": []any{
			map[string]any{"type": "tool_use", "id": "e2", "name": "Write", "input": map[string]any{"file_path": "/tmp/outside.txt", "content": "x"}}}}},
		{"type": "user", "message": map[string]any{"content": []any{map[string]any{"type": "tool_result", "tool_use_id": "e2", "content": "ok"}}}},
		{"type": "assistant", "message": map[string]any{"id": "m2", "model": "claude", "usage": map[string]int{"input_tokens": 10, "output_tokens": 20}, "content": []any{map[string]any{"type": "text", "text": "done"}}}},
	}
	var transcript strings.Builder
	for _, row := range rows {
		row["cwd"], row["uuid"], row["sessionId"] = root, uuid.NewString(), record.CLIID
		data, _ := json.Marshal(row)
		transcript.Write(append(data, '\n'))
	}
	path := filepath.Join(home, ".claude/projects/fixture", record.CLIID+".jsonl")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(path, []byte(transcript.String()), 0600); err != nil {
		t.Fatal(err)
	}
	w := request(s, "GET", "/api/mobile/cli/sessions/"+id+"/changes", "", "", true)
	var changes sessionChanges
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &changes) != nil {
		logs, _ := os.ReadFile(filepath.Join(s.profile, "logs", "events.jsonl"))
		t.Fatalf("changes: %d %s %s", w.Code, w.Body, logs)
	}
	if len(changes.Files) != 1 || changes.Files[0].Path != "main.go" || changes.Added != 1 || changes.Removed != 1 || changes.Truncated ||
		len(changes.Files[0].Hunks) != 1 || *changes.Files[0].Hunks[0].OldStart != 7 || len(changes.Files[0].Hunks[0].Lines) != 2 {
		t.Fatalf("changes: %s", w.Body)
	}
	if strings.Contains(w.Body.String(), "outside") {
		t.Fatal("a file outside the project was listed")
	}
	w = request(s, "GET", "/api/mobile/cli/sessions/"+id, "", "", true)
	var view mobileSession
	if w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &view) != nil {
		t.Fatalf("view: %d %s", w.Code, w.Body)
	}
	if view.Usage == nil || *view.Usage != (sessionUsage{Input: 13, Output: 24, CacheRead: 5, CacheWrite: 6}) {
		t.Fatalf("usage: %s", w.Body)
	}
	if view.State != "done" || view.StateSince.IsZero() || view.WaitingTool != "" {
		t.Fatalf("state: %s", w.Body)
	}
	if w := request(s, "GET", "/api/mobile/cli/sessions/"+uuid.NewString()+"/changes", "", "", true); w.Code != 404 {
		t.Fatalf("unknown session changes: %d", w.Code)
	}
}
