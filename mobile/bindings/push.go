package cagemobile

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"time"
)

// PushOperation is only called by the native notification coordinator. It takes
// a closed set of operations, not a URL or HTTP method from a notification.
// The requests still use the authenticated paired-device transport allowlist.
func (c *Client) PushOperation(operation string, payload []byte) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 7*time.Second)
	defer cancel()
	var method, path string
	switch operation {
	case "status":
		method, path, payload = http.MethodGet, "/api/mobile/cli/push", nil
	case "register":
		method, path = http.MethodPost, "/api/mobile/cli/push"
	case "activity":
		method, path = http.MethodPost, "/api/mobile/cli/push/activity"
	case "sessions":
		method, path, payload = http.MethodGet, "/api/mobile/cli/sessions", nil
	default:
		return nil, errors.New("unsupported notification operation")
	}
	r, err := c.native.Do(ctx, method, path, payload)
	if err != nil {
		return nil, errors.New("notification operation unavailable")
	}
	var body json.RawMessage
	if r.Status == http.StatusOK && json.Valid(r.Body) {
		body = r.Body
	}
	return json.Marshal(struct {
		Status int             `json:"status"`
		Body   json.RawMessage `json:"body"`
	}{r.Status, body})
}
