package workbench

import (
	"encoding/base64"
	"errors"
	"io"
	"io/fs"
	"net/http"
	"os"
	"path"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"

	"github.com/Lee-xeo/Claude-Cage/internal/paths"
	"github.com/google/uuid"
)

// Phone "share to session": the phone streams a file in sequential chunks,
// then the host places it inside the session's project, where a following
// message can reference it by its project-relative path. Chunk sizes match
// the desktop photo upload so a request always fits the device link's 72 KiB
// body limit (48 KiB raw = 64 KiB base64 plus the JSON envelope).
const (
	mobileUploadLimit         = mobileMediaLimit
	mobileUploadChunkSize     = mobileDesktopUploadChunkSize
	mobileUploadMaxChunk      = mobileDesktopUploadMaxChunk
	mobileUploadPerSession    = 4
	mobileUploadHostLimit     = 8
	mobileUploadNameLimit     = 100
	mobileUploadInbox         = ".cage/inbox"
	mobileUploadInboxIgnore   = "*\n"
	mobileUploadRequestLimit  = 72 << 10
	mobileUploadMimeLimit     = 255
	mobileUploadRawNameLimit  = 1024
	mobileUploadExtLimit      = 16
	mobileUploadFallbackName  = "file"
	mobileUploadTempPattern   = "cage-mobile-upload-*"
	mobileUploadShortIDLength = 8
	mobileUploadInboxMaxAge   = 7 * 24 * time.Hour
	mobileUploadPruneLimit    = 1000
)

// mobileUploadIdle removes an upload the phone abandoned. A variable for tests.
var mobileUploadIdle = 10 * time.Minute

type mobileCLIUpload struct {
	mu       sync.Mutex
	id       string
	session  string
	name     string
	size     int64
	written  int64
	tempPath string
	file     *os.File
	timer    *time.Timer
	closed   bool
}

// Uploads are bounded per session and per host, so a phone cannot fill the
// host's temporary directory. Idle uploads are removed by their timer.
type mobileCLIUploads struct {
	mu      sync.Mutex
	uploads map[string]*mobileCLIUpload
}

type mobileCLIUploadRequest struct {
	Op       string `json:"op"`
	UploadID string `json:"upload_id,omitempty"`
	Size     int64  `json:"size,omitempty"`
	Name     string `json:"name,omitempty"`
	Mime     string `json:"mime,omitempty"`
	Offset   int64  `json:"offset,omitempty"`
	Data     string `json:"data,omitempty"`
}

// Caller holds u.mu.
func (u *mobileCLIUpload) discardLocked() {
	u.closed = true
	if u.timer != nil {
		u.timer.Stop()
	}
	if u.file != nil {
		_ = u.file.Close()
		u.file = nil
	}
	if u.tempPath != "" {
		_ = os.Remove(u.tempPath)
		u.tempPath = ""
	}
}

func (m *mobileCLIUploads) get(session, id string) *mobileCLIUpload {
	m.mu.Lock()
	defer m.mu.Unlock()
	up := m.uploads[id]
	if up == nil || up.session != session {
		return nil
	}
	return up
}

// take removes the upload from the table; the caller then owns its cleanup.
func (m *mobileCLIUploads) take(session, id string) *mobileCLIUpload {
	m.mu.Lock()
	defer m.mu.Unlock()
	up := m.uploads[id]
	if up == nil || up.session != session {
		return nil
	}
	delete(m.uploads, id)
	return up
}

func (m *mobileCLIUploads) discard(session, id string) {
	if up := m.take(session, id); up != nil {
		up.mu.Lock()
		up.discardLocked()
		up.mu.Unlock()
	}
}

func (m *mobileCLIUploads) start(session, name string, size int64) (*mobileCLIUpload, int) {
	tmp, err := os.CreateTemp("", mobileUploadTempPattern)
	if err != nil {
		return nil, http.StatusInternalServerError
	}
	_ = tmp.Chmod(0o600)
	up := &mobileCLIUpload{id: uuid.NewString(), session: session, name: name, size: size, tempPath: tmp.Name(), file: tmp}
	m.mu.Lock()
	count := 0
	for _, other := range m.uploads {
		if other.session == session {
			count++
		}
	}
	if count >= mobileUploadPerSession || len(m.uploads) >= mobileUploadHostLimit {
		m.mu.Unlock()
		up.discardLocked()
		return nil, http.StatusTooManyRequests
	}
	if m.uploads == nil {
		m.uploads = make(map[string]*mobileCLIUpload)
	}
	m.uploads[up.id] = up
	up.timer = time.AfterFunc(mobileUploadIdle, func() { m.discard(session, up.id) })
	m.mu.Unlock()
	return up, 0
}

// sanitizeUploadName keeps only a plain base name a phone suggested: no
// directories, control characters, leading dots or reserved characters, at
// most mobileUploadNameLimit bytes with its extension preserved. Whitespace
// becomes "_": the phone references the file as "@<path>", and Claude Code's
// @-mentions end at the first whitespace.
func sanitizeUploadName(raw string) string {
	raw = strings.ToValidUTF8(raw, "")
	raw = strings.ReplaceAll(raw, `\`, "/")
	if i := strings.LastIndex(raw, "/"); i >= 0 {
		raw = raw[i+1:]
	}
	var b strings.Builder
	for _, r := range raw {
		switch {
		case unicode.IsSpace(r):
			// Before the control check: tabs and newlines are both. Spaces
			// stay until the trimming below, then become "_".
			b.WriteRune(' ')
		case unicode.IsControl(r) || r == utf8.RuneError || unicode.Is(unicode.Cf, r):
		case strings.ContainsRune(`<>:"|?*`, r):
			b.WriteRune('_')
		default:
			b.WriteRune(r)
		}
	}
	name := strings.TrimLeft(strings.TrimSpace(b.String()), ". ")
	name = strings.TrimRight(name, ". ")
	ext := path.Ext(name)
	if len(ext) > mobileUploadExtLimit || ext == name {
		ext = ""
	}
	stem := strings.TrimRight(strings.TrimSuffix(name, ext), ". ")
	if stem == "" {
		stem = mobileUploadFallbackName
	}
	limit := mobileUploadNameLimit - len(ext)
	for len(stem) > limit {
		_, size := utf8.DecodeLastRuneInString(stem)
		stem = stem[:len(stem)-size]
	}
	stem = strings.TrimRight(stem, ". ")
	if stem == "" {
		stem = mobileUploadFallbackName
	}
	return strings.ReplaceAll(stem+ext, " ", "_")
}

func (s *Server) mobileSessionUpload(w http.ResponseWriter, r *http.Request) {
	var in mobileCLIUploadRequest
	if !readJSON(w, r, &in, mobileUploadRequestLimit) {
		return
	}
	if in.Op != "start" && in.Op != "chunk" && in.Op != "finish" && in.Op != "cancel" {
		http.Error(w, "上传操作无效", http.StatusBadRequest)
		return
	}
	// Same session admission as media: the host record, its granted project
	// and the account lock (enforced by the handler middleware). Chunks must
	// not trigger a guest scan of the conversation.
	view, _, ok := s.authorizedMobileSessionRecord(w, r)
	if !ok {
		return
	}
	if in.Op == "cancel" {
		s.mobileUploads.discard(view.ID, in.UploadID)
		jsonReply(w, map[string]bool{"ok": true})
		return
	}
	if view.Archived {
		s.mobileUploads.discard(view.ID, in.UploadID)
		http.Error(w, "此会话已归档，请先在设置中的已归档会话撤销归档", http.StatusGone)
		return
	}
	if isClientMountPath(view.Workspace) {
		http.Error(w, "此项目当前无法接收文件。", http.StatusConflict)
		return
	}
	switch in.Op {
	case "start":
		if in.Size <= 0 {
			http.Error(w, "文件大小无效", http.StatusBadRequest)
			return
		}
		if in.Size > mobileUploadLimit {
			http.Error(w, "手机支持发送 48 MiB 以内的文件。", http.StatusRequestEntityTooLarge)
			return
		}
		if len(in.Name) > mobileUploadRawNameLimit || len(in.Mime) > mobileUploadMimeLimit {
			http.Error(w, "文件名无效", http.StatusBadRequest)
			return
		}
		up, status := s.mobileUploads.start(view.ID, sanitizeUploadName(in.Name), in.Size)
		if up == nil {
			if status == http.StatusTooManyRequests {
				http.Error(w, "同时上传的文件数量已达上限，请等待当前上传完成", status)
			} else {
				http.Error(w, "无法准备上传缓冲，请稍后重试", status)
			}
			return
		}
		pruneMobileUploadInbox(view.Workspace, time.Now())
		jsonReply(w, map[string]any{"upload_id": up.id, "chunk_size": mobileUploadChunkSize})

	case "chunk":
		up := s.mobileUploads.get(view.ID, in.UploadID)
		if up == nil {
			http.Error(w, "上传会话不存在或已结束，请重试", http.StatusGone)
			return
		}
		up.mu.Lock()
		defer up.mu.Unlock()
		if up.closed {
			http.Error(w, "上传会话不存在或已结束，请重试", http.StatusGone)
			return
		}
		if in.Offset != up.written {
			http.Error(w, "文件分片顺序不匹配，请重试", http.StatusConflict)
			return
		}
		raw, err := base64.StdEncoding.Strict().DecodeString(in.Data)
		if err != nil || len(raw) == 0 || len(raw) > mobileUploadMaxChunk || up.written+int64(len(raw)) > up.size {
			http.Error(w, "文件分片数据无效或超出声明大小", http.StatusBadRequest)
			return
		}
		if _, err := up.file.Write(raw); err != nil {
			s.mobileUploads.take(view.ID, up.id)
			up.discardLocked()
			http.Error(w, "写入上传缓冲失败，请重试", http.StatusInternalServerError)
			return
		}
		up.written += int64(len(raw))
		up.timer.Reset(mobileUploadIdle)
		jsonReply(w, map[string]any{"upload_id": up.id, "received": up.written})

	case "finish":
		up := s.mobileUploads.take(view.ID, in.UploadID)
		if up == nil {
			http.Error(w, "上传会话不存在或已结束，请重试", http.StatusGone)
			return
		}
		up.mu.Lock()
		defer func() {
			up.discardLocked()
			up.mu.Unlock()
		}()
		if up.closed {
			http.Error(w, "上传会话不存在或已结束，请重试", http.StatusGone)
			return
		}
		if up.written != up.size {
			http.Error(w, "文件未完整收到，请重试", http.StatusBadRequest)
			return
		}
		rel, status, err := s.placeMobileUpload(view.Workspace, up)
		if err != nil {
			http.Error(w, err.Error(), status)
			return
		}
		jsonReply(w, map[string]any{"path": rel, "name": up.name, "size": up.size})
	}
}

// placeMobileUpload copies a complete upload into the project's inbox. Project
// folders are host directories shared into the guest at guestPath(workspace),
// so the host writes them directly, confined to the project by os.Root, and
// the session sees the same project-relative path.
func (s *Server) placeMobileUpload(workspace string, up *mobileCLIUpload) (string, int, error) {
	changed := errors.New("项目目录已变化，请重新打开项目。")
	canonical, ok := mobileUploadProjectRoot(workspace)
	if !ok {
		return "", http.StatusConflict, changed
	}
	root, err := os.OpenRoot(canonical)
	if err != nil {
		return "", http.StatusNotFound, errors.New("项目目录暂时不可用。")
	}
	defer root.Close()
	unavailable := errors.New("无法写入项目中的 .cage/inbox 目录，请检查目录权限。")
	if err := root.MkdirAll(mobileUploadInbox, 0o755); err != nil {
		return "", http.StatusConflict, unavailable
	}
	// The inbox ignores itself, so shared files never show up as changes in
	// the user's repository and the root .gitignore stays untouched.
	if ignore, err := root.OpenFile(mobileUploadInbox+"/.gitignore", os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644); err == nil {
		_, werr := io.WriteString(ignore, mobileUploadInboxIgnore)
		if cerr := ignore.Close(); werr != nil || cerr != nil {
			_ = root.Remove(mobileUploadInbox + "/.gitignore")
			return "", http.StatusConflict, unavailable
		}
	} else if !errors.Is(err, fs.ErrExist) {
		return "", http.StatusConflict, unavailable
	}
	if _, err := up.file.Seek(0, io.SeekStart); err != nil {
		return "", http.StatusInternalServerError, errors.New("读取上传缓冲失败，请重试")
	}
	for range 4 {
		rel := mobileUploadInbox + "/" + strings.ReplaceAll(uuid.NewString(), "-", "")[:mobileUploadShortIDLength] + "-" + up.name
		target, err := root.OpenFile(rel, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o644)
		if errors.Is(err, fs.ErrExist) {
			continue
		}
		if err != nil {
			return "", http.StatusConflict, unavailable
		}
		n, err := io.Copy(target, io.LimitReader(up.file, up.size+1))
		if cerr := target.Close(); err == nil {
			err = cerr
		}
		if err != nil || n != up.size {
			_ = root.Remove(rel)
			return "", http.StatusConflict, unavailable
		}
		return rel, 0, nil
	}
	return "", http.StatusConflict, unavailable
}

// mobileUploadProjectRoot is the project folder's canonical path, and whether
// it still is the folder the project was granted as. A project reached through
// a linked ancestor (macOS /tmp -> /private/tmp, a linked home) is accepted:
// only the project folder itself must not have become a link, as moving the
// project away and linking elsewhere would make the host write somewhere the
// session does not see. os.Root then confines writes to the canonical folder.
func mobileUploadProjectRoot(workspace string) (string, bool) {
	canonical, err := paths.Real(workspace)
	if err != nil {
		return "", false
	}
	if paths.Equal(canonical, paths.Host(workspace)) {
		return canonical, true
	}
	info, err := os.Lstat(workspace)
	if err != nil || !info.IsDir() || info.Mode()&(fs.ModeSymlink|fs.ModeIrregular) != 0 {
		return "", false
	}
	parent, err := paths.Real(filepath.Dir(workspace))
	if err != nil || !paths.Equal(canonical, paths.Join(parent, filepath.Base(workspace))) {
		return "", false
	}
	return canonical, true
}

// pruneMobileUploadInbox removes shared files older than a week from the
// project's inbox, best effort. Links are never followed: the inbox and its
// parent must be real directories, and only regular files are removed.
func pruneMobileUploadInbox(workspace string, now time.Time) {
	canonical, ok := mobileUploadProjectRoot(workspace)
	if !ok {
		return
	}
	root, err := os.OpenRoot(canonical)
	if err != nil {
		return
	}
	defer root.Close()
	for _, dir := range []string{path.Dir(mobileUploadInbox), mobileUploadInbox} {
		if info, err := root.Lstat(dir); err != nil || !info.IsDir() || info.Mode()&fs.ModeSymlink != 0 {
			return
		}
	}
	inbox, err := root.Open(mobileUploadInbox)
	if err != nil {
		return
	}
	entries, _ := inbox.ReadDir(mobileUploadPruneLimit)
	_ = inbox.Close()
	for _, entry := range entries {
		if entry.Name() == ".gitignore" || !entry.Type().IsRegular() {
			continue
		}
		rel := mobileUploadInbox + "/" + entry.Name()
		info, err := root.Lstat(rel)
		if err != nil || !info.Mode().IsRegular() || now.Sub(info.ModTime()) < mobileUploadInboxMaxAge {
			continue
		}
		_ = root.Remove(rel)
	}
}
