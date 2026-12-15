package main

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// A map stands in for the OS vault.
func fakeVault(t *testing.T) map[string]string {
	t.Helper()
	m := map[string]string{}
	var mu sync.Mutex
	vaultPutFn = func(a, v string) error { mu.Lock(); defer mu.Unlock(); m[a] = v; return nil }
	vaultGetFn = func(a string) (string, error) {
		mu.Lock()
		defer mu.Unlock()
		v, ok := m[a]
		if !ok {
			return "", errNotFound
		}
		return v, nil
	}
	vaultDeleteFn = func(a string) error { mu.Lock(); defer mu.Unlock(); delete(m, a); return nil }
	t.Cleanup(func() { vaultPutFn, vaultGetFn, vaultDeleteFn = osVaultPut, osVaultGet, osVaultDelete })
	return m
}

func tempHome(t *testing.T) string {
	t.Helper()
	d := t.TempDir()
	t.Setenv("HOME", d)
	t.Setenv("XDG_CONFIG_HOME", filepath.Join(d, ".config"))
	t.Setenv("MCPCTL_SERVER", "")
	t.Setenv("MCPCTL_TOKEN", "")
	return d
}

func parseJWS(t *testing.T, tok string) (map[string]interface{}, map[string]interface{}, []byte, string) {
	t.Helper()
	p := strings.Split(tok, ".")
	if len(p) != 3 {
		t.Fatalf("not a JWS: %q", tok)
	}
	var h, c map[string]interface{}
	hb, _ := base64.RawURLEncoding.DecodeString(p[0])
	cb, _ := base64.RawURLEncoding.DecodeString(p[1])
	sig, _ := base64.RawURLEncoding.DecodeString(p[2])
	json.Unmarshal(hb, &h)
	json.Unmarshal(cb, &c)
	return h, c, sig, p[0] + "." + p[1]
}

func verifyES256(pub *ecdsa.PublicKey, input string, sig []byte) bool {
	if len(sig) != 64 {
		return false
	}
	d := sha256.Sum256([]byte(input))
	return ecdsa.Verify(pub, d[:], new(big.Int).SetBytes(sig[:32]), new(big.Int).SetBytes(sig[32:]))
}

func TestAssertionShape(t *testing.T) {
	fakeVault(t)
	k, err := newKey("https://m.example", "claude-code")
	if err != nil {
		t.Fatal(err)
	}
	tok, err := assertion(k, "hk-abc", "claude-code", "https://m.example/api/v1/token/exchange")
	if err != nil {
		t.Fatal(err)
	}
	h, c, sig, input := parseJWS(t, tok)
	if h["alg"] != "ES256" || h["kid"] != "hk-abc" || h["jwk"] != nil {
		t.Errorf("header %v", h)
	}
	if c["iss"] != "claude-code" || c["sub"] != "claude-code" || c["aud"] != "https://m.example/api/v1/token/exchange" {
		t.Errorf("claims %v", c)
	}
	if exp, iat := c["exp"].(float64), c["iat"].(float64); exp-iat > 60 || exp <= iat {
		t.Errorf("lifetime %v..%v: the server takes at most a minute", iat, exp)
	}
	if s, _ := c["jti"].(string); len(s) < 16 {
		t.Errorf("jti %q", s)
	}
	if !verifyES256(&k.PublicKey, input, sig) {
		t.Error("the signature does not verify")
	}
	// The private key round-trips through the vault, never a file.
	k2, err := loadKey("https://m.example", "claude-code")
	if err != nil || !k2.Equal(k) {
		t.Errorf("vault round trip: %v", err)
	}
}

// fakeMagertron: OAuth metadata and refresh (rotating), harness key enrollment, and a token
// exchange that checks the actor assertion against the enrolled key, as the platform does.
type fakeMagertron struct {
	*httptest.Server
	mu         sync.Mutex
	refresh    string
	pub        *ecdsa.PublicKey
	kid        string
	exchanges  int
	enrollSig  string
	enrollBody map[string]interface{}
	lastActor  map[string]interface{}
}

func newFake(t *testing.T) *fakeMagertron {
	f := &fakeMagertron{refresh: "mcpr_one"}
	f.Server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		f.mu.Lock()
		defer f.mu.Unlock()
		body, _ := io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/.well-known/oauth-authorization-server":
			json.NewEncoder(w).Encode(map[string]string{"authorization_endpoint": f.URL + "/authorize",
				"token_endpoint": f.URL + "/token", "registration_endpoint": f.URL + "/register"})
		case "/token":
			r.Body = io.NopCloser(strings.NewReader(string(body)))
			r.ParseForm()
			if r.Form.Get("grant_type") != "refresh_token" || r.Form.Get("refresh_token") != f.refresh ||
				r.Form.Get("client_id") != "cli-1" {
				w.WriteHeader(400)
				w.Write([]byte(`{"error":"invalid_grant","error_description":"refresh token used"}`))
				return
			}
			f.refresh = f.refresh + "x" // rotated
			json.NewEncoder(w).Encode(map[string]interface{}{"access_token": jwtFor("alice"),
				"refresh_token": f.refresh, "expires_in": 900})
		case "/api/v1/harness/claude-code/keys":
			if r.Header.Get("Authorization") != "Bearer "+jwtFor("alice") {
				w.WriteHeader(401)
				return
			}
			if r.Method == "GET" {
				json.NewEncoder(w).Encode(map[string]interface{}{"keys": []map[string]string{{"kid": f.kid, "state": "approved"}}})
				return
			}
			json.Unmarshal(body, &f.enrollBody)
			f.enrollSig = r.Header.Get("X-Magertron-Device-Signature")
			blk, _ := pem.Decode([]byte(f.enrollBody["public_key"].(string)))
			pk, err := x509.ParsePKIXPublicKey(blk.Bytes)
			if err != nil {
				w.WriteHeader(400)
				return
			}
			f.pub, f.kid = pk.(*ecdsa.PublicKey), "hk-test"
			w.WriteHeader(201)
			json.NewEncoder(w).Encode(map[string]interface{}{"key": map[string]string{
				"kid": f.kid, "agent": "claude-code", "state": "pending", "via": "admin"}})
		case "/api/v1/token/exchange":
			var b map[string]string
			json.Unmarshal(body, &b)
			if b["subject_token"] != jwtFor("alice") || b["grant_type"] != "urn:ietf:params:oauth:grant-type:token-exchange" {
				w.WriteHeader(401)
				return
			}
			h, c, sig, input := parseJWS(t, b["actor_token"])
			f.lastActor = c
			if f.pub == nil || h["kid"] != f.kid || !verifyES256(f.pub, input, sig) ||
				c["aud"] != f.URL+"/api/v1/token/exchange" {
				w.WriteHeader(401)
				w.Write([]byte(`{"error":"actor_token verification failed"}`))
				return
			}
			f.exchanges++
			json.NewEncoder(w).Encode(map[string]interface{}{"access_token": "agent-for-alice", "expires_in": 300})
		default:
			w.WriteHeader(404)
		}
	}))
	t.Cleanup(f.Close)
	return f
}

// jwtFor: an unsigned token naming sub (the fake does not verify it; mcpctl only reads sub).
func jwtFor(sub string) string {
	return "e30." + base64.RawURLEncoding.EncodeToString([]byte(`{"sub":"`+sub+`"}`)) + ".sig"
}

func TestEnrollAndLLMToken(t *testing.T) {
	tempHome(t)
	v := fakeVault(t)
	f := newFake(t)
	cfg := Config{Server: f.URL}
	gf := globalFlags{}
	if err := saveConfig(cfg); err != nil {
		t.Fatal(err)
	}
	savePerson(personConfig{ClientID: "cli-1", Person: "alice"})
	vaultPut(f.URL, "refresh", "mcpr_one")

	// No laptop key yet: a clear next step, no token.
	if _, err := llmToken(gf, cfg, "claude-code"); err == nil || !strings.Contains(err.Error(), "mcpctl harness claude-code") {
		t.Fatalf("no key: %v", err)
	}

	person, err := personToken(gf, cfg)
	if err != nil || person != jwtFor("alice") {
		t.Fatalf("person token: %v", err)
	}
	if got, _ := vaultGet(f.URL, "refresh"); got != "mcpr_onex" {
		t.Errorf("the rotated refresh token was not kept: %q", got)
	}
	p := loadPerson()
	_, state := ensureKey(gf, cfg, person, &p, "claude-code")
	if state != "pending" || p.Keys["claude-code"].Kid != "hk-test" {
		t.Fatalf("enroll: state %q keys %v", state, p.Keys)
	}
	if f.enrollBody["purpose"] != "harness-key-enroll" || f.enrollBody["person"] != "alice" ||
		strings.Contains(f.enrollBody["public_key"].(string), "PRIVATE") {
		t.Errorf("enrollment body %v", f.enrollBody)
	}
	if f.enrollSig != "" {
		t.Errorf("signed without a guard: %q", f.enrollSig)
	}

	tok, err := llmToken(gf, cfg, "claude-code")
	if err != nil || tok != "agent-for-alice" {
		t.Fatalf("llm token: %q %v", tok, err)
	}
	if f.lastActor["sub"] != "claude-code" {
		t.Errorf("actor %v", f.lastActor)
	}
	// Cached: a second call within its life does not exchange again.
	if tok2, _ := llmToken(gf, cfg, "claude-code"); tok2 != tok || f.exchanges != 1 {
		t.Errorf("cache: %q, %d exchanges", tok2, f.exchanges)
	}
	// Nothing secret in a file.
	filepath.Walk(filepath.Dir(configPath()), func(path string, info os.FileInfo, err error) error {
		if info != nil && !info.IsDir() {
			b, _ := os.ReadFile(path)
			for _, s := range []string{"mcpr_", "PRIVATE KEY", "agent-for-alice"} {
				if strings.Contains(string(b), s) {
					t.Errorf("%s holds %q", path, s)
				}
			}
		}
		return nil
	})
	for a := range v {
		if !strings.HasPrefix(a, f.URL+"|") {
			t.Errorf("vault item outside this server: %q", a)
		}
	}
}

func TestEndedSignInSaysLogin(t *testing.T) {
	tempHome(t)
	fakeVault(t)
	f := newFake(t)
	cfg := Config{Server: f.URL}
	savePerson(personConfig{ClientID: "cli-1", Person: "alice"})
	vaultPut(f.URL, "refresh", "mcpr_stale")
	_, err := personToken(globalFlags{}, cfg)
	if err == nil || !strings.Contains(err.Error(), "mcpctl login "+f.URL) {
		t.Errorf("ended sign-in: %v", err)
	}
}

func TestWriteClaudeSettingsMerges(t *testing.T) {
	home := tempHome(t)
	path := filepath.Join(home, ".claude", "settings.json")
	os.MkdirAll(filepath.Dir(path), 0o700)
	os.WriteFile(path, []byte(`{"theme":"dark","env":{"FOO":"1"},"permissions":{"allow":["Bash(ls)"]}}`), 0o600)
	settings := map[string]interface{}{"managed_settings": map[string]interface{}{
		"env": map[string]interface{}{"ANTHROPIC_BASE_URL": "https://m.example/api/v1/llm/ns/srv/anthropic",
			"CLAUDE_CODE_API_KEY_HELPER_TTL_MS": "240000"},
		"apiKeyHelper": "mcpctl token --llm"}}
	writeClaudeSettings(settings, "https://m.example/api/v1/llm/ns/srv/anthropic")
	var got map[string]interface{}
	b, _ := os.ReadFile(path)
	json.Unmarshal(b, &got)
	env := got["env"].(map[string]interface{})
	if got["theme"] != "dark" || env["FOO"] != "1" || got["permissions"] == nil {
		t.Errorf("lost the user's keys: %s", b)
	}
	if env["ANTHROPIC_BASE_URL"] != "https://m.example/api/v1/llm/ns/srv/anthropic" || env["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"] != "240000" {
		t.Errorf("env %v", env)
	}
	if h, _ := got["apiKeyHelper"].(string); !strings.HasSuffix(h, " token --llm") {
		t.Errorf("apiKeyHelper %q", h)
	}
	baks, _ := filepath.Glob(path + ".bak-*")
	if len(baks) != 1 {
		t.Errorf("no backup of the old settings")
	}
	_ = time.Now
}
