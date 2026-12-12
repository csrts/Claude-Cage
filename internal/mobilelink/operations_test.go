package mobilelink

import (
	"net/url"
	"strings"
	"testing"
)

func TestSnapshotPollingQuery(t *testing.T) {
	const id = "12345678-1234-4321-aaaa-123456789abc"
	for _, tc := range []struct {
		query string
		want  bool
	}{
		{"", true}, {"after=0", true}, {"after=18446744073709551615", true},
		{"after=2&epoch=" + id, true}, {"epoch=" + id + "&after=2", true},
		{"epoch=" + id, false}, {"after=2&epoch=", false}, {"after=2&epoch=" + strings.ToUpper(id), false},
		{"after=2&epoch=12345678-1234-5321-aaaa-123456789abc", false},
		{"after=2&epoch=12345678-1234-4321-0aaa-123456789abc", false},
		{"after=-1&epoch=" + id, false}, {"after=0&after=1", false}, {"after=1&other=x", false},
		{"after=1&epoch=" + id + "&epoch=" + id, false}, {"after=%31&epoch=" + id, false},
		{"after=18446744073709551616", false},
	} {
		u := &url.URL{Path: "/api/mobile/cli/sessions/" + id, RawQuery: tc.query}
		if got := allowed("GET", u); got != tc.want {
			t.Errorf("poll query %q allowed=%v, want %v", tc.query, got, tc.want)
		}
	}
}

func TestBrowserFrameQuery(t *testing.T) {
	const tag = "b542cd94286a2489bc2df1241b043c76"
	const id = "12345678-1234-4321-aaaa-123456789abc"
	for _, tc := range []struct {
		method, surface, operation, query string
		want                              bool
	}{
		{"GET", "browser", "frame", "after=" + tag, true},
		{"GET", "browser", "frame", "after=" + tag + "&after=" + tag, false},
		{"GET", "browser", "frame", "after=" + strings.ToUpper(tag), false},
		{"POST", "browser", "action", "after=" + tag, false},
		{"GET", "desktop", "frame", "after=" + tag, true},
		{"POST", "desktop", "action", "after=" + tag, false},
		{"POST", "desktop", "upload", "", true},
		{"GET", "desktop", "upload", "", false},
		{"POST", "desktop", "upload", "after=" + tag, false},
		{"POST", "browser", "upload", "", false},
	} {
		u := &url.URL{Path: "/api/mobile/" + tc.surface + "/" + id + "/" + tc.operation, RawQuery: tc.query}
		if allowed(tc.method, u) != tc.want {
			t.Errorf("unexpected result for %s %s", tc.method, u.RequestURI())
		}
	}
}

func TestSessionListMutations(t *testing.T) {
	for _, operation := range []string{"metadata", "delete", "archive", "restore", "purge"} {
		u := &url.URL{Path: "/api/mobile/cli/sessions/12345678-1234-4321-aaaa-123456789abc/" + operation}
		if !allowed("POST", u) || allowed("GET", u) || allowed("DELETE", u) {
			t.Fatal("mutation method boundary", operation)
		}
		u.RawQuery = "after=1"
		if allowed("POST", u) {
			t.Fatal("mutation query accepted", operation)
		}
	}
}

func TestArchivedSessionQuery(t *testing.T) {
	u := &url.URL{Path: "/api/mobile/cli/sessions", RawQuery: "archived=true"}
	if !allowed("GET", u) || allowed("POST", u) {
		t.Fatal("archive query method")
	}
	for _, query := range []string{"archived=false", "archived=true&other=1", "archived=true&archived=true"} {
		u.RawQuery = query
		if allowed("GET", u) {
			t.Fatal("unexpected archive query", query)
		}
	}
}

func TestSessionUploadRoute(t *testing.T) {
	u := &url.URL{Path: "/api/mobile/cli/sessions/12345678-1234-4321-aaaa-123456789abc/upload"}
	if !allowed("POST", u) || allowed("GET", u) || allowed("PUT", u) {
		t.Fatal("upload method boundary")
	}
	u.RawQuery = "after=1"
	if allowed("POST", u) {
		t.Fatal("upload query accepted")
	}
	for _, p := range []string{
		"/api/mobile/cli/sessions/not-a-session/upload",
		"/api/mobile/cli/sessions/12345678-1234-4321-aaaa-123456789abc/upload/x",
		"/api/mobile/cli/sessions/12345678-1234-4321-aaaa-123456789abc/uploads",
	} {
		if allowed("POST", &url.URL{Path: p}) {
			t.Fatal("unexpected upload path", p)
		}
	}
	// A full upload chunk (48 KiB raw, base64 encoded) must fit the link's body limit.
	envelope := `{"op":"chunk","upload_id":"12345678-1234-4321-aaaa-123456789abc","offset":50331648,"data":""}`
	if len(envelope)+(48<<10)*4/3 > maxRequest {
		t.Fatal("upload chunk exceeds the request limit")
	}
}

func TestSessionChangesAndUsageRoutes(t *testing.T) {
	const id = "12345678-1234-4321-aaaa-123456789abc"
	for _, tc := range []struct {
		method, path, query string
		want                bool
	}{
		{"GET", "/api/mobile/cli/sessions/" + id + "/changes", "", true},
		{"POST", "/api/mobile/cli/sessions/" + id + "/changes", "", false},
		{"GET", "/api/mobile/cli/sessions/" + id + "/changes", "after=1", false},
		{"GET", "/api/mobile/cli/sessions/" + id + "/changes/x", "", false},
		{"GET", "/api/mobile/cli/sessions/not-a-session/changes", "", false},
		{"GET", "/api/mobile/cli/usage", "", true},
		{"GET", "/api/mobile/cli/usage", "session=" + id, true},
		{"POST", "/api/mobile/cli/usage", "", false},
		{"GET", "/api/mobile/cli/usage", "session=" + strings.ToUpper(id), false},
		{"GET", "/api/mobile/cli/usage", "session=12345678-1234-5321-aaaa-123456789abc", false},
		{"GET", "/api/mobile/cli/usage", "session=" + id + "&session=" + id, false},
		{"GET", "/api/mobile/cli/usage", "session=", false},
		{"GET", "/api/mobile/cli/usage", "account=x", false},
		{"GET", "/api/mobile/cli/usage/x", "", false},
	} {
		u := &url.URL{Path: tc.path, RawQuery: tc.query}
		if got := allowed(tc.method, u); got != tc.want {
			t.Errorf("%s %s allowed=%v, want %v", tc.method, u.RequestURI(), got, tc.want)
		}
	}
}

func TestPairedPushOperationScope(t *testing.T) {
	const push = "/api/mobile/cli/push"
	for _, tc := range []struct {
		method, path string
		allowed      bool
	}{
		{"GET", push, true}, {"POST", push, true}, {"POST", push + "/activity", true},
		{"GET", push + "/activity", false}, {"HEAD", push, false}, {"DELETE", push, false},
		{"POST", push + "/send", false}, {"POST", push + "/approval", false},
		{"POST", push + "?phone_id=other", false}, {"GET", push + "?", false},
		{"POST", push + "/activity?workspace=other", false}, {"POST", push + "/%61ctivity", false},
	} {
		u, err := url.Parse(tc.path)
		if err != nil {
			t.Fatal(err)
		}
		if got := allowed(tc.method, u); got != tc.allowed {
			t.Errorf("allowed(%s, %s) = %v, want %v", tc.method, tc.path, got, tc.allowed)
		}
	}
}
