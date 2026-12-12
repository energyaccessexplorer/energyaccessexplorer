package main

import (
	"crypto"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/rsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"
)

var (
	test_key_once sync.Once
	test_key      *rsa.PrivateKey
)

// auth_test_key is the key tokens are signed with; auth_setup is pointed at its
// private-less PEM file.
func auth_test_key(t *testing.T) *rsa.PrivateKey {
	t.Helper()

	test_key_once.Do(func() {
		key, err := rsa.GenerateKey(rand.Reader, 2048)
		if err != nil {
			t.Fatal(err)
		}

		test_key = key
	})

	der, err := x509.MarshalPKIXPublicKey(&test_key.PublicKey)
	if err != nil {
		t.Fatal(err)
	}

	auth_tmpdir(t)
	file := filepath.Join(tmpdir, "public.pem")
	if err := os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der}), 0644); err != nil {
		t.Fatal(err)
	}

	if err := auth_setup(file, ""); err != nil {
		t.Fatal(err)
	}

	return test_key
}

// auth_tmpdir points the package's tmpdir at a test-local directory.
func auth_tmpdir(t *testing.T) {
	t.Helper()
	tmpdir = t.TempDir()
}

func b64(v any) string {
	var b []byte

	switch v := v.(type) {
	case []byte:
		b = v
	default:
		b, _ = json.Marshal(v)
	}

	return base64.RawURLEncoding.EncodeToString(b)
}

// token signs claims as the legacy auth service does (RS256, no kid) when kid
// is empty, and as Supabase Auth does when it is set.
func token(t *testing.T, key *rsa.PrivateKey, kid string, claims map[string]any) string {
	t.Helper()

	if _, ok := claims["exp"]; !ok {
		claims["exp"] = time.Now().Add(time.Hour).Unix()
	}

	header := map[string]any{"alg": "RS256", "typ": "JWT"}
	if kid != "" {
		header["kid"] = kid
	}

	body := b64(header) + "." + b64(claims)

	digest := sha256.Sum256([]byte(body))
	signature, err := rsa.SignPKCS1v15(rand.Reader, key, crypto.SHA256, digest[:])
	if err != nil {
		t.Fatal(err)
	}

	return body + "." + b64(signature)
}

func auth_request(authorization string) *http.Request {
	r := httptest.NewRequest("POST", "/routines?routine=simplify", nil)
	if authorization != "" {
		r.Header.Set("Authorization", authorization)
	}

	return r
}

func TestAuthAcceptsSupabaseToken(t *testing.T) {
	key := auth_test_key(t)

	supabase := token(t, key, "eae-dev", map[string]any{
		"sub":        "0b6b4a6f-2e26-4afa-a38e-c641d2ee9957",
		"role":       "authenticated",
		"email":      "someone@example.org",
		"aud":        "authenticated",
		"iat":        time.Now().Unix(),
		"exp":        time.Now().Add(time.Hour).Unix(),
		"session_id": "c4b5a1d0-0000-4000-8000-000000000000",
	})

	c, err := auth_check(auth_request("Bearer "+supabase), nil)
	if err != nil {
		t.Fatal(err)
	}

	if got, want := c.user(), "0b6b4a6f-2e26-4afa-a38e-c641d2ee9957"; got != want {
		t.Errorf("user %s, want %s", got, want)
	}
}

func TestAuthAcceptsLegacyToken(t *testing.T) {
	key := auth_test_key(t)

	legacy := token(t, key, "", map[string]any{
		"id":  "5c841971-573a-4d6c-b382-f85d41a6684f",
		"iat": time.Now().Unix(),
		"exp": time.Now().Add(time.Hour).Unix(),
	})

	c, err := auth_check(auth_request("Bearer "+legacy), nil)
	if err != nil {
		t.Fatal(err)
	}

	if got, want := c.user(), "5c841971-573a-4d6c-b382-f85d41a6684f"; got != want {
		t.Errorf("user %s, want %s", got, want)
	}
}

func TestAuthRejectsInvalidTimes(t *testing.T) {
	key := auth_test_key(t)

	for _, test := range []struct {
		name   string
		claims map[string]any
	}{
		{"expired", map[string]any{"sub": "u", "exp": time.Now().Add(-time.Hour).Unix()}},
		{"missing expiration", map[string]any{"sub": "u", "exp": nil}},
		{"not valid yet", map[string]any{"sub": "u", "nbf": time.Now().Add(time.Hour).Unix()}},
	} {
		t.Run(test.name, func(t *testing.T) {
			bearer := token(t, key, "eae-dev", test.claims)
			if _, err := auth_check(auth_request("Bearer "+bearer), nil); err == nil {
				t.Fatal("token accepted")
			}
		})
	}
}

func TestAuthRejectsOtherKeys(t *testing.T) {
	auth_test_key(t)

	other, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}

	foreign := token(t, other, "eae-dev", map[string]any{"sub": "someone"})

	if _, err := auth_check(auth_request("Bearer "+foreign), nil); err == nil {
		t.Error("a token signed by another key was accepted")
	}

	if _, err := auth_check(auth_request(""), nil); err == nil {
		t.Error("a request without a token was accepted")
	}

	if _, err := auth_check(auth_request("Bearer nonsense"), nil); err == nil {
		t.Error("a malformed token was accepted")
	}
}

func TestAuthRoles(t *testing.T) {
	key := auth_test_key(t)

	legacy := token(t, key, "", map[string]any{"id": "u", "role": "director"})
	if _, err := auth_check(auth_request("Bearer "+legacy), []string{"admin", "director"}); err != nil {
		t.Errorf("legacy role rejected: %s", err)
	}
	if _, err := auth_check(auth_request("Bearer "+legacy), []string{"admin"}); err == nil {
		t.Error("legacy role accepted where it is not allowed")
	}

	// Supabase Auth's own "role" is a Postgres role; the application role the
	// admin API pins on a user lives in app_metadata.
	supabase := token(t, key, "eae-dev", map[string]any{
		"sub":          "u",
		"role":         "authenticated",
		"app_metadata": map[string]any{"role": "director"},
	})

	if _, err := auth_check(auth_request("Bearer "+supabase), []string{"director"}); err != nil {
		t.Errorf("app_metadata role rejected: %s", err)
	}

	if _, err := auth_check(auth_request("Bearer "+supabase), []string{"admin"}); err == nil {
		t.Error("app_metadata role accepted where it is not allowed")
	}

	// user_metadata is writable by the token's own subject.
	selfgranted := token(t, key, "eae-dev", map[string]any{
		"sub":           "u",
		"role":          "authenticated",
		"user_metadata": map[string]any{"role": "director"},
	})

	if _, err := auth_check(auth_request("Bearer "+selfgranted), []string{"director"}); err == nil {
		t.Error("user_metadata role accepted")
	}

	if _, err := auth_check(auth_request("Bearer "+supabase), []string{"*"}); err != nil {
		t.Errorf("wildcard rejected a valid token: %s", err)
	}
}

// token_es signs claims the way Supabase Auth does: ES256, under a kid.
func token_es(t *testing.T, key *ecdsa.PrivateKey, kid string, claims map[string]any) string {
	t.Helper()

	if _, ok := claims["exp"]; !ok {
		claims["exp"] = time.Now().Add(time.Hour).Unix()
	}

	header := map[string]any{"alg": "ES256", "typ": "JWT", "kid": kid}
	body := b64(header) + "." + b64(claims)

	digest := sha256.Sum256([]byte(body))
	r, s, err := ecdsa.Sign(rand.Reader, key, digest[:])
	if err != nil {
		t.Fatal(err)
	}

	// JOSE's ES256 signature is r || s, each the curve's width.
	width := key.Curve.Params().BitSize / 8
	sig := make([]byte, 2*width)
	r.FillBytes(sig[:width])
	s.FillBytes(sig[width:])

	return body + "." + b64(sig)
}

func jwk_rsa(t *testing.T, kid string, key *rsa.PublicKey) map[string]any {
	t.Helper()

	return map[string]any{
		"kty": "RSA", "kid": kid, "alg": "RS256",
		"n": b64(key.N.Bytes()),
		"e": b64(big.NewInt(int64(key.E)).Bytes()),
	}
}

func jwk_ec(t *testing.T, kid string, key *ecdsa.PublicKey) map[string]any {
	t.Helper()

	return map[string]any{
		"kty": "EC", "kid": kid, "alg": "ES256", "crv": "P-256",
		"x": b64(key.X.Bytes()),
		"y": b64(key.Y.Bytes()),
	}
}

func jwks_file(t *testing.T, keys ...map[string]any) string {
	t.Helper()

	b, err := json.Marshal(map[string]any{"keys": keys})
	if err != nil {
		t.Fatal(err)
	}

	file := filepath.Join(t.TempDir(), "jwks.json")
	if err := os.WriteFile(file, b, 0644); err != nil {
		t.Fatal(err)
	}

	return file
}

// A key set covers both issuers: the legacy service's RS256 and Supabase
// Auth's ES256, each under its own kid, and refuses everything else.
func TestAuthJWKSCoversBothIssuers(t *testing.T) {
	rsaKey, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}
	ecKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	if err := auth_setup("", jwks_file(t,
		jwk_rsa(t, "legacy", &rsaKey.PublicKey),
		jwk_ec(t, "eae-dev", &ecKey.PublicKey),
	)); err != nil {
		t.Fatal(err)
	}

	if _, err := auth_check(auth_request("Bearer "+token(t, rsaKey, "legacy", map[string]any{"id": "u", "role": "director"})), []string{"director"}); err != nil {
		t.Errorf("legacy RS256 token rejected: %s", err)
	}

	if _, err := auth_check(auth_request("Bearer "+token_es(t, ecKey, "eae-dev", map[string]any{"sub": "u", "app_metadata": map[string]any{"role": "director"}})), []string{"director"}); err != nil {
		t.Errorf("Supabase ES256 token rejected: %s", err)
	}

	other, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := auth_check(auth_request("Bearer "+token_es(t, other, "eae-dev", map[string]any{"sub": "u"})), nil); err == nil {
		t.Error("a token signed by another key was accepted")
	}

	// An RS256 token naming the EC key's kid must not ride that key's name.
	if _, err := auth_check(auth_request("Bearer "+token(t, rsaKey, "eae-dev", map[string]any{"sub": "u"})), nil); err == nil {
		t.Error("an RS256 token was accepted under the ES256 key's kid")
	}
}

// A JWKS at an address is fetched, and reloaded when Supabase rotates to a
// kid the cached set does not hold.
func TestAuthJWKSRotatesFromAddress(t *testing.T) {
	jwks_refresh = 0
	t.Cleanup(func() { jwks_refresh = 5 * time.Minute })

	old, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	doc := []byte(`{"keys":[]}`)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write(doc)
	}))
	t.Cleanup(srv.Close)

	publish := func(kid string, key *ecdsa.PrivateKey) {
		b, err := json.Marshal(map[string]any{"keys": []map[string]any{jwk_ec(t, kid, &key.PublicKey)}})
		if err != nil {
			t.Fatal(err)
		}
		doc = b
	}

	publish("kid-a", old)
	if err := auth_setup("", srv.URL); err != nil {
		t.Fatal(err)
	}
	if _, err := auth_check(auth_request("Bearer "+token_es(t, old, "kid-a", map[string]any{"sub": "u"})), nil); err != nil {
		t.Errorf("fetched JWKS rejected: %s", err)
	}

	// Supabase rotates to a new key under a new kid.
	next, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	publish("kid-b", next)

	if _, err := auth_check(auth_request("Bearer "+token_es(t, next, "kid-b", map[string]any{"sub": "u"})), nil); err != nil {
		t.Errorf("rotated key rejected: %s", err)
	}
}

func TestAuthJWKSChecksIssuer(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}

	doc, err := json.Marshal(map[string]any{"keys": []map[string]any{jwk_ec(t, "kid", &key.PublicKey)}})
	if err != nil {
		t.Fatal(err)
	}
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write(doc)
	}))
	t.Cleanup(srv.Close)

	if err := auth_setup("", srv.URL+"/auth/v1/.well-known/jwks.json"); err != nil {
		t.Fatal(err)
	}
	issuer := srv.URL + "/auth/v1"
	valid := token_es(t, key, "kid", map[string]any{"sub": "u", "iss": issuer})
	if _, err := auth_check(auth_request("Bearer "+valid), nil); err != nil {
		t.Fatalf("valid issuer rejected: %s", err)
	}

	wrong := token_es(t, key, "kid", map[string]any{"sub": "u", "iss": srv.URL + "/another-project"})
	if _, err := auth_check(auth_request("Bearer "+wrong), nil); err == nil {
		t.Fatal("wrong issuer accepted")
	}
}

func check(token_ string) *httptest.ResponseRecorder {
	r := httptest.NewRequest("GET", "/check", nil)
	if token_ != "" {
		r.Header.Set("Authorization", "Bearer "+token_)
	}

	w := httptest.NewRecorder()
	_check(w, r)

	return w
}

func TestCheckAcceptsSupabaseToken(t *testing.T) {
	key := auth_test_key(t)
	roles = arrayFlag{"root", "leader"}

	supabase := token(t, key, "eae-dev", map[string]any{
		"sub":        "0b6b4a6f-2e26-4afa-a38e-c641d2ee9957",
		"role":       "authenticated",
		"email":      "someone@example.org",
		"aud":        "authenticated",
		"iat":        time.Now().Unix(),
		"exp":        time.Now().Add(time.Hour).Unix(),
		"session_id": "c4b5a1d0-0000-4000-8000-000000000000",
	})

	w := check(supabase)
	if w.Code != http.StatusForbidden {
		t.Fatalf("status %d: a Supabase token carries no role in the allowed set, so it must be refused: %s", w.Code, w.Body)
	}

	roles = arrayFlag{"root", "authenticated"}

	w = check(supabase)
	if w.Code != http.StatusOK {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}

	var body map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}

	if body["user"] != "0b6b4a6f-2e26-4afa-a38e-c641d2ee9957" {
		t.Errorf("user %q, want the sub claim", body["user"])
	}
}

func TestCheckAcceptsLegacyToken(t *testing.T) {
	key := auth_test_key(t)
	roles = arrayFlag{"root", "leader"}

	legacy := token(t, key, "", map[string]any{
		"id":   "5c841971-573a-4d6c-b382-f85d41a6684f",
		"role": "leader",
		"iat":  time.Now().Unix(),
		"exp":  time.Now().Add(time.Hour).Unix(),
	})

	w := check(legacy)
	if w.Code != http.StatusOK {
		t.Fatalf("status %d: %s", w.Code, w.Body)
	}

	var body map[string]string
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}

	if body["user"] != "5c841971-573a-4d6c-b382-f85d41a6684f" || body["role"] != "leader" {
		t.Errorf("claims %v", body)
	}
}

func TestCheckRefusesUnknownRoles(t *testing.T) {
	key := auth_test_key(t)
	roles = arrayFlag{"root"}

	legacy := token(t, key, "", map[string]any{"id": "u", "role": "leader"})
	if w := check(legacy); w.Code != http.StatusForbidden {
		t.Errorf("status %d: a role outside the allowed set was accepted", w.Code)
	}

	other, err := rsa.GenerateKey(rand.Reader, 2048)
	if err != nil {
		t.Fatal(err)
	}

	foreign := token(t, other, "eae-dev", map[string]any{"sub": "u", "role": "root"})
	if w := check(foreign); w.Code != http.StatusForbidden {
		t.Errorf("status %d: a token signed by another key was accepted", w.Code)
	}

	if w := check(""); w.Code != http.StatusForbidden {
		t.Errorf("status %d: a request without a token was accepted", w.Code)
	}

	granted := token(t, key, "eae-dev", map[string]any{"sub": "u", "role": "authenticated", "app_metadata": map[string]any{"role": "root"}})
	if w := check(granted); w.Code != http.StatusOK {
		t.Errorf("status %d: an app_metadata role in the allowed set was refused", w.Code)
	}

	// user_metadata is writable by the token's own subject.
	selfgranted := token(t, key, "eae-dev", map[string]any{"sub": "u", "role": "authenticated", "user_metadata": map[string]any{"role": "root"}})
	if w := check(selfgranted); w.Code != http.StatusForbidden {
		t.Errorf("status %d: a user_metadata role was accepted", w.Code)
	}
}
