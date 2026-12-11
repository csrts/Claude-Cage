package workbench

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode"

	"github.com/google/uuid"
)

func mobileUploadTestSession(t *testing.T) (*Server, string, string) {
	t.Helper()
	s := testServer(t)
	project, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	s, id := mobileUploadTestSessionAt(t, s, project)
	return s, project, id
}

func mobileUploadTestSessionAt(t *testing.T, s *Server, project string) (*Server, string) {
	t.Helper()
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
	return s, id
}

// uploadSmall uploads data in one chunk and returns the project-relative path.
func uploadSmall(t *testing.T, s *Server, id, name string, data []byte) string {
	t.Helper()
	upload := uploadOp(t, s, id, map[string]any{"op": "start", "size": len(data), "name": name}, 200)["upload_id"].(string)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": 0, "data": base64.StdEncoding.EncodeToString(data)}, 200)
	rel, _ := uploadOp(t, s, id, map[string]any{"op": "finish", "upload_id": upload}, 200)["path"].(string)
	return rel
}

func uploadOp(t *testing.T, s *Server, id string, body map[string]any, status int) map[string]any {
	t.Helper()
	data, _ := json.Marshal(body)
	w := request(s, "POST", "/api/mobile/cli/sessions/"+id+"/upload", s.origin, string(data), true)
	if w.Code != status {
		t.Fatalf("%v: got %d (%s), want %d", body["op"], w.Code, strings.TrimSpace(w.Body.String()), status)
	}
	var out map[string]any
	if status == 200 {
		if err := json.Unmarshal(w.Body.Bytes(), &out); err != nil {
			t.Fatal(err)
		}
	}
	return out
}

func uploadTempFiles(t *testing.T) []string {
	t.Helper()
	matches, _ := filepath.Glob(filepath.Join(os.TempDir(), mobileUploadTempPattern))
	return matches
}

func TestMobileCLIUploadWritesIntoProjectInbox(t *testing.T) {
	s, project, id := mobileUploadTestSession(t)
	var catalog map[string]any
	if w := request(s, "GET", "/api/mobile/cli/projects", s.origin, "", true); w.Code != 200 || json.Unmarshal(w.Body.Bytes(), &catalog) != nil || catalog["uploads"] != true {
		t.Fatalf("projects reply lacks upload capability: %d %s", w.Code, w.Body.String())
	}
	if err := os.Mkdir(filepath.Join(project, ".git"), 0o755); err != nil {
		t.Fatal(err)
	}
	payload := bytes.Repeat([]byte("0123456789abcdef"), (mobileUploadChunkSize*2+100)/16)
	started := uploadOp(t, s, id, map[string]any{"op": "start", "size": len(payload), "name": "../../Photos/IMG_0001.png", "mime": "image/png"}, 200)
	upload, _ := started["upload_id"].(string)
	if upload == "" || started["chunk_size"] != float64(mobileUploadChunkSize) {
		t.Fatalf("start reply: %v", started)
	}
	uploadOp(t, s, id, map[string]any{"op": "finish", "upload_id": upload}, 400) // incomplete
	// A failed finish ends the upload; start again.
	upload = uploadOp(t, s, id, map[string]any{"op": "start", "size": len(payload), "name": "../../Photos/IMG_0001.png", "mime": "image/png"}, 200)["upload_id"].(string)
	for offset := 0; offset < len(payload); offset += mobileUploadChunkSize {
		end := min(offset+mobileUploadChunkSize, len(payload))
		if offset == mobileUploadChunkSize {
			// A repeated or skipped offset is refused without consuming data.
			uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": 0, "data": base64.StdEncoding.EncodeToString(payload[:10])}, 409)
			uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": offset + 1, "data": base64.StdEncoding.EncodeToString(payload[:10])}, 409)
		}
		got := uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": offset, "data": base64.StdEncoding.EncodeToString(payload[offset:end])}, 200)
		if got["received"] != float64(end) {
			t.Fatalf("received %v, want %d", got["received"], end)
		}
	}
	// Bytes beyond the declared size are refused.
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": len(payload), "data": base64.StdEncoding.EncodeToString([]byte("x"))}, 400)
	done := uploadOp(t, s, id, map[string]any{"op": "finish", "upload_id": upload}, 200)
	rel, _ := done["path"].(string)
	if done["name"] != "IMG_0001.png" || done["size"] != float64(len(payload)) || !strings.HasPrefix(rel, ".cage/inbox/") || !strings.HasSuffix(rel, "-IMG_0001.png") || len(rel) != len(".cage/inbox/")+9+len("IMG_0001.png") {
		t.Fatalf("finish reply: %v", done)
	}
	written, err := os.ReadFile(filepath.Join(project, filepath.FromSlash(rel)))
	if err != nil || !bytes.Equal(written, payload) {
		t.Fatalf("written file differs: %v", err)
	}
	if ignore, err := os.ReadFile(filepath.Join(project, ".cage", "inbox", ".gitignore")); err != nil || string(ignore) != "*\n" {
		t.Fatalf("inbox .gitignore: %q %v", ignore, err)
	}
	if _, err := os.Stat(filepath.Join(project, ".gitignore")); !os.IsNotExist(err) {
		t.Fatal("root .gitignore must stay untouched")
	}
	uploadOp(t, s, id, map[string]any{"op": "finish", "upload_id": upload}, 410)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": 0, "data": "eA=="}, 410)
	if len(s.mobileUploads.uploads) != 0 {
		t.Fatal("finished uploads remain registered")
	}

	// A second file with the same name gets its own path.
	small := uploadOp(t, s, id, map[string]any{"op": "start", "size": 3, "name": "IMG_0001.png"}, 200)["upload_id"].(string)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": small, "offset": 0, "data": base64.StdEncoding.EncodeToString([]byte("abc"))}, 200)
	if again := uploadOp(t, s, id, map[string]any{"op": "finish", "upload_id": small}, 200); again["path"] == rel {
		t.Fatal("upload overwrote an earlier file")
	}
}

func TestMobileCLIUploadLimits(t *testing.T) {
	s, project, id := mobileUploadTestSession(t)
	uploadOp(t, s, id, map[string]any{"op": "start", "size": mobileUploadLimit + 1, "name": "big.mov"}, 413)
	uploadOp(t, s, id, map[string]any{"op": "start", "size": 0, "name": "empty.txt"}, 400)
	uploadOp(t, s, id, map[string]any{"op": "start", "size": -1, "name": "neg.txt"}, 400)
	uploadOp(t, s, id, map[string]any{"op": "bogus"}, 400)
	before := len(uploadTempFiles(t))
	var ids []string
	for range mobileUploadPerSession {
		ids = append(ids, uploadOp(t, s, id, map[string]any{"op": "start", "size": mobileUploadLimit, "name": "a.bin"}, 200)["upload_id"].(string))
	}
	uploadOp(t, s, id, map[string]any{"op": "start", "size": 10, "name": "a.bin"}, 429)
	// Oversized and malformed chunks.
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 0, "data": base64.StdEncoding.EncodeToString(make([]byte, mobileUploadMaxChunk+1))}, 400)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 0, "data": "not base64!"}, 400)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 0, "data": ""}, 400)
	// Another session cannot touch these uploads.
	other := uuid.NewString()
	if _, err := s.mobileCLI.create(s.profile, project, other); err != nil {
		t.Fatal(err)
	}
	uploadOp(t, s, other, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 0, "data": "eA=="}, 410)
	uploadOp(t, s, other, map[string]any{"op": "cancel", "upload_id": ids[0]}, 200)
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 0, "data": "eA=="}, 200)
	for _, upload := range ids {
		uploadOp(t, s, id, map[string]any{"op": "cancel", "upload_id": upload}, 200)
	}
	if len(s.mobileUploads.uploads) != 0 || len(uploadTempFiles(t)) != before {
		t.Fatal("cancel left uploads or temporary files behind")
	}
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": ids[0], "offset": 1, "data": "eA=="}, 410)
}

func TestMobileCLIUploadExpiresWhenIdle(t *testing.T) {
	s, _, id := mobileUploadTestSession(t)
	previous := mobileUploadIdle
	mobileUploadIdle = 50 * time.Millisecond
	t.Cleanup(func() { mobileUploadIdle = previous })
	before := len(uploadTempFiles(t))
	upload := uploadOp(t, s, id, map[string]any{"op": "start", "size": 10, "name": "a.txt"}, 200)["upload_id"].(string)
	deadline := time.Now().Add(5 * time.Second)
	for {
		s.mobileUploads.mu.Lock()
		left := len(s.mobileUploads.uploads)
		s.mobileUploads.mu.Unlock()
		if left == 0 && len(uploadTempFiles(t)) == before {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("idle upload was not removed")
		}
		time.Sleep(10 * time.Millisecond)
	}
	uploadOp(t, s, id, map[string]any{"op": "chunk", "upload_id": upload, "offset": 0, "data": "eA=="}, 410)
}

func TestMobileCLIUploadRequiresAuthorizedSession(t *testing.T) {
	s, _, id := mobileUploadTestSession(t)
	uploadOp(t, s, uuid.NewString(), map[string]any{"op": "start", "size": 1, "name": "a.txt"}, 404)
	// A session whose project is no longer granted is refused.
	elsewhere, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	foreign := uuid.NewString()
	if _, err := s.mobileCLI.create(s.profile, elsewhere, foreign); err != nil {
		t.Fatal(err)
	}
	uploadOp(t, s, foreign, map[string]any{"op": "start", "size": 1, "name": "a.txt"}, 403)
	if _, err := os.Stat(filepath.Join(elsewhere, ".cage")); !os.IsNotExist(err) {
		t.Fatal("refused upload touched the project")
	}
	data, _ := json.Marshal(map[string]any{"op": "start", "size": 1, "name": "a.txt"})
	if w := request(s, "POST", "/api/mobile/cli/sessions/"+id+"/upload", s.origin, string(data), false); w.Code != 401 {
		t.Fatalf("unauthenticated upload: %d", w.Code)
	}
	s.account.lock()
	uploadOp(t, s, id, map[string]any{"op": "start", "size": 1, "name": "a.txt"}, 423)
}

func TestSanitizeUploadName(t *testing.T) {
	long := strings.Repeat("长", 60) + ".jpeg"
	for _, tc := range []struct{ in, want string }{
		{"IMG_0001.png", "IMG_0001.png"},
		{"../../etc/passwd", "passwd"},
		{`C:\Users\me\report.pdf`, "report.pdf"},
		{".bashrc", "bashrc"},
		{"...hidden.txt", "hidden.txt"},
		{"a\x00b\nc\u202e.txt", "ab_c.txt"},
		{"what?:*.md", "what___.md"},
		{"", "file"},
		{"..", "file"},
		{"/", "file"},
		{".png", "png"},
		{" spaced name .txt ", "spaced_name.txt"},
		{"My Doc.pdf", "My_Doc.pdf"},
		{"tab\there.txt", "tab_here.txt"},
		{"no\u00a0break\u3000wide.txt", "no_break_wide.txt"},
		{"\u00a0\t.txt", "txt"},
		{"trailing...", "trailing"},
		{"bad\xffutf8.txt", "badutf8.txt"},
		{strings.Repeat("a", 300) + ".tar", strings.Repeat("a", 96) + ".tar"},
		{"x." + strings.Repeat("e", 40), ("x." + strings.Repeat("e", 40))},
	} {
		if got := sanitizeUploadName(tc.in); got != tc.want {
			t.Errorf("sanitizeUploadName(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
	got := sanitizeUploadName(long)
	if len(got) > mobileUploadNameLimit || !strings.HasSuffix(got, ".jpeg") || !strings.HasPrefix(got, "长") || !utf8Valid(got) {
		t.Fatalf("long name: %q (%d bytes)", got, len(got))
	}
}

func utf8Valid(s string) bool { return strings.ToValidUTF8(s, "\uFFFD") == s }

func TestMobileCLIUploadWhitespaceName(t *testing.T) {
	s, _, id := mobileUploadTestSession(t)
	rel := uploadSmall(t, s, id, "My Doc.pdf", []byte("pdf"))
	if !strings.HasSuffix(rel, "-My_Doc.pdf") || strings.ContainsFunc(rel, unicode.IsSpace) {
		t.Fatalf("path %q is not @-mention safe", rel)
	}
}

// A project reached through a linked directory (macOS /tmp -> /private/tmp,
// a linked home folder) still receives files, inside the real folder.
func TestMobileCLIUploadProjectUnderLinkedDirectory(t *testing.T) {
	real, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(real, "proj"), 0o755); err != nil {
		t.Fatal(err)
	}
	link := filepath.Join(t.TempDir(), "linked")
	if err := os.Symlink(real, link); err != nil {
		t.Skip("symlinks unavailable:", err)
	}
	project := filepath.Join(link, "proj")
	s, id := mobileUploadTestSessionAt(t, testServer(t), project)
	rel := uploadSmall(t, s, id, "note.txt", []byte("hello"))
	if got, err := os.ReadFile(filepath.Join(real, "proj", filepath.FromSlash(rel))); err != nil || string(got) != "hello" {
		t.Fatalf("file not written to the real project: %q %v", got, err)
	}

	// The project folder itself turning into a link is still refused.
	moved := filepath.Join(real, "moved")
	if err := os.Mkdir(moved, 0o755); err != nil {
		t.Fatal(err)
	}
	swapped := filepath.Join(real, "swapped")
	if err := os.Symlink(moved, swapped); err != nil {
		t.Fatal(err)
	}
	s2, id2 := mobileUploadTestSessionAt(t, testServer(t), filepath.Join(link, "swapped"))
	upload := uploadOp(t, s2, id2, map[string]any{"op": "start", "size": 1, "name": "a.txt"}, 200)["upload_id"].(string)
	uploadOp(t, s2, id2, map[string]any{"op": "chunk", "upload_id": upload, "offset": 0, "data": "eA=="}, 200)
	uploadOp(t, s2, id2, map[string]any{"op": "finish", "upload_id": upload}, 409)
	if _, err := os.Stat(filepath.Join(moved, ".cage")); !os.IsNotExist(err) {
		t.Fatal("upload followed a linked project folder")
	}
}

func TestMobileCLIUploadPrunesOldInboxFiles(t *testing.T) {
	s, project, id := mobileUploadTestSession(t)
	fresh := uploadSmall(t, s, id, "fresh.txt", []byte("new"))
	inbox := filepath.Join(project, ".cage", "inbox")
	old := time.Now().Add(-mobileUploadInboxMaxAge - time.Hour)
	stale := filepath.Join(inbox, "deadbeef-old.txt")
	if err := os.WriteFile(stale, []byte("old"), 0o644); err != nil {
		t.Fatal(err)
	}
	// An old directory and an old link (to a file outside the inbox) are left alone.
	staleDir := filepath.Join(inbox, "olddir")
	if err := os.Mkdir(staleDir, 0o755); err != nil {
		t.Fatal(err)
	}
	outside := filepath.Join(project, "keep.txt")
	if err := os.WriteFile(outside, []byte("keep"), 0o644); err != nil {
		t.Fatal(err)
	}
	staleLink := filepath.Join(inbox, "oldlink")
	linked := os.Symlink(outside, staleLink) == nil
	for _, p := range []string{stale, staleDir, outside, filepath.Join(inbox, ".gitignore")} {
		if err := os.Chtimes(p, old, old); err != nil {
			t.Fatal(err)
		}
	}
	upload := uploadOp(t, s, id, map[string]any{"op": "start", "size": 1, "name": "a.txt"}, 200)["upload_id"].(string)
	uploadOp(t, s, id, map[string]any{"op": "cancel", "upload_id": upload}, 200)
	if _, err := os.Stat(stale); !os.IsNotExist(err) {
		t.Fatal("stale inbox file was not removed")
	}
	for _, p := range []string{filepath.Join(project, filepath.FromSlash(fresh)), staleDir, outside, filepath.Join(inbox, ".gitignore")} {
		if _, err := os.Stat(p); err != nil {
			t.Fatalf("%s was removed: %v", p, err)
		}
	}
	if linked {
		if _, err := os.Lstat(staleLink); err != nil {
			t.Fatal("inbox link was removed")
		}
	}

	// An inbox that is a link is never entered.
	elsewhere := t.TempDir()
	victim := filepath.Join(elsewhere, "victim.txt")
	if err := os.WriteFile(victim, []byte("v"), 0o644); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(victim, old, old)
	if err := os.RemoveAll(inbox); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(elsewhere, inbox); err != nil {
		t.Skip("symlinks unavailable:", err)
	}
	pruneMobileUploadInbox(project, time.Now())
	if _, err := os.Stat(victim); err != nil {
		t.Fatal("pruning followed a linked inbox")
	}
}
