package workbench

import (
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"
)

// Phones detect these routes through the capability flags of
// GET /api/mobile/cli/projects ("changes", "usage", "states").
const (
	mobileChangesLimit = 512 << 10
	mobileChangeFiles  = 300
)

var toolName = regexp.MustCompile(`^[a-zA-Z0-9_.:-]{1,128}$`)

func boundedToolName(name string) string {
	if toolName.MatchString(name) {
		return name
	}
	return ""
}

type changeLine struct {
	Kind string `json:"kind"`
	Old  *int   `json:"old"`
	New  *int   `json:"new"`
	Text string `json:"text"`
}

type changeHunk struct {
	OldStart *int         `json:"old_start"`
	NewStart *int         `json:"new_start"`
	Lines    []changeLine `json:"lines"`
}

type changedFile struct {
	Path      string       `json:"path"`
	Added     int          `json:"added"`
	Removed   int          `json:"removed"`
	Binary    bool         `json:"binary"`
	Truncated bool         `json:"truncated"`
	Hunks     []changeHunk `json:"hunks"`
}

type sessionChanges struct {
	Files     []changedFile `json:"files"`
	Added     int           `json:"added"`
	Removed   int           `json:"removed"`
	Truncated bool          `json:"truncated"`
}

// clamp re-checks the guest's answer: workspace-relative paths only, known
// line kinds, and the response bound for the phone link.
func (c *sessionChanges) clamp() {
	files := make([]changedFile, 0, len(c.Files))
	budget := mobileChangesLimit - 1024
	c.Added, c.Removed = 0, 0
	for _, file := range c.Files {
		if len(files) >= mobileChangeFiles {
			c.Truncated = true
			break
		}
		if !relativeChangePath(file.Path) || file.Added < 0 || file.Removed < 0 {
			continue
		}
		if file.Hunks == nil || file.Binary {
			file.Hunks = []changeHunk{}
		}
		for _, hunk := range file.Hunks {
			for _, line := range hunk.Lines {
				if line.Kind != "context" && line.Kind != "add" && line.Kind != "del" {
					file.Hunks, file.Truncated = []changeHunk{}, true
				}
			}
		}
		size := changeSize(file)
		if size > budget && len(file.Hunks) > 0 {
			file.Hunks, file.Truncated, c.Truncated = []changeHunk{}, true, true
			size = changeSize(file)
		}
		if size > budget {
			c.Truncated = true
			continue
		}
		budget -= size
		c.Added += file.Added
		c.Removed += file.Removed
		files = append(files, file)
	}
	c.Files = files
}

func changeSize(file changedFile) int {
	data, _ := json.Marshal(file)
	return len(data) + 1
}

func relativeChangePath(path string) bool {
	if path == "" || len(path) > 4096 || strings.ContainsAny(path, "\x00\\") || strings.HasPrefix(path, "/") || len(path) > 1 && path[1] == ':' {
		return false
	}
	for _, part := range strings.Split(path, "/") {
		if part == "" || part == "." || part == ".." {
			return false
		}
	}
	return true
}

// GET /api/mobile/cli/sessions/{id}/changes lists the files the session's
// Claude Code changed, read from its transcript in the guest. Workspace files
// are not read and paths outside the session's project are omitted.
func (s *Server) mobileSessionChanges(w http.ResponseWriter, r *http.Request) {
	view, _, ok := s.authorizedMobileSessionRecord(w, r)
	if !ok {
		return
	}
	m := &s.mobileCLI
	m.mu.Lock()
	record, err := m.record(s.profile, view.ID)
	var input map[string]any
	if err == nil {
		input = map[string]any{"cli_id": record.CLIID, "config": record.GuestConfig, "connection": record.Connection,
			"account": record.Account.GuestID, "root": guestPath(record.Workspace)}
	}
	m.mu.Unlock()
	if err != nil {
		http.Error(w, "无法读取主机上的 CLI 会话记录", 500)
		return
	}
	var result sessionChanges
	if err := s.runCLIChannel(r.Context(), "changes", input, &result); err != nil {
		if errors.Is(err, errMobileLocked) {
			http.Error(w, err.Error(), http.StatusLocked)
			return
		}
		http.Error(w, err.Error(), http.StatusServiceUnavailable)
		return
	}
	result.clamp()
	jsonReply(w, result)
}

type mobileQuotaWindow struct {
	UsedPercentage float64 `json:"used_percentage"`
	ResetsAt       string  `json:"resets_at,omitempty"`
}

type mobileQuota struct {
	Available    bool               `json:"available"`
	AccountID    string             `json:"account_id,omitempty"`
	AccountLabel string             `json:"account_label,omitempty"`
	FiveHour     *mobileQuotaWindow `json:"five_hour,omitempty"`
	SevenDay     *mobileQuotaWindow `json:"seven_day,omitempty"`
	ObservedAt   string             `json:"observed_at,omitempty"`
	Status       string             `json:"status,omitempty"`
	CheckedAt    string             `json:"checked_at,omitempty"`
	Refreshing   bool               `json:"refreshing,omitempty"`
}

func unixRFC3339(value int64) string {
	if value <= 0 {
		return ""
	}
	return time.Unix(value, 0).UTC().Format(time.RFC3339)
}

func quotaWindow(window *claudeWindow) *mobileQuotaWindow {
	if !validClaudeWindow(window) {
		return nil
	}
	return &mobileQuotaWindow{UsedPercentage: window.UsedPercentage, ResetsAt: unixRFC3339(window.ResetsAt)}
}

// mobileQuotaView answers from the cached account record only.
func mobileQuotaView(account *claudeAccount) mobileQuota {
	if account == nil || account.Quota == nil {
		return mobileQuota{}
	}
	view := mobileQuota{AccountID: account.ID, AccountLabel: account.Label, Status: account.UsageStatus,
		FiveHour: quotaWindow(account.Quota.FiveHour), SevenDay: quotaWindow(account.Quota.SevenDay),
		ObservedAt: unixRFC3339(account.Quota.ObservedAt), CheckedAt: unixRFC3339(account.UsageCheckedAt)}
	if view.FiveHour == nil && view.SevenDay == nil {
		return mobileQuota{}
	}
	view.Available = true
	return view
}

// The account of a session (?session=<id>) or, without one, the default
// subscription: the guest's default login if registered, otherwise the first
// enabled account in roster order.
func quotaAccount(list claudeAccountList, selection *claudeSelection) *claudeAccount {
	if selection != nil {
		if selection.ID != "" {
			return list.find(selection.ID)
		}
		if selection.GuestID != "" && selection.GuestID != "default" {
			return nil
		}
	}
	for i := range list.Accounts {
		if list.Accounts[i].Source == "default" {
			return &list.Accounts[i]
		}
	}
	if selection != nil {
		return nil
	}
	for i := range list.Accounts {
		if list.Accounts[i].Enabled && list.Accounts[i].Status == "ready" {
			return &list.Accounts[i]
		}
	}
	return nil
}

// GET /api/mobile/cli/usage[?session=<id>] returns the cached subscription
// quota at once. A stale reading starts one background check, at most once per
// claudeUsageInterval per account, through the same path as the account panel.
func (s *Server) mobileUsage(w http.ResponseWriter, r *http.Request) {
	query := r.URL.Query()
	var selection *claudeSelection
	if len(query) > 0 {
		id := query.Get("session")
		if len(query) != 1 || len(query["session"]) != 1 || !mobileID(id) {
			http.Error(w, "会话编号无效", 400)
			return
		}
		m := &s.mobileCLI
		m.mu.Lock()
		record, err := m.record(s.profile, id)
		var workspace string
		var account claudeSelection
		if err == nil && record.Deleted {
			err = os.ErrNotExist
		}
		if err == nil {
			workspace, account = record.Workspace, record.Account
		}
		m.mu.Unlock()
		if errors.Is(err, os.ErrNotExist) {
			http.NotFound(w, r)
			return
		}
		if err != nil {
			http.Error(w, "无法读取主机上的 CLI 会话记录", 500)
			return
		}
		if _, err := s.projectWorkspace(workspace); err != nil {
			http.Error(w, "项目未授权或已不可用", 403)
			return
		}
		selection = &account
	}
	m := &s.claudeAccounts
	m.mu.Lock()
	list, err := s.loadClaudeAccounts()
	if err != nil {
		m.mu.Unlock()
		http.Error(w, err.Error(), 500)
		return
	}
	account := quotaAccount(list, selection)
	view := mobileQuotaView(account)
	var target *claudeUsageTarget
	if account != nil && !account.CodeUnlinked && account.Status == "ready" && account.Email != "" && claudeUsageDue(account.UsageCheckedAt) {
		subject := claudeIdentityHash(account.Email, account.Organization)
		eligible := account.Source != "default" || (m.defaultError == nil && m.defaultReading.subject() == subject)
		if last, ok := m.mobileUsageAt[subject]; eligible && (!ok || time.Since(last) >= claudeUsageInterval || time.Since(last) < 0) {
			if m.mobileUsageAt == nil {
				m.mobileUsageAt = map[string]time.Time{}
			}
			m.mobileUsageAt[subject] = time.Now()
			target = &claudeUsageTarget{account.ID, account.guestID(), subject}
		}
	}
	m.mu.Unlock()
	if target != nil && s.startMobileUsageCheck(*target) {
		view.Refreshing = true
	}
	jsonReply(w, view)
}

func (s *Server) startMobileUsageCheck(target claudeUsageTarget) bool {
	if s.usageAvailability() != nil {
		return false
	}
	epoch, unlocked := s.account.access()
	if !unlocked {
		return false
	}
	ctx, finish, err := s.beginActivity(epoch)
	if err != nil {
		return false
	}
	go func() {
		defer finish()
		_ = s.checkClaudeUsage(ctx, target, true)
	}()
	return true
}
