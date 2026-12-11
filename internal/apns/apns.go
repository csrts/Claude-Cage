// Package apns sends Cage notifications through the Apple Push Notification service.
package apns

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
	"unicode/utf8"
)

const (
	sandboxOrigin    = "https://api.sandbox.push.apple.com"
	productionOrigin = "https://api.push.apple.com"
	maxPayloadSize   = 4096
	maxDeviceToken   = 1024 // Bound the path without assuming a fixed device token length.
	maxCollapseID    = 64
	maxErrorBody     = 4096
	maxExpiry        = 30 * 24 * time.Hour
	requestTimeout   = 15 * time.Second
)

// ErrInvalidDeviceToken indicates malformed input or a token APNs rejected as invalid or inactive.
var ErrInvalidDeviceToken = errors.New("apns: invalid device token")

// Notification is an alert or Live Activity push. Zero ExpiresAt means APNs must
// not store the push; a nonzero expiry must be in the next 30 days. Zero Priority
// selects the APNs default. Payload is the uncompressed JSON object to send.
type Notification struct {
	DeviceToken string
	Kind        string
	CollapseID  string
	ExpiresAt   time.Time
	Priority    int
	Payload     []byte
}

// Client holds one APNs configuration and reuses its connection and provider token.
// Use NewFromEnv; a Client is safe for concurrent sends and must not be copied.
type Client struct {
	origin   string
	bundleID string
	keyID    string
	teamID   string
	key      *ecdsa.PrivateKey
	http     *http.Client
	now      func() time.Time

	mu       sync.Mutex
	token    string
	issuedAt int64
}

// NewFromEnv returns (nil, nil) when all APNs settings are empty. Otherwise all
// five CAGE_APNS settings are required, including the environment, and the key
// file must be private to the local operator.
func NewFromEnv() (*Client, error) {
	settings := [...]string{
		"CAGE_APNS_KEY_FILE",
		"CAGE_APNS_KEY_ID",
		"CAGE_APNS_TEAM_ID",
		"CAGE_APNS_BUNDLE_ID",
		"CAGE_APNS_ENVIRONMENT",
	}
	var values [len(settings)]string
	configured := false
	for i, name := range settings {
		values[i] = os.Getenv(name)
		configured = configured || values[i] != ""
	}
	if !configured {
		return nil, nil
	}
	for i, value := range values {
		if value == "" {
			return nil, fmt.Errorf("apns: %s is required", settings[i])
		}
	}
	keyPath, keyID, teamID, bundleID, environment := values[0], values[1], values[2], values[3], values[4]
	if !validIdentifier(keyID, 10, 10, "") {
		return nil, errors.New("apns: invalid CAGE_APNS_KEY_ID")
	}
	if !validIdentifier(teamID, 10, 10, "") {
		return nil, errors.New("apns: invalid CAGE_APNS_TEAM_ID")
	}
	if !validIdentifier(bundleID, 1, 255, ".-") || bundleID[0] == '.' || bundleID[len(bundleID)-1] == '.' || strings.Contains(bundleID, "..") {
		return nil, errors.New("apns: invalid CAGE_APNS_BUNDLE_ID")
	}
	var origin string
	switch environment {
	case "sandbox":
		origin = sandboxOrigin
	case "production":
		origin = productionOrigin
	default:
		return nil, errors.New("apns: CAGE_APNS_ENVIRONMENT must be sandbox or production")
	}
	key, err := readSigningKey(keyPath)
	if err != nil {
		return nil, err
	}
	return &Client{origin: origin, bundleID: bundleID, keyID: keyID, teamID: teamID, key: key, http: newHTTPClient(), now: time.Now}, nil
}

func validIdentifier(s string, min, max int, extra string) bool {
	if len(s) < min || len(s) > max {
		return false
	}
	for i := 0; i < len(s); i++ {
		b := s[i]
		if !('0' <= b && b <= '9' || 'A' <= b && b <= 'Z' || 'a' <= b && b <= 'z' || strings.IndexByte(extra, b) >= 0) {
			return false
		}
	}
	return true
}

func newHTTPClient() *http.Client {
	protocols := new(http.Protocols)
	protocols.SetHTTP2(true)
	return &http.Client{
		Transport: &http.Transport{
			Protocols: protocols, // No HTTP/1.1 or cleartext fallback, and no proxy from the environment.
			TLSClientConfig: &tls.Config{
				MinVersion: tls.VersionTLS12,
				VerifyConnection: func(state tls.ConnectionState) error {
					if state.NegotiatedProtocol != "h2" {
						return errors.New("apns: HTTP/2 negotiation failed")
					}
					return nil
				},
			},
			IdleConnTimeout:        10 * time.Minute,
			DisableCompression:     true,
			MaxResponseHeaderBytes: 16 * 1024,
		},
		Timeout: requestTimeout,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
}

// Send submits one push. Success means APNs accepted it, not that a device received it.
func (c *Client) Send(ctx context.Context, req Notification) error {
	if c == nil || c.http == nil {
		return errors.New("apns: client is not configured")
	}
	if ctx == nil {
		return errors.New("apns: missing request context")
	}
	if err := contextError(ctx.Err()); err != nil {
		return err
	}
	topic := c.bundleID
	switch req.Kind {
	case "alert":
	case "liveactivity":
		topic += ".push-type.liveactivity"
	default:
		return errors.New("apns: unsupported notification kind")
	}
	if !validDeviceToken(req.DeviceToken) {
		return ErrInvalidDeviceToken
	}
	if len(req.CollapseID) > maxCollapseID || !utf8.ValidString(req.CollapseID) ||
		strings.TrimSpace(req.CollapseID) != req.CollapseID || strings.ContainsFunc(req.CollapseID, unicode.IsControl) {
		return errors.New("apns: invalid collapse ID")
	}
	if req.Priority != 0 && req.Priority != 5 && req.Priority != 10 && (req.Priority != 1 || req.Kind != "alert") {
		return errors.New("apns: invalid notification priority")
	}
	var expiry int64
	if !req.ExpiresAt.IsZero() {
		now := c.now()
		expiry = req.ExpiresAt.Unix()
		if expiry <= now.Unix() || expiry > now.Add(maxExpiry).Unix() {
			return errors.New("apns: expiration must be in the next 30 days")
		}
	}
	if len(req.Payload) == 0 || len(req.Payload) > maxPayloadSize || !utf8.Valid(req.Payload) ||
		!json.Valid(req.Payload) || bytes.TrimSpace(req.Payload)[0] != '{' {
		return errors.New("apns: payload must be a JSON object of at most 4096 bytes")
	}

	token, err := c.providerToken()
	if err != nil {
		return err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodPost, c.origin+"/3/device/"+req.DeviceToken, bytes.NewReader(req.Payload))
	if err != nil {
		return errors.New("apns: could not construct request")
	}
	httpReq.Header.Set("authorization", "bearer "+token)
	httpReq.Header.Set("content-type", "application/json")
	httpReq.Header.Set("apns-push-type", req.Kind)
	httpReq.Header.Set("apns-topic", topic)
	httpReq.Header.Set("apns-expiration", strconv.FormatInt(expiry, 10))
	if req.Priority != 0 {
		httpReq.Header.Set("apns-priority", strconv.Itoa(req.Priority))
	}
	if req.CollapseID != "" {
		httpReq.Header.Set("apns-collapse-id", req.CollapseID)
	}

	resp, err := c.http.Do(httpReq)
	if err != nil {
		// The underlying error can contain the full URL (including the device token).
		if err := contextError(err); err != nil {
			return err
		}
		return errors.New("apns: notification request failed")
	}
	defer resp.Body.Close()
	switch resp.StatusCode {
	case http.StatusOK:
		return nil
	case http.StatusGone:
		return ErrInvalidDeviceToken
	case http.StatusBadRequest:
		// Inspect only the small, structured error needed for token invalidation.
		var result struct{ Reason string }
		body, err := io.ReadAll(io.LimitReader(resp.Body, maxErrorBody+1))
		if err == nil && len(body) <= maxErrorBody && json.Unmarshal(body, &result) == nil && result.Reason == "BadDeviceToken" {
			return ErrInvalidDeviceToken
		}
	}
	return fmt.Errorf("apns: notification rejected (HTTP %d)", resp.StatusCode)
}

func contextError(err error) error {
	switch {
	case errors.Is(err, context.Canceled):
		return context.Canceled
	case errors.Is(err, context.DeadlineExceeded):
		return context.DeadlineExceeded
	default:
		return nil
	}
}

func validDeviceToken(token string) bool {
	if len(token) == 0 || len(token)%2 != 0 || len(token) > maxDeviceToken {
		return false
	}
	for i := 0; i < len(token); i++ {
		b := token[i]
		if !('0' <= b && b <= '9' || 'a' <= b && b <= 'f' || 'A' <= b && b <= 'F') {
			return false
		}
	}
	return true
}
