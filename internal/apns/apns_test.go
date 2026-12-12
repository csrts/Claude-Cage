package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"os"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/Lee-xeo/Claude-Cage/internal/host"
)

const (
	testKeyID    = "KEY123ABCD"
	testTeamID   = "TEAM123ABC"
	testBundleID = "com.example.cage"
)

var envNames = []string{"CAGE_APNS_KEY_FILE", "CAGE_APNS_KEY_ID", "CAGE_APNS_TEAM_ID", "CAGE_APNS_BUNDLE_ID", "CAGE_APNS_ENVIRONMENT"}

func setEnv(t *testing.T, environment string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "secret-operator-path.p8")
	for i, value := range []string{path, testKeyID, testTeamID, testBundleID, environment} {
		t.Setenv(envNames[i], value)
	}
	return path
}

func syntheticKey(t *testing.T, curve elliptic.Curve) (*ecdsa.PrivateKey, []byte) {
	t.Helper()
	key, err := ecdsa.GenerateKey(curve, rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	der, err := x509.MarshalPKCS8PrivateKey(key)
	if err != nil {
		t.Fatal(err)
	}
	return key, pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: der})
}

func writeKey(t *testing.T, path string, data []byte) {
	t.Helper()
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := host.ProtectFile(path); err != nil {
		t.Fatal(err)
	}
}

func TestNewFromEnv(t *testing.T) {
	for _, name := range envNames {
		t.Setenv(name, "")
	}
	if c, err := NewFromEnv(); err != nil || c != nil {
		t.Fatal("empty settings should disable APNs")
	}
	path := setEnv(t, "sandbox")
	_, data := syntheticKey(t, elliptic.P256())
	writeKey(t, path, data)
	for _, name := range envNames {
		t.Run(name+" missing", func(t *testing.T) {
			t.Setenv(name, "")
			if c, err := NewFromEnv(); c != nil || err == nil || !strings.Contains(err.Error(), name) || strings.Contains(err.Error(), path) {
				t.Fatal("expected sanitized missing setting error")
			}
		})
	}
	for _, name := range envNames[1:] {
		t.Run(name+" invalid", func(t *testing.T) {
			t.Setenv(name, "https://untrusted.example/operator-secret")
			if c, err := NewFromEnv(); c != nil || err == nil || !strings.Contains(err.Error(), name) || strings.Contains(err.Error(), "operator-secret") {
				t.Fatal("expected sanitized invalid setting error")
			}
		})
	}
	for _, tc := range []struct{ environment, origin string }{{"sandbox", sandboxOrigin}, {"production", productionOrigin}} {
		t.Setenv(envNames[4], tc.environment)
		c, err := NewFromEnv()
		if err != nil {
			t.Fatal(err)
		}
		if c.origin != tc.origin {
			t.Fatal("wrong APNs origin")
		}
	}
}

func TestSigningKeyFile(t *testing.T) {
	path := setEnv(t, "production")
	_, data := syntheticKey(t, elliptic.P256())
	_, wrongCurve := syntheticKey(t, elliptic.P384())
	assertInvalid := func(t *testing.T) {
		t.Helper()
		if c, err := NewFromEnv(); c != nil || err == nil || strings.Contains(err.Error(), "secret-") {
			t.Fatal("expected sanitized key file error")
		}
	}
	assertInvalid(t) // Missing file.
	for _, tc := range []struct {
		name string
		data []byte
	}{
		{"not PEM", []byte("secret-bytes")},
		{"invalid DER", pem.EncodeToMemory(&pem.Block{Type: "PRIVATE KEY", Bytes: []byte("secret-DER")})},
		{"wrong curve", wrongCurve},
		{"multiple blocks", bytes.Repeat(data, 2)},
		{"trailing data", bytes.Join([][]byte{data, []byte("secret-trailing")}, nil)},
		{"oversized file", bytes.Repeat([]byte(" "), maxKeyFileSize+1)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			writeKey(t, path, tc.data)
			assertInvalid(t)
		})
	}
	writeKey(t, path, data)
	if runtime.GOOS != "windows" {
		t.Run("group readable", func(t *testing.T) {
			if err := os.Chmod(path, 0o640); err != nil {
				t.Fatal(err)
			}
			assertInvalid(t)
			if err := os.Chmod(path, 0o400); err != nil {
				t.Fatal(err)
			}
			if _, err := NewFromEnv(); err != nil {
				t.Fatal("owner-only read access should be accepted")
			}
		})
	}
	t.Run("directory", func(t *testing.T) {
		t.Setenv(envNames[0], t.TempDir())
		assertInvalid(t)
	})
	t.Run("symlink", func(t *testing.T) {
		link := filepath.Join(t.TempDir(), "secret-symlink.p8")
		if err := os.Symlink(path, link); err != nil {
			t.Skip("symlinks unavailable")
		}
		t.Setenv(envNames[0], link)
		assertInvalid(t)
	})
}

type fakeTransport func(*http.Request) (*http.Response, error)

func (f fakeTransport) RoundTrip(req *http.Request) (*http.Response, error) { return f(req) }

func fakeResponse(status int, body string) *http.Response {
	return &http.Response{StatusCode: status, Body: io.NopCloser(strings.NewReader(body))}
}

func newTestClient(t *testing.T, f fakeTransport) (*Client, *ecdsa.PublicKey) {
	t.Helper()
	path := setEnv(t, "sandbox")
	key, data := syntheticKey(t, elliptic.P256())
	writeKey(t, path, data)
	c, err := NewFromEnv()
	if err != nil {
		t.Fatal(err)
	}
	c.http.Transport = f
	return c, &key.PublicKey
}

func notification() Notification {
	return Notification{DeviceToken: "0123456789abcdef", Kind: "alert", Payload: []byte(`{"aps":{"alert":"test"}}`)}
}

func TestSendHeaders(t *testing.T) {
	now := time.Unix(1_900_000_000, 0)
	for _, tc := range []struct {
		kind, topic, expiry, priority, collapse string
		request                                 Notification
	}{
		{"alert", testBundleID, "0", "", "", notification()},
		{"alert", testBundleID, strconv.FormatInt(now.Add(maxExpiry).Unix(), 10), "1", "", Notification{
			Kind: "alert", DeviceToken: strings.Repeat("a", maxDeviceToken), ExpiresAt: now.Add(maxExpiry), Priority: 1,
			Payload: []byte(`{"a":"` + strings.Repeat("a", maxPayloadSize-8) + `"}`),
		}},
		{"liveactivity", testBundleID + ".push-type.liveactivity", strconv.FormatInt(now.Add(time.Hour).Unix(), 10), "5", strings.Repeat("é", 32), Notification{
			Kind: "liveactivity", DeviceToken: strings.Repeat("aF", 63), CollapseID: strings.Repeat("é", 32), ExpiresAt: now.Add(time.Hour), Priority: 5,
			Payload: []byte(`{"aps":{"event":"update"}}`),
		}},
	} {
		t.Run(tc.kind, func(t *testing.T) {
			var authorization string
			c, publicKey := newTestClient(t, func(req *http.Request) (*http.Response, error) {
				defer req.Body.Close()
				if req.Method != http.MethodPost || req.URL.Scheme != "https" || req.URL.Host != "api.sandbox.push.apple.com" ||
					req.URL.Path != "/3/device/"+tc.request.DeviceToken || req.URL.RawQuery != "" {
					t.Error("wrong HTTP method, origin or path")
				}
				for name, value := range map[string]string{
					"apns-topic": tc.topic, "apns-push-type": tc.kind, "apns-expiration": tc.expiry,
					"apns-priority": tc.priority, "apns-collapse-id": tc.collapse, "content-type": "application/json",
				} {
					if req.Header.Get(name) != value {
						t.Errorf("wrong %s header", name)
					}
				}
				body, err := io.ReadAll(req.Body)
				if err != nil || !bytes.Equal(body, tc.request.Payload) {
					t.Error("payload changed")
				}
				authorization = req.Header.Get("Authorization")
				return fakeResponse(http.StatusOK, ""), nil
			})
			c.now = func() time.Time { return now }
			if err := c.Send(context.Background(), tc.request); err != nil {
				t.Fatal(err)
			}
			verifyJWT(t, publicKey, authorization, now.Unix())
		})
	}
}

func verifyJWT(t *testing.T, key *ecdsa.PublicKey, bearer string, issuedAt int64) {
	t.Helper()
	token, ok := strings.CutPrefix(bearer, "bearer ")
	parts := strings.Split(token, ".")
	if !ok || len(parts) != 3 {
		t.Fatal("expected an authorization bearer JWT")
	}
	decode := func(s string) []byte {
		b, err := base64.RawURLEncoding.DecodeString(s)
		if err != nil {
			t.Fatal("invalid JWT base64url")
		}
		return b
	}
	var header map[string]string
	if err := json.Unmarshal(decode(parts[0]), &header); err != nil || len(header) != 2 || header["alg"] != "ES256" || header["kid"] != testKeyID {
		t.Fatal("wrong JWT header")
	}
	var claims struct {
		Issuer string `json:"iss"`
		Issued int64  `json:"iat"`
	}
	if err := json.Unmarshal(decode(parts[1]), &claims); err != nil || claims.Issuer != testTeamID || claims.Issued != issuedAt {
		t.Fatal("wrong JWT claims")
	}
	sig := decode(parts[2])
	digest := sha256.Sum256([]byte(parts[0] + "." + parts[1]))
	if len(sig) != 64 || !ecdsa.Verify(key, digest[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:])) {
		t.Fatal("invalid ES256 signature")
	}
}

func TestProviderTokenCache(t *testing.T) {
	now := time.Unix(1_900_000_000, 0)
	const sends = 16
	tokens := make(chan string, sends)
	c, key := newTestClient(t, func(req *http.Request) (*http.Response, error) {
		defer req.Body.Close()
		tokens <- req.Header.Get("Authorization")
		return fakeResponse(http.StatusOK, ""), nil
	})
	c.now = func() time.Time { return now }
	send := func() {
		t.Helper()
		if err := c.Send(context.Background(), notification()); err != nil {
			t.Error(err)
		}
	}
	send()
	if t.Failed() {
		return
	}
	initial := <-tokens
	verifyJWT(t, key, initial, now.Unix())
	now = now.Add(refreshInterval - time.Second)
	send()
	if t.Failed() {
		return
	}
	if <-tokens != initial {
		t.Fatal("provider token rotated early")
	}
	now = now.Add(time.Second)
	var group sync.WaitGroup
	for range sends {
		group.Go(send)
	}
	group.Wait()
	if t.Failed() {
		return
	}
	rotated := <-tokens
	if rotated == initial {
		t.Fatal("provider token did not rotate")
	}
	verifyJWT(t, key, rotated, now.Unix())
	for range sends - 1 {
		if <-tokens != rotated {
			t.Fatal("concurrent sends used different provider tokens")
		}
	}
	now = now.Add(-time.Second)
	if err := c.Send(context.Background(), notification()); err == nil || len(tokens) != 0 {
		t.Fatal("send should refuse a future-dated cached token")
	}
}

func TestSendRejectsInvalidRequest(t *testing.T) {
	now := time.Unix(1_900_000_000, 0)
	c, _ := newTestClient(t, func(req *http.Request) (*http.Response, error) {
		defer req.Body.Close()
		t.Error("invalid request reached transport")
		return fakeResponse(http.StatusOK, ""), nil
	})
	c.now = func() time.Time { return now }
	for _, tc := range []struct {
		name   string
		change func(*Notification)
	}{
		{"kind", func(n *Notification) { n.Kind = "background" }},
		{"empty token", func(n *Notification) { n.DeviceToken = "" }},
		{"invalid token", func(n *Notification) { n.DeviceToken = "secret/?query" }},
		{"odd token", func(n *Notification) { n.DeviceToken = "aaa" }},
		{"oversized token", func(n *Notification) { n.DeviceToken = strings.Repeat("a", maxDeviceToken+2) }},
		{"collapse bytes", func(n *Notification) { n.CollapseID = strings.Repeat("é", 33) }},
		{"collapse injection", func(n *Notification) { n.CollapseID = "a\r\nAuthorization: secret" }},
		{"priority", func(n *Notification) { n.Priority = 2 }},
		{"expired", func(n *Notification) { n.ExpiresAt = now.Add(-time.Second) }},
		{"excess expiry", func(n *Notification) { n.ExpiresAt = now.Add(maxExpiry + time.Second) }},
		{"no payload", func(n *Notification) { n.Payload = nil }},
		{"invalid JSON", func(n *Notification) { n.Payload = []byte(`{"secret`) }},
		{"non-object JSON", func(n *Notification) { n.Payload = []byte(`"secret"`) }},
		{"invalid UTF-8", func(n *Notification) { n.Payload = []byte("{\"a\":\"\xff\"}") }},
		{"oversized payload", func(n *Notification) { n.Payload = []byte(`{"a":"` + strings.Repeat("a", maxPayloadSize-7) + `"}`) }},
	} {
		t.Run(tc.name, func(t *testing.T) {
			n := notification()
			tc.change(&n)
			if err := c.Send(context.Background(), n); err == nil || strings.Contains(err.Error(), "secret") {
				t.Fatal("expected sanitized validation error")
			}
		})
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if err := c.Send(ctx, notification()); !errors.Is(err, context.Canceled) {
		t.Fatal("expected canceled context")
	}
}

func TestSendSanitizesResponses(t *testing.T) {
	const leak = "https://secret.example/private-credential"
	for _, tc := range []struct {
		name, body string
		status     int
		want       error
	}{
		{"invalid", `{"reason":"BadDeviceToken"}`, http.StatusBadRequest, ErrInvalidDeviceToken},
		{"gone", leak, http.StatusGone, ErrInvalidDeviceToken},
		{"oversized error", `{"reason":"BadDeviceToken"}` + strings.Repeat(" ", maxErrorBody), http.StatusBadRequest, nil},
		{"different error", `{"reason":"` + leak + `"}`, http.StatusBadRequest, nil},
		{"server error", leak, http.StatusServiceUnavailable, nil},
		{"redirect", leak, http.StatusTemporaryRedirect, nil},
		{"network error", leak, 0, nil},
		{"deadline", leak, 0, context.DeadlineExceeded},
	} {
		t.Run(tc.name, func(t *testing.T) {
			calls := 0
			c, _ := newTestClient(t, func(req *http.Request) (*http.Response, error) {
				defer req.Body.Close()
				calls++
				if tc.status == 0 {
					if tc.want != nil {
						return nil, fmt.Errorf("%s: %w", tc.body, tc.want)
					}
					return nil, errors.New(tc.body)
				}
				resp := fakeResponse(tc.status, tc.body)
				if tc.status == http.StatusTemporaryRedirect {
					resp.Header = http.Header{"Location": []string{leak}}
				}
				return resp, nil
			})
			n := notification()
			err := c.Send(context.Background(), n)
			if calls != 1 || err == nil || strings.Contains(err.Error(), "secret") || strings.Contains(err.Error(), "http") || strings.Contains(err.Error(), n.DeviceToken) {
				t.Fatal("expected one request and a sanitized error")
			}
			if tc.want != nil && !errors.Is(err, tc.want) || tc.want == nil && errors.Is(err, ErrInvalidDeviceToken) {
				t.Fatalf("unexpected error classification: %v", err)
			}
		})
	}
}

func TestHTTPClientTransportPolicy(t *testing.T) {
	c := newHTTPClient()
	transport := c.Transport.(*http.Transport)
	if transport.Proxy != nil || transport.Protocols.HTTP1() || transport.Protocols.UnencryptedHTTP2() || !transport.Protocols.HTTP2() || c.Timeout <= 0 {
		t.Fatal("expected bounded direct HTTP/2-only transport")
	}
	tlsConfig := transport.TLSClientConfig
	if tlsConfig.MinVersion < tls.VersionTLS12 || tlsConfig.InsecureSkipVerify || tlsConfig.VerifyConnection(tls.ConnectionState{NegotiatedProtocol: "h2"}) != nil ||
		tlsConfig.VerifyConnection(tls.ConnectionState{}) == nil || tlsConfig.VerifyConnection(tls.ConnectionState{NegotiatedProtocol: "http/1.1"}) == nil {
		t.Fatal("expected verified TLS with HTTP/2 ALPN only")
	}
}
