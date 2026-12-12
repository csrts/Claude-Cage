package apns

import (
	"bytes"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"time"
)

const (
	maxKeyFileSize = 16 * 1024
	// APNs accepts provider tokens up to an hour old, but rejects rotation
	// more often than every 20 minutes on a connection.
	refreshInterval = 50 * time.Minute
)

func readSigningKey(path string) (*ecdsa.PrivateKey, error) {
	file, err := openPrivateKeyFile(path)
	if err != nil {
		return nil, err
	}
	defer file.Close()
	data, err := io.ReadAll(io.LimitReader(file, maxKeyFileSize+1))
	defer clear(data)
	if err != nil || len(data) > maxKeyFileSize {
		return nil, errors.New("apns: could not read key file within the size limit")
	}
	encoded := bytes.TrimSpace(data)
	if !bytes.HasPrefix(encoded, []byte("-----BEGIN PRIVATE KEY-----")) || bytes.Count(encoded, []byte("-----BEGIN ")) != 1 {
		return nil, errors.New("apns: key file must contain one unencrypted PKCS#8 PEM private key")
	}
	block, rest := pem.Decode(encoded)
	if block == nil || block.Type != "PRIVATE KEY" || len(block.Headers) != 0 || len(bytes.TrimSpace(rest)) != 0 {
		return nil, errors.New("apns: key file must contain one unencrypted PKCS#8 PEM private key")
	}
	defer clear(block.Bytes)
	parsed, err := x509.ParsePKCS8PrivateKey(block.Bytes)
	key, ok := parsed.(*ecdsa.PrivateKey)
	if err != nil || !ok || key.Curve != elliptic.P256() {
		return nil, errors.New("apns: key file must contain an ECDSA P-256 private key")
	}
	return key, nil
}

func (c *Client) providerToken() (string, error) {
	c.mu.Lock()
	defer c.mu.Unlock()

	issuedAt := c.now().Unix()
	if issuedAt <= 0 || issuedAt < c.issuedAt {
		// Avoid using a JWT that is now dated in the future, or refreshing it
		// early on an existing APNs connection after a wall-clock adjustment.
		return "", errors.New("apns: system clock is not suitable for signing a provider token")
	}
	if c.token != "" && issuedAt-c.issuedAt < int64(refreshInterval/time.Second) {
		return c.token, nil
	}

	// These structs contain only strings and an integer, which cannot fail to marshal.
	header, _ := json.Marshal(struct {
		Algorithm string `json:"alg"`
		KeyID     string `json:"kid"`
	}{"ES256", c.keyID})
	claims, _ := json.Marshal(struct {
		Issuer   string `json:"iss"`
		IssuedAt int64  `json:"iat"`
	}{c.teamID, issuedAt})
	enc := base64.RawURLEncoding
	unsigned := enc.EncodeToString(header) + "." + enc.EncodeToString(claims)
	digest := sha256.Sum256([]byte(unsigned))
	r, s, err := ecdsa.Sign(rand.Reader, c.key, digest[:])
	if err != nil {
		return "", errors.New("apns: could not sign provider token")
	}
	var signature [64]byte // JOSE uses fixed-width R || S rather than ASN.1 DER.
	r.FillBytes(signature[:32])
	s.FillBytes(signature[32:])
	c.token = unsigned + "." + enc.EncodeToString(signature[:])
	c.issuedAt = issuedAt
	return c.token, nil
}
