package workbench

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"math"
	"os"
	"sync"
	"time"

	"github.com/Lee-xeo/Claude-Cage/internal/apns"
)

// The sender takes its topic and environment from host configuration, never
// a device. An alert token registered for a prior target must be re-enrolled.
func mobilePushTopicScope() string {
	sum := sha256.Sum256([]byte(os.Getenv("CAGE_APNS_TEAM_ID") + "\x00" + os.Getenv("CAGE_APNS_BUNDLE_ID") + "\x00" + os.Getenv("CAGE_APNS_ENVIRONMENT")))
	return hex.EncodeToString(sum[:])
}

type pushTarget struct {
	id, workspace, cli, connection string
	terminal                       bool
}

func makePushTarget(r *mobileRecord) pushTarget {
	return pushTarget{r.ID, r.Workspace, r.CLIID, r.Connection, r.Terminal}
}

type pushObservation struct {
	state       string
	since       time.Time
	event, turn string // local dedupe and state revalidation; never sent to APNs
}

func (p pushObservation) current(now time.Time) bool {
	return !p.since.IsZero() && !p.since.After(now.Add(time.Second)) && (p.state == "running" || p.state == "waiting" || p.state == "done" || p.state == "error")
}

// A legacy state timestamp has second precision. If it falls in the same
// second as a new unlock/consent, it may predate it; suppress it conservatively.
func (p pushObservation) pushAfter(cutoff time.Time, terminal bool) bool {
	if !terminal && !cutoff.IsZero() {
		return p.since.After(cutoff.Truncate(time.Second))
	}
	return p.since.After(cutoff)
}

func (p pushObservation) recent(now time.Time) bool {
	return p.current(now) && now.Before(p.since.Add(pushAlertTTL))
}

type pushTracked struct {
	target   pushTarget
	touched  time.Time
	last     pushObservation
	observed time.Time
	epoch    context.Context
}

type pushAlertKey struct {
	id, state, event string
	since            time.Time
}

type pushDelivery struct {
	phone             *phoneSlot
	generation, epoch context.Context
	target            pushTarget
	item              pushObservation
	kind              string
	expires           time.Time
}

type mobilePushService struct {
	sender  mobilePushSender
	scope   string
	queue   chan pushDelivery
	mu      sync.Mutex
	tracked map[string]pushTracked
	alerted map[pushAlertKey]time.Time
}

// Known sources are enrolled by existing CLI launch/discovery or by an activity
// registration. Background push does not enumerate projects' transcript history.
func (p *mobilePushService) track(target pushTarget, now time.Time) {
	if !mobileID(target.id) || target.workspace == "" {
		return
	}
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.tracked == nil {
		p.tracked = make(map[string]pushTracked)
	}
	previous, exists := p.tracked[target.id]
	if !exists && len(p.tracked) >= pushTrackLimit {
		var oldest string
		for id, entry := range p.tracked {
			if oldest == "" || entry.touched.Before(p.tracked[oldest].touched) {
				oldest = id
			}
		}
		delete(p.tracked, oldest)
	}
	if previous.target != target {
		previous = pushTracked{target: target}
	}
	previous.touched = now
	p.tracked[target.id] = previous
}

func (p *mobilePushService) targets(now time.Time) []pushTarget {
	p.mu.Lock()
	defer p.mu.Unlock()
	result := make([]pushTarget, 0, len(p.tracked))
	for id, item := range p.tracked {
		if now.Sub(item.touched) >= pushTrackTTL {
			delete(p.tracked, id)
			continue
		}
		result = append(result, item.target)
	}
	return result
}

func (s *Server) sampleLegacyPush(target pushTarget, now time.Time) pushObservation {
	m := &s.mobileCLI
	m.mu.Lock()
	defer m.mu.Unlock()
	r, err := s.pushRecordLocked(target.id)
	if err != nil || r.Archived || r.Deleted || r.Purged || r.Deleting || makePushTarget(r) != target || len(r.Turns) == 0 {
		return pushObservation{}
	}
	if r.State != "running" && r.State != "waiting" && !now.Before(r.StateSince.Add(pushAlertTTL)) {
		return pushObservation{}
	}
	turn := r.Turns[len(r.Turns)-1]
	if turn.Status == "interrupted" || m.active[target.id] == nil && r.turnActive() {
		return pushObservation{} // a restart is not a new event
	}
	item := pushObservation{state: r.State, since: r.StateSince, event: turn.ID}
	if item.state == "waiting" {
		run := m.active[target.id]
		if run == nil || run.pending == nil || run.pending.ctx.Err() != nil || turn.Status != "running" || turn.Approval == nil {
			return pushObservation{}
		}
		item.event = turn.Approval.ID
		if mobileID(turn.ID) && mobileID(turn.Approval.ID) {
			item.turn = turn.ID
		}
	}
	return item
}

func (s *Server) sampleTerminalPush(ctx context.Context, targets []pushTarget) map[string]pushObservation {
	type request struct {
		ID         string `json:"id"`
		CLI        string `json:"cli_id"`
		Connection string `json:"connection"`
		Root       string `json:"root"`
	}
	input := make([]request, 0, len(targets))
	for _, target := range targets {
		if mobileID(target.connection) && validCLIUUID(target.cli) {
			input = append(input, request{target.id, target.cli, target.connection, guestPath(target.workspace)})
		}
	}
	if len(input) == 0 {
		return nil
	}
	var result map[string]struct {
		State string  `json:"state"`
		Since float64 `json:"since"`
		Event string  `json:"event"`
	}
	if s.runCLIChannel(ctx, "push-state", input, &result) != nil || len(result) > len(input) {
		return nil
	}
	items := make(map[string]pushObservation, len(input))
	for _, target := range input {
		r := result[target.ID]
		item := pushObservation{}
		if r.Since > 0 && r.Since < 1e10 {
			whole, fraction := math.Modf(r.Since)
			item = pushObservation{state: r.State, since: time.Unix(int64(whole), int64(fraction*1e9)), event: r.Event}
			if len(item.event) > 36 {
				item = pushObservation{}
			}
		}
		// The terminal event ID is for local deduplication only. Review opens
		// an authorized view; the observer never reads the current transcript.
		items[target.ID] = item
	}
	return items
}

func (s *Server) observeMobilePush(epoch context.Context, target pushTarget, item pushObservation, now time.Time) {
	if epoch.Err() != nil {
		return
	}
	p := &s.push
	p.mu.Lock()
	tracked, exists := p.tracked[target.id]
	if !exists || tracked.target != target {
		p.mu.Unlock()
		return
	}
	tracked.last, tracked.observed, tracked.epoch = item, now, epoch
	if item.state == "running" || item.state == "waiting" {
		tracked.touched = now
	}
	p.tracked[target.id] = tracked
	started, _ := epoch.Value(accountEpochStartedKey{}).(time.Time)
	newAlert := item.state != "running" && item.recent(now) && item.pushAfter(started, target.terminal) && p.markAlert(target, item, now)
	p.mu.Unlock()
	if !item.current(now) {
		return
	}
	s.phones.mu.Lock()
	defer s.phones.mu.Unlock()
	if s.phones.closed {
		return
	}
	for _, slot := range s.phones.slots {
		if !s.activePushRegistration(slot) {
			continue
		}
		o := slot.record.Push.mobilePushOptions
		enqueue := func(kind string, until time.Time) bool {
			delivery := pushDelivery{slot, slot.push.generation(), epoch, target, item, kind, until}
			select {
			case p.queue <- delivery:
				return true
			default:
				return false // stale alerts are less useful than bounded load
			}
		}
		if newAlert && item.pushAfter(slot.push.changed, target.terminal) && pushAlertAllowed(o, item.state, now) {
			enqueue("alert", item.since.Add(pushAlertTTL))
		}
		if activity, ok := slot.push.activities[target.id]; o.Activities && ok && activity.Target == target && now.Before(activity.Expires) && activity.Last != item && (item.state == "running" || item.state == "waiting" || item.recent(now)) {
			if enqueue("liveactivity", minTime(activity.Expires, now.Add(pushActivityUpdateTTL))) {
				activity.Last = item
				slot.push.activities[target.id] = activity
			}
		}
	}
}

// Caller holds p.mu. Retain seen events for their entire TTL, including
// suppressed ones. Drop new events rather than evict a live dedupe key.
func (p *mobilePushService) markAlert(target pushTarget, item pushObservation, now time.Time) bool {
	key := pushAlertKey{target.id, item.state, item.event, item.since}
	for old, expires := range p.alerted {
		if !now.Before(expires) {
			delete(p.alerted, old)
		}
	}
	if _, seen := p.alerted[key]; seen || len(p.alerted) >= 128 {
		return false
	}
	if p.alerted == nil {
		p.alerted = make(map[pushAlertKey]time.Time)
	}
	p.alerted[key] = item.since.Add(pushAlertTTL)
	return true
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

func pushAlertAllowed(o mobilePushOptions, state string, now time.Time) bool {
	quiet, valid := o.quiet(now)
	return valid && (o.Waiting && state == "waiting" || !quiet && (o.Done && state == "done" || o.Error && state == "error"))
}

func (s *Server) deliverMobilePush(ctx context.Context, d pushDelivery, now time.Time) {
	if s.push.sender == nil || ctx.Err() != nil || !now.Before(d.expires) || d.epoch.Err() != nil || d.generation.Err() != nil || !s.op.TryLock() {
		return
	}
	req, ok := s.admitMobilePush(d, now)
	s.op.Unlock()
	if !ok {
		return
	}
	// Cancellation follows service shutdown, account lock, pairing revocation,
	// and consent/token changes. No service mutex is held across Apple I/O.
	ctx, cancel := context.WithDeadline(ctx, minTime(d.expires, now.Add(5*time.Second)))
	stopAccount := context.AfterFunc(d.epoch, cancel)
	stopPhone := context.AfterFunc(d.generation, cancel)
	defer func() { stopAccount(); stopPhone(); cancel() }()
	if ctx.Err() != nil || d.epoch.Err() != nil || d.generation.Err() != nil {
		return
	}
	// Do not retry lost or rejected requests. Permanently rejected tokens must
	// be enrolled again, without resetting an unrelated/newer registration.
	err := s.push.sender.Send(ctx, req)
	invalid := errors.Is(err, apns.ErrInvalidDeviceToken)
	if ctx.Err() == nil && (invalid || d.kind == "liveactivity" && (d.item.state == "done" || d.item.state == "error")) {
		s.phones.mu.Lock()
		defer s.phones.mu.Unlock()
		if !s.phones.hasSlotLocked(d.phone) || d.phone.push.ctx != d.generation {
			return
		}
		if d.kind == "liveactivity" {
			if d.phone.push.activities[d.target.id].Token == req.DeviceToken {
				delete(d.phone.push.activities, d.target.id)
			}
		} else if d.phone.record.Push != nil && d.phone.record.Push.Token == req.DeviceToken {
			if s.savePushRegistrationLocked(d.phone, nil) != nil {
				d.phone.record.Push = nil
			}
			d.phone.push.activities = nil
			d.phone.push.invalidate()
		}
	}
}

func (s *Server) admitMobilePush(d pushDelivery, now time.Time) (apns.Notification, bool) {
	var empty apns.Notification
	if s.requireStorageReady() != nil {
		return empty, false
	}
	s.account.mu.Lock()
	defer s.account.mu.Unlock()
	if !s.account.pairedAccessLocked() || d.epoch != s.account.epoch || d.epoch.Err() != nil {
		return empty, false
	}
	s.phones.mu.Lock()
	defer s.phones.mu.Unlock()
	if s.phones.closed || !s.phones.hasSlotLocked(d.phone) || d.phone.push.ctx != d.generation || d.generation.Err() != nil || !s.activePushRegistration(d.phone) {
		return empty, false
	}
	target, ok := s.pushAuthorizedTarget(d.target.id)
	if !ok || target != d.target {
		return empty, false
	}
	if !target.terminal {
		if latest := s.sampleLegacyPush(target, now); latest != d.item {
			return empty, false
		}
	} else {
		s.push.mu.Lock()
		tracked := s.push.tracked[target.id]
		s.push.mu.Unlock()
		if tracked.target != target || tracked.last != d.item || tracked.epoch != d.epoch || now.Sub(tracked.observed) >= 2*pushInterval {
			return empty, false
		}
	}
	o := d.phone.record.Push.mobilePushOptions
	token := o.Token
	if d.kind == "alert" {
		if !d.item.recent(now) || !pushAlertAllowed(o, d.item.state, now) {
			return empty, false
		}
	} else {
		activity, ok := d.phone.push.activities[target.id]
		if !ok || !o.Activities || activity.Target != target || !now.Before(activity.Expires) || activity.Last != d.item {
			return empty, false
		}
		token = activity.Token
	}
	return makeMobilePushNotification(d, o, token, now), true
}

func makeMobilePushNotification(d pushDelivery, o mobilePushOptions, token string, now time.Time) apns.Notification {
	// ExpiresAt is deliberately zero: ask APNs not to store pushes for an
	// offline phone. Revocation cannot recall a push APNs already accepted.
	// d.expires still bounds the host queue and the send request context.
	out := apns.Notification{Kind: d.kind, DeviceToken: token, CollapseID: d.target.id, Priority: 10}
	if d.kind == "liveactivity" {
		aps := map[string]any{
			"timestamp": now.Unix(), "event": "update",
			"content-state": map[string]any{"state": d.item.state, "since": float64(d.item.since.UnixNano()) / 1e9},
		}
		if d.item.state == "done" || d.item.state == "error" {
			aps["event"], aps["dismissal-date"] = "end", now.Add(15*time.Minute).Unix()
		} else {
			staleAfter := 2 * time.Minute
			if d.item.state == "waiting" {
				staleAfter = 45 * time.Second
			}
			aps["stale-date"] = now.Add(staleAfter).Unix()
			out.Priority = 5
		}
		out.Payload, _ = json.Marshal(map[string]any{"aps": aps})
		return out
	}
	aps := map[string]any{"thread-id": d.target.id, "interruption-level": "active"}
	payload := map[string]any{"aps": aps, "route": o.Route, "session_id": d.target.id}
	var suffix string
	switch d.item.state {
	case "waiting":
		suffix = "WAITING"
		aps["category"], aps["relevance-score"] = "CAGE_WAITING_REVIEW", 1.0
		// Waiting notifications open foreground review only. The app obtains
		// current approval details from its existing authorized session view.
		if quiet, _ := o.quiet(now); quiet {
			suffix = "WAITING_QUIET"
			aps["interruption-level"] = "passive"
			out.Priority = 5
		} else {
			// Use ordinary delivery so iOS Focus and Notification Summary still apply.
			aps["sound"] = "default"
		}
	case "done":
		suffix = "DONE"
		aps["category"], aps["relevance-score"] = "CAGE_DONE", 0.3
	case "error":
		suffix = "ERROR"
		aps["category"], aps["relevance-score"] = "CAGE_ERROR", 0.6
	}
	aps["alert"] = map[string]string{"title-loc-key": "CAGE_PUSH_" + suffix + "_TITLE", "loc-key": "CAGE_PUSH_" + suffix + "_BODY"}
	out.Payload, _ = json.Marshal(payload)
	return out
}
