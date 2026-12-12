package workbench

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/Lee-xeo/Claude-Cage/internal/apns"
	"github.com/Lee-xeo/Claude-Cage/internal/mobilelink"
	"github.com/google/uuid"
)

const testPushRoute = "12345678-1234-4321-aaaa-123456789abc"
const testPushToken = "0123456789abcdef"

type fakePushSender func(context.Context, apns.Notification) error

func (send fakePushSender) Send(ctx context.Context, req apns.Notification) error {
	return send(ctx, req)
}

func testPushPhone(s *Server) *phoneSlot {
	phone := &phoneSlot{record: phoneRecord{ID: uuid.NewString()}, roomCtx: context.Background(), roomProof: uuid.NewString()}
	s.phones.slots = append(s.phones.slots, phone)
	return phone
}

func testPushRequest(s *Server, proof, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, s.origin+path, strings.NewReader(body))
	r.Header.Set("Origin", s.origin)
	r.Header.Set("Content-Type", "application/json")
	r.AddCookie(&http.Cookie{Name: s.cookieName(), Value: s.session})
	if proof != "" {
		r.Header.Set(mobilelink.PhoneRoomHeader, proof)
	}
	w := httptest.NewRecorder()
	s.handler().ServeHTTP(w, r)
	return w
}

func TestMobilePushRegistrationScope(t *testing.T) {
	s := testServer(t)
	one, two := testPushPhone(s), testPushPhone(s)
	call := func(proof, method, path, body string, status int, content string) {
		t.Helper()
		w := testPushRequest(s, proof, method, path, body)
		if w.Code != status || !strings.Contains(w.Body.String(), content) {
			t.Fatalf("%s %s: got %d, want %d and %q", method, path, w.Code, status, content)
		}
		if strings.Contains(w.Body.String(), testPushToken) || strings.Contains(w.Body.String(), testPushRoute) {
			t.Fatal("push registration credentials reflected in response")
		}
	}
	body := `{"enabled":true,"token":"` + testPushToken + `","route":"` + testPushRoute + `","waiting":true,"activities":true}`
	call("", "GET", mobilePushPath, "", 404, "")
	call("wrong proof", "POST", mobilePushPath, body, 404, "")
	call(one.roomProof, "GET", mobilePushPath, "", 200, `"configured":false`)
	call(one.roomProof, "POST", mobilePushPath, body, 200, `"registered":false`)
	s.push.sender, s.push.scope = fakePushSender(func(context.Context, apns.Notification) error { t.Fatal("unexpected send"); return nil }), "test-scope"
	call(one.roomProof, "GET", mobilePushPath, "", 200, `"configured":true`)
	call(one.roomProof, "GET", mobilePushPath+"?phone_id=other", "", 404, "")
	call(one.roomProof, "HEAD", mobilePushPath, "", 405, "")
	s.desktopEntry = true
	call(one.roomProof, "GET", mobilePushPath, "", 404, "")
	s.desktopEntry = false
	for _, invalid := range []string{
		`{"enabled":null}`, `{"enabled":true}`, `{"enabled":false,"phone_id":"other"}`,
		`{"enabled":false,"environment":"production"}`, body + ` {}`, body + strings.Repeat(" ", pushBodyLimit),
		strings.ReplaceAll(body, testPushToken, "invalid"), strings.ReplaceAll(body, testPushRoute, strings.ToUpper(testPushRoute)),
		strings.TrimSuffix(body, "}") + `,"quiet_start":1,"quiet_end":2,"timezone":"Local"}`,
	} {
		call(one.roomProof, "POST", mobilePushPath, invalid, 400, "")
	}
	call(one.roomProof, "POST", mobilePushPath, body, 200, `"registered":true`)
	call(two.roomProof, "POST", mobilePushPath, body, 409, "")
	call(two.roomProof, "POST", mobilePushPath, `{"enabled":false}`, 200, `"registered":false`)
	if one.record.Push == nil || two.record.Push != nil {
		t.Fatal("registration moved across phone scopes")
	}
	call(one.roomProof, "POST", mobilePushPath, `{"enabled":false}`, 200, `"registered":false`)
	if one.record.Push != nil {
		t.Fatal("registration not disabled")
	}
	for one.push.writes < pushWriteLimit {
		call(one.roomProof, "POST", mobilePushPath, `{}`, 400, "")
	}
	call(one.roomProof, "POST", mobilePushPath, body, 429, "")
	s.account.lock()
	call(two.roomProof, "GET", mobilePushPath, "", 423, "")
}

func testPushSession(t *testing.T, s *Server, share bool, now time.Time) (*mobileRecord, pushTarget) {
	t.Helper()
	project, err := filepath.EvalSymlinks(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if share {
		if err = s.rememberSharedProject(project); err != nil {
			t.Fatal(err)
		}
	}
	id := uuid.NewString()
	if _, err = s.mobileCLI.create(s.profile, project, id); err != nil {
		t.Fatal(err)
	}
	r, err := readMobileRecord(s.profile, id)
	if err != nil {
		t.Fatal(err)
	}
	r.Turns = []mobileTurn{{ID: uuid.NewString(), Status: "completed", Prompt: "private prompt", Text: "private answer"}}
	r.Title = "private title"
	r.State, r.StateSince = "done", now.UTC().Truncate(time.Second)
	if err = writePrivate(mobileRecordPath(s.profile, id), r); err != nil {
		t.Fatal(err)
	}
	return r, makePushTarget(r)
}

func testPushConsent(s *Server, phone *phoneSlot) {
	s.push.scope = "test-scope"
	phone.record.Push = &phonePushRegistration{Scope: s.push.scope, mobilePushOptions: mobilePushOptions{
		Enabled: true, Token: testPushToken, Route: testPushRoute, Waiting: true, Done: true, Error: true, Activities: true,
	}}
}

func TestMobilePushActivityScope(t *testing.T) {
	s := testServer(t)
	s.push.sender = fakePushSender(func(context.Context, apns.Notification) error { t.Fatal("unexpected send"); return nil })
	one, two := testPushPhone(s), testPushPhone(s)
	testPushConsent(s, one)
	now := time.Now()
	live, target := testPushSession(t, s, true, now)
	unshared, _ := testPushSession(t, s, false, now)
	old, _ := testPushSession(t, s, true, now.Add(-pushAlertTTL))
	call := func(phone *phoneSlot, session, token string, enabled bool, wantCode int, registered bool) {
		t.Helper()
		body, _ := json.Marshal(map[string]any{"session_id": session, "token": token, "enabled": enabled})
		w := testPushRequest(s, phone.roomProof, "POST", pushActivityPath, string(body))
		if w.Code != wantCode {
			t.Fatalf("activity returned %d, want %d", w.Code, wantCode)
		}
		if wantCode == 200 {
			var reply map[string]bool
			if json.Unmarshal(w.Body.Bytes(), &reply) != nil || len(reply) != 2 || !reply["configured"] || reply["registered"] != registered {
				t.Fatal("unexpected activity response")
			}
		}
	}
	call(one, unshared.ID, "ab01", true, 403, false)
	call(one, old.ID, "ab01", true, 409, false)
	call(two, live.ID, "ab01", true, 200, false)
	call(one, live.ID, "ab01", true, 200, true)
	call(two, live.ID, "", false, 200, false)
	if activity := one.push.activities[live.ID]; activity.Target != target {
		t.Fatal("other phone removed the activity")
	}
	for _, token := range []string{"ab02", "ab03", "ab04"} {
		r, _ := testPushSession(t, s, true, now)
		if token == "ab04" {
			call(one, r.ID, token, true, 429, false)
		} else {
			call(one, r.ID, token, true, 200, true)
		}
	}
	generation := one.push.generation()
	if err := s.setSessionArchived(live.ID, true, nil); err != nil {
		t.Fatal(err)
	}
	if generation.Err() == nil || len(one.push.activities) != 2 {
		t.Fatal("archive did not revoke activity and queued work")
	}
	call(one, live.ID, "ab01", true, 403, false)
}

func TestMobilePushRevalidatesBeforeSend(t *testing.T) {
	for _, condition := range []string{"granted", "locked and unlocked", "unshared", "archived", "removed", "disabled", "expired", "permanently rejected"} {
		t.Run(condition, func(t *testing.T) {
			s := testServer(t)
			phone := testPushPhone(s)
			testPushConsent(s, phone)
			sends := 0
			s.push.sender = fakePushSender(func(ctx context.Context, _ apns.Notification) error {
				if ctx.Err() != nil {
					t.Fatal("send with cancelled context")
				}
				sends++
				if condition == "permanently rejected" {
					return apns.ErrInvalidDeviceToken
				}
				return nil
			})
			now := time.Now()
			r, target := testPushSession(t, s, true, now)
			queued := pushDelivery{phone: phone, epoch: s.account.epoch, generation: phone.push.generation(), target: target,
				item: s.sampleLegacyPush(target, now), kind: "alert", expires: now.Add(pushAlertTTL)}
			switch condition {
			case "locked and unlocked":
				s.account.lock()
				s.account.setKey(make([]byte, 32))
			case "unshared":
				if err := os.Remove(filepath.Join(s.profile, "projects.json")); err != nil {
					t.Fatal(err)
				}
			case "archived":
				if err := s.setSessionArchived(r.ID, true, nil); err != nil {
					t.Fatal(err)
				}
			case "removed":
				w := testPushRequest(s, "", "DELETE", "/api/mobile-pair?id="+phone.record.ID, "")
				if w.Code != 200 || queued.generation.Err() == nil {
					t.Fatal("phone revocation did not cancel admitted generation")
				}
			case "disabled":
				w := testPushRequest(s, phone.roomProof, "POST", mobilePushPath, `{"enabled":false}`)
				if w.Code != 200 || queued.generation.Err() == nil {
					t.Fatal("opt-out did not cancel admitted generation")
				}
			case "expired":
				queued.expires = now
			}
			s.deliverMobilePush(context.Background(), queued, now)
			want := 0
			if condition == "granted" || condition == "permanently rejected" {
				want = 1
			}
			if condition == "permanently rejected" {
				s.deliverMobilePush(context.Background(), queued, now)
				if phone.record.Push != nil {
					t.Fatal("permanent rejection retained token")
				}
			}
			if sends != want {
				t.Fatalf("got %d APNs sends, want %d", sends, want)
			}
		})
	}
}

func TestMobilePushQuietAndPayloadPrivacy(t *testing.T) {
	start, end := 22*60, 7*60
	o := mobilePushOptions{Route: testPushRoute, Waiting: true, Done: true, Error: true, QuietStart: &start, QuietEnd: &end, Timezone: "America/New_York"}
	night := time.Date(2026, time.July, 1, 3, 0, 0, 0, time.UTC) // 23:00 in New York
	day := night.Add(8 * time.Hour)                              // 07:00: end minute is excluded
	for _, state := range []string{"waiting", "done", "error"} {
		if pushAlertAllowed(o, state, night) != (state == "waiting") || !pushAlertAllowed(o, state, day) {
			t.Fatalf("incorrect quiet policy for %s", state)
		}
	}
	item := pushObservation{state: "waiting", since: night, event: uuid.NewString(), turn: uuid.NewString()}
	d := pushDelivery{kind: "alert", target: pushTarget{id: uuid.NewString(), workspace: "/private/project", terminal: true}, item: item, expires: night.Add(pushAlertTTL)}
	assertPayload := func(req apns.Notification, want any) {
		t.Helper()
		expected, err := json.Marshal(want)
		if err != nil {
			t.Fatal(err)
		}
		if string(req.Payload) != string(expected) {
			t.Fatal("unexpected APNs payload fields or values")
		}
		if !req.ExpiresAt.IsZero() {
			t.Fatal("APNs can store notifications for offline devices")
		}
	}
	want := map[string]any{"route": o.Route, "session_id": d.target.id}
	aps := map[string]any{"thread-id": d.target.id, "interruption-level": "passive", "category": "CAGE_WAITING_REVIEW", "relevance-score": 1,
		"alert": map[string]string{"title-loc-key": "CAGE_PUSH_WAITING_QUIET_TITLE", "loc-key": "CAGE_PUSH_WAITING_QUIET_BODY"}}
	want["aps"] = aps
	req := makeMobilePushNotification(d, o, testPushToken, night)
	assertPayload(req, want)
	if req.Priority != 5 {
		t.Fatal("quiet waiting alert was not passive")
	}
	d.target.terminal = false
	assertPayload(makeMobilePushNotification(d, o, testPushToken, night), want)
	aps["interruption-level"], aps["sound"] = "active", "default"
	aps["alert"] = map[string]string{"title-loc-key": "CAGE_PUSH_WAITING_TITLE", "loc-key": "CAGE_PUSH_WAITING_BODY"}
	assertPayload(makeMobilePushNotification(d, o, testPushToken, day), want)
	d.kind = "liveactivity"
	content := map[string]any{"state": "waiting", "since": night.Unix()}
	activity := map[string]any{"event": "update", "timestamp": night.Unix(), "content-state": content, "stale-date": night.Add(45 * time.Second).Unix()}
	wantActivity := map[string]any{"aps": activity}
	assertPayload(makeMobilePushNotification(d, o, testPushToken, night), wantActivity)
	d.item.state, content["state"] = "running", "running"
	activity["stale-date"] = night.Add(2 * time.Minute).Unix()
	assertPayload(makeMobilePushNotification(d, o, testPushToken, night), wantActivity)
	d.item.state, content["state"] = "done", "done"
	activity["event"], activity["dismissal-date"] = "end", night.Add(15*time.Minute).Unix()
	delete(activity, "stale-date")
	assertPayload(makeMobilePushNotification(d, o, testPushToken, night), wantActivity)
}

func TestMobilePushWaitingRechecksExactRequest(t *testing.T) {
	s := testServer(t)
	phone := testPushPhone(s)
	testPushConsent(s, phone)
	sent := 0
	s.push.sender = fakePushSender(func(context.Context, apns.Notification) error { sent++; return nil })
	now := time.Now()
	r, target := testPushSession(t, s, true, now)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	approval := uuid.NewString()
	r.State = "waiting"
	r.Turns[0].Status = "running"
	r.Turns[0].Approval = &mobileApproval{ID: approval, Tool: "private tool", Input: json.RawMessage(`{"arg":"private input"}`)}
	s.mobileCLI.active = map[string]*mobileRun{r.ID: {record: r, cancel: cancel, pending: &mobileDecision{ctx: ctx}}}
	item := s.sampleLegacyPush(target, now)
	if item.turn != r.Turns[0].ID || item.event != approval {
		t.Fatal("exact waiting IDs not observed")
	}
	d := pushDelivery{phone: phone, epoch: s.account.epoch, generation: phone.push.generation(), target: target, item: item, kind: "alert", expires: now.Add(pushAlertTTL)}
	r.Turns[0].Approval.ID = uuid.NewString()
	s.deliverMobilePush(context.Background(), d, now)
	if sent != 0 {
		t.Fatal("stale approval triggered a notification")
	}
	cancel()
	if got := s.sampleLegacyPush(target, now); got != (pushObservation{}) {
		t.Fatal("expired pending request still observed")
	}
}
