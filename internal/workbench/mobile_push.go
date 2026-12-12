package workbench

import (
	"context"
	"encoding/hex"
	"encoding/json"
	"io"
	"mime"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/Lee-xeo/Claude-Cage/internal/apns"
	"github.com/Lee-xeo/Claude-Cage/internal/diagnostics"
)

const (
	mobilePushPath        = "/api/mobile/cli/push"
	pushActivityPath      = mobilePushPath + "/activity"
	pushBodyLimit         = 2 << 10
	pushActivityLimit     = 3
	pushActivityTTL       = 8 * time.Hour
	pushAlertTTL          = 2 * time.Minute
	pushActivityUpdateTTL = 30 * time.Second
	pushTrackLimit        = 24
	pushTrackTTL          = 24 * time.Hour
	pushInterval          = 5 * time.Second
	pushQueueLimit        = 32
	pushWriteLimit        = 20 // per paired identity per minute, including rejected writes
)

type mobilePushSender interface {
	Send(context.Context, apns.Notification) error
}

type mobilePushOptions struct {
	Enabled    bool   `json:"enabled"`
	Token      string `json:"token"`
	Route      string `json:"route"`
	Waiting    bool   `json:"waiting"`
	Done       bool   `json:"done"`
	Error      bool   `json:"error"`
	Activities bool   `json:"activities"`
	QuietStart *int   `json:"quiet_start,omitempty"`
	QuietEnd   *int   `json:"quiet_end,omitempty"`
	Timezone   string `json:"timezone,omitempty"`
}

type phonePushRegistration struct {
	mobilePushOptions
	Scope string `json:"scope"`
}

type phonePushActivity struct {
	Target  pushTarget
	Token   string
	Expires time.Time
	Last    pushObservation
}

type phonePushRuntime struct {
	ctx        context.Context
	cancel     context.CancelFunc
	activities map[string]phonePushActivity
	window     time.Time
	writes     int
	changed    time.Time
}

// A setting change invalidates queued work and cancels any admitted send.
// Pair removal uses the same cancellation, independently of the current room.
func (p *phonePushRuntime) invalidate() {
	if p.cancel != nil {
		p.cancel()
	}
	p.ctx, p.cancel = nil, nil
	for id, activity := range p.activities {
		activity.Last = pushObservation{}
		p.activities[id] = activity
	}
}

func (p *phonePushRuntime) generation() context.Context {
	if p.ctx == nil {
		p.ctx, p.cancel = context.WithCancel(context.Background())
	}
	return p.ctx
}

func (p *phonePushRuntime) admit(now time.Time) bool {
	if now.Sub(p.window) >= time.Minute || now.Before(p.window) {
		p.window, p.writes = now, 0
	}
	if p.writes >= pushWriteLimit {
		return false
	}
	p.writes++
	return true
}

func validPushToken(token string) bool {
	// APNs tokens are opaque/binary; do not assume a fixed length.
	if len(token) < 2 || len(token) > 256 || len(token)%2 != 0 {
		return false
	}
	_, err := hex.DecodeString(token)
	return err == nil
}

func (o mobilePushOptions) quietLocation() (*time.Location, bool) {
	if o.QuietStart == nil && o.QuietEnd == nil && o.Timezone == "" {
		return nil, true
	}
	if o.QuietStart == nil || o.QuietEnd == nil || *o.QuietStart < 0 || *o.QuietStart >= 1440 || *o.QuietEnd < 0 || *o.QuietEnd >= 1440 || *o.QuietStart == *o.QuietEnd || o.Timezone == "" || o.Timezone == "Local" || len(o.Timezone) > 64 {
		return nil, false
	}
	location, err := time.LoadLocation(o.Timezone)
	return location, err == nil
}

func (o mobilePushOptions) quiet(now time.Time) (quiet, valid bool) {
	location, valid := o.quietLocation()
	if !valid || location == nil {
		return false, valid
	}
	hour, minute, _ := now.In(location).Clock()
	minute += hour * 60
	if *o.QuietStart > *o.QuietEnd {
		return minute >= *o.QuietStart || minute < *o.QuietEnd, true
	}
	return minute >= *o.QuietStart && minute < *o.QuietEnd, true
}

func readMobilePushJSON(w http.ResponseWriter, r *http.Request, input any) bool {
	kind, _, _ := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if kind != "application/json" {
		http.Error(w, "JSON is required", http.StatusUnsupportedMediaType)
		return false
	}
	d := json.NewDecoder(http.MaxBytesReader(w, r.Body, pushBodyLimit))
	d.DisallowUnknownFields()
	if d.Decode(input) != nil || d.Decode(new(any)) != io.EOF {
		http.Error(w, "invalid push registration", http.StatusBadRequest)
		return false
	}
	return true
}

// Both endpoints require the server-injected room proof, even when the HTTP
// session belongs to an unlocked or trusted desktop. Recheck under the account
// and pairing mutexes before touching a registration.
func (s *Server) mobilePushPhone(w http.ResponseWriter, r *http.Request, write bool) (*phoneSlot, func()) {
	s.account.mu.Lock()
	s.phones.mu.Lock()
	unlock := func() { s.phones.mu.Unlock(); s.account.mu.Unlock() }
	slot := s.phones.matchPhoneLocked(r)
	if slot == nil {
		unlock()
		http.NotFound(w, r)
		return nil, nil
	}
	if !s.mobileAuthorized(r.Context()) || !s.account.pairedAccessLocked() {
		unlock()
		http.Error(w, "Cage is locked", http.StatusLocked)
		return nil, nil
	}
	if write && !slot.push.admit(time.Now()) {
		unlock()
		http.Error(w, "too many push registration requests", http.StatusTooManyRequests)
		return nil, nil
	}
	return slot, unlock
}

func (a *localAccount) pairedAccessLocked() bool {
	return len(a.key) == 32 && (!a.trustedSession || a.record != nil && a.record.TrustedUnlock != nil)
}

func (s *Server) mobilePushRegistration(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodGet && r.Method != http.MethodPost {
		w.Header().Set("Allow", "GET, POST")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
		return
	}
	slot, unlock := s.mobilePushPhone(w, r, r.Method == http.MethodPost)
	if slot == nil {
		return
	}
	configured := s.push.sender != nil
	if r.Method == http.MethodGet {
		unlock()
		jsonReply(w, map[string]bool{"configured": configured})
		return
	}
	unlock()
	// Parse outside the account and pairing mutexes; a phone may disconnect,
	// be revoked, or lose its account epoch while streaming the request.
	var input struct {
		Enabled *bool `json:"enabled"`
		mobilePushOptions
	}
	if !readMobilePushJSON(w, r, &input) {
		return
	}
	o := input.mobilePushOptions
	_, quietValid := o.quietLocation()
	if input.Enabled == nil || !quietValid || o.Route != "" && !mobileID(o.Route) || o.Token != "" && !validPushToken(o.Token) || *input.Enabled && (o.Route == "" || o.Token == "") {
		http.Error(w, "invalid push registration", http.StatusBadRequest)
		return
	}
	o.Enabled, o.Token = *input.Enabled, strings.ToLower(o.Token)
	slot, unlock = s.mobilePushPhone(w, r, false)
	if slot == nil {
		return
	}
	defer unlock()
	var next *phonePushRegistration
	if configured && o.Enabled {
		for _, other := range s.phones.slots {
			if other != slot && s.activePushRegistration(other) && (other.record.Push.Token == o.Token || other.record.Push.Route == o.Route) {
				http.Error(w, "push registration conflicts with an existing pairing", http.StatusConflict)
				return
			}
		}
		next = &phonePushRegistration{mobilePushOptions: o, Scope: s.push.scope}
	}
	old := slot.record.Push
	if !sameMobilePushRegistration(old, next) {
		if err := s.savePushRegistrationLocked(slot, next); err != nil {
			http.Error(w, "could not save push registration", http.StatusInternalServerError)
			return
		}
		slot.push.invalidate()
		slot.push.changed = time.Now()
		if old == nil || next == nil || !next.Activities || old.Route != next.Route || old.Token != next.Token || old.Scope != next.Scope {
			slot.push.activities = nil
		}
	}
	jsonReply(w, map[string]bool{"configured": configured, "registered": next != nil})
}

func sameMobilePushRegistration(a, b *phonePushRegistration) bool {
	if a == nil || b == nil {
		return a == b
	}
	left, right := a.mobilePushOptions, b.mobilePushOptions
	if !samePushMinute(left.QuietStart, right.QuietStart) || !samePushMinute(left.QuietEnd, right.QuietEnd) {
		return false
	}
	left.QuietStart, left.QuietEnd, right.QuietStart, right.QuietEnd = nil, nil, nil, nil
	return a.Scope == b.Scope && left == right
}

func samePushMinute(a, b *int) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

func (s *Server) savePushRegistrationLocked(slot *phoneSlot, next *phonePushRegistration) error {
	records := s.phones.recordsLocked()
	for i, current := range s.phones.slots {
		if current == slot {
			records[i].Push = next
			break
		}
	}
	if err := s.savePhones(records); err != nil {
		return err
	}
	slot.record.Push = next
	return nil
}

func (s *Server) activePushRegistration(slot *phoneSlot) bool {
	r := slot.record.Push
	if r == nil || !r.Enabled || r.Scope != s.push.scope || !mobileID(r.Route) || !validPushToken(r.Token) {
		return false
	}
	_, valid := r.quietLocation()
	return valid
}

func (s *Server) mobilePushActivity(w http.ResponseWriter, r *http.Request) {
	slot, unlock := s.mobilePushPhone(w, r, true)
	if slot == nil {
		return
	}
	unlock()
	var input struct {
		Session string `json:"session_id"`
		Token   string `json:"token"`
		Enabled *bool  `json:"enabled"`
	}
	if !readMobilePushJSON(w, r, &input) {
		return
	}
	if !mobileID(input.Session) || input.Enabled == nil || input.Token != "" && !validPushToken(input.Token) || *input.Enabled && input.Token == "" {
		http.Error(w, "invalid activity registration", http.StatusBadRequest)
		return
	}
	if !*input.Enabled {
		slot, unlock = s.mobilePushPhone(w, r, false)
		if slot == nil {
			return
		}
		if _, ok := slot.push.activities[input.Session]; ok {
			delete(slot.push.activities, input.Session)
			slot.push.invalidate()
		}
		unlock()
		jsonReply(w, map[string]bool{"configured": s.push.sender != nil, "registered": false})
		return
	}
	slot, unlock = s.mobilePushPhone(w, r, false)
	if slot == nil {
		return
	}
	configured := s.push.sender != nil
	consented := s.activePushRegistration(slot) && slot.record.Push.Activities
	unlock()
	if !configured || !consented {
		jsonReply(w, map[string]bool{"configured": configured, "registered": false})
		return
	}
	target, ok := s.pushAuthorizedTarget(input.Session)
	if !ok {
		http.Error(w, "session unavailable or not shared", http.StatusForbidden)
		return
	}
	var item pushObservation
	if target.terminal {
		ctx, cancel := context.WithTimeout(r.Context(), 4*time.Second)
		item = s.sampleTerminalPush(ctx, []pushTarget{target})[target.id]
		cancel()
	}
	if !s.op.TryLock() {
		http.Error(w, "Cage is busy", http.StatusConflict)
		return
	}
	defer s.op.Unlock()
	slot, unlock = s.mobilePushPhone(w, r, false)
	if slot == nil {
		return
	}
	defer unlock()
	if !s.activePushRegistration(slot) || !slot.record.Push.Activities {
		jsonReply(w, map[string]bool{"configured": true, "registered": false})
		return
	}
	if latest, allowed := s.pushAuthorizedTarget(input.Session); !allowed || latest != target {
		http.Error(w, "session unavailable or not shared", http.StatusForbidden)
		return
	}
	now := time.Now()
	if !target.terminal {
		item = s.sampleLegacyPush(target, now)
	}
	if !item.current(now) || item.state != "running" && item.state != "waiting" && !item.recent(now) {
		http.Error(w, "session not active", http.StatusConflict)
		return
	}
	for _, phone := range s.phones.slots {
		for id, item := range phone.push.activities {
			if !now.Before(item.Expires) {
				delete(phone.push.activities, id)
				continue
			}
			if item.Token == strings.ToLower(input.Token) && (phone != slot || id != input.Session) {
				http.Error(w, "activity token already registered", http.StatusConflict)
				return
			}
		}
	}
	previous, exists := slot.push.activities[input.Session]
	if !exists && len(slot.push.activities) >= pushActivityLimit {
		http.Error(w, "activity registration limit reached", http.StatusTooManyRequests)
		return
	}
	if slot.push.activities == nil {
		slot.push.activities = make(map[string]phonePushActivity)
	}
	token := strings.ToLower(input.Token)
	if !exists || previous.Token != token || previous.Target != target {
		slot.push.invalidate()
		slot.push.activities[input.Session] = phonePushActivity{Token: token, Target: target, Expires: now.Add(pushActivityTTL)}
	}
	s.push.track(target, now)
	jsonReply(w, map[string]bool{"configured": true, "registered": true})
}

func (s *Server) pushAuthorizedTarget(id string) (pushTarget, bool) {
	s.mobileCLI.mu.Lock()
	r, err := s.pushRecordLocked(id)
	var target pushTarget
	if err == nil && !r.Deleted && !r.Archived && !r.Deleting && !r.Purged {
		target = makePushTarget(r)
	}
	s.mobileCLI.mu.Unlock()
	return target, target.workspace != "" && s.pushWorkspaceGranted(target.workspace)
}

// Caller holds mobileCLI.mu. Observing push must not trigger CLI recovery.
func (s *Server) pushRecordLocked(id string) (*mobileRecord, error) {
	if run := s.mobileCLI.active[id]; run != nil {
		return run.record, nil
	}
	return readMobileRecord(s.profile, id)
}

func (s *Server) pushWorkspaceGranted(workspace string) bool {
	// projectWorkspace otherwise treats an empty path as the selected project.
	if workspace == "" {
		return false
	}
	resolved, err := s.projectWorkspace(workspace)
	return err == nil && resolved == workspace
}

func (s *Server) startMobilePush() func() {
	client, err := apns.NewFromEnv()
	if err != nil {
		diagnostics.Log("warn", "mobile-push", "APNs configuration unavailable")
		return func() {}
	}
	if client == nil {
		return func() {}
	}
	s.push.sender = client
	s.push.scope = mobilePushTopicScope()
	ctx, cancel := context.WithCancel(s.lifetimeContext())
	s.push.queue = make(chan pushDelivery, pushQueueLimit)
	var workers sync.WaitGroup
	workers.Add(2)
	go func() {
		defer workers.Done()
		ticker := time.NewTicker(pushInterval)
		defer ticker.Stop()
		for {
			select {
			case <-ctx.Done():
				return
			case now := <-ticker.C:
				s.pollMobilePush(ctx, now)
			}
		}
	}()
	go func() {
		defer workers.Done()
		for {
			select {
			case <-ctx.Done():
				return
			case item := <-s.push.queue:
				s.deliverMobilePush(ctx, item, time.Now())
			}
		}
	}()
	return func() { cancel(); workers.Wait() }
}

func (s *Server) pushTrackTerminal(record *mobileRecord) {
	if s.push.sender == nil || record.Connection == "" {
		return
	}
	s.push.track(makePushTarget(record), time.Now())
}

func (s *Server) pushTrackLegacy(record *mobileRecord) {
	if s.push.sender == nil {
		return
	}
	s.push.track(makePushTarget(record), time.Now())
}

func (s *Server) hasPushPhones(now time.Time) bool {
	s.phones.mu.Lock()
	defer s.phones.mu.Unlock()
	if s.phones.closed {
		return false
	}
	found := false
	for _, slot := range s.phones.slots {
		if !s.activePushRegistration(slot) {
			continue
		}
		for id, activity := range slot.push.activities {
			if !now.Before(activity.Expires) {
				delete(slot.push.activities, id)
			}
		}
		found = true
	}
	return found
}

// Clear activity credentials when a session is archived or a project is no
// longer shared. Restoration/re-sharing requires foreground re-enrollment.
func (s *Server) revokePushActivities(match func(pushTarget) bool) {
	if s.push.sender == nil {
		return
	}
	s.phones.mu.Lock()
	defer s.phones.mu.Unlock()
	for _, slot := range s.phones.slots {
		changed := false
		for id, activity := range slot.push.activities {
			if match(activity.Target) {
				delete(slot.push.activities, id)
				changed = true
			}
		}
		if changed {
			slot.push.invalidate()
		}
	}
}

func (s *Server) pollMobilePush(ctx context.Context, now time.Time) {
	epoch, access := s.account.accessStateFor(false, true)
	if access != accountAccessGranted || epoch == nil || epoch.Err() != nil || !s.hasPushPhones(now) || s.requireStorageReady() != nil {
		return
	}
	poll, cancel := context.WithTimeout(ctx, 4*time.Second)
	stop := context.AfterFunc(epoch, cancel)
	defer func() { stop(); cancel() }()
	var terminal []pushTarget
	for _, target := range s.push.targets(now) {
		if poll.Err() != nil {
			return
		}
		if latest, allowed := s.pushAuthorizedTarget(target.id); !allowed || latest != target {
			s.revokePushActivities(func(registered pushTarget) bool { return registered == target })
			continue
		}
		if target.terminal {
			terminal = append(terminal, target)
			continue
		}
		item := s.sampleLegacyPush(target, now)
		s.observeMobilePush(epoch, target, item, now)
	}
	if len(terminal) == 0 || poll.Err() != nil {
		return
	}
	s.mu.Lock()
	ready := s.ready && !s.closing
	s.mu.Unlock()
	if !ready {
		return
	}
	for id, item := range s.sampleTerminalPush(poll, terminal) {
		for _, target := range terminal {
			if target.id == id {
				s.observeMobilePush(epoch, target, item, time.Now())
				break
			}
		}
	}
}
