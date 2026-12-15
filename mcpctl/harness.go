package main

// Coding harnesses (2026-12-14): Claude Code calls models through Magertron(TM) as an AGENT acting
// for a PERSON.
//
//   mcpctl login <url>                 the person signs in in a browser (OAuth + PKCE, any IdP the
//                                      console offers). The refresh token goes to the OS vault.
//   mcpctl token --llm                 a fresh short-lived token: the person, plus Claude Code on
//                                      this laptop (its key, from the vault). Claude Code's apiKeyHelper.
//   mcpctl harness claude-code         enroll this laptop's key, write ~/.claude/settings.json
//                                      (ANTHROPIC_BASE_URL, apiKeyHelper) and add the MCP servers
//                                      the person may use.
//   mcpctl harness claude-code --managed   the fleet's managed-settings.json, for Jamf / Intune / Fleet.
//
// Nothing secret is written to a file: the refresh token, the laptop's private key and the short-
// lived tokens live in the vault (vault.go). The config file holds the server, the OAuth client id,
// who signed in and the laptop key's kid.

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const (
	harnessClaudeCode = "claude-code"
	guardSocket       = "/run/magertron-guard/attest.sock"
	enrollPurpose     = "harness-key-enroll"
)

// personConfig is what `mcpctl login <url>` (no --token) keeps in the config file. No secret.
type personConfig struct {
	ClientID string                `json:"client_id,omitempty"`
	Person   string                `json:"person,omitempty"`
	Keys     map[string]harnessKey `json:"harness_keys,omitempty"` // by harness
}

type harnessKey struct {
	Kid   string `json:"kid"`
	Agent string `json:"agent"`
}

func personConfigPath() string { return filepath.Join(filepath.Dir(configPath()), "person.json") }

func loadPerson() personConfig {
	var p personConfig
	if b, err := os.ReadFile(personConfigPath()); err == nil {
		json.Unmarshal(b, &p)
	}
	if p.Keys == nil {
		p.Keys = map[string]harnessKey{}
	}
	return p
}

func savePerson(p personConfig) error {
	path := personConfigPath()
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return err
	}
	b, _ := json.MarshalIndent(p, "", "  ")
	return os.WriteFile(path, b, 0o600)
}

func die(format string, a ...interface{}) {
	fmt.Fprintf(os.Stderr, "Error: "+format+"\n", a...)
	os.Exit(1)
}

// ─── HTTP ────────────────────────────────────────────────────────────────────

type hresp struct {
	status int
	body   []byte
}

func (r hresp) json(v interface{}) error { return json.Unmarshal(r.body, v) }

func (r hresp) errText() string {
	var e map[string]interface{}
	if json.Unmarshal(r.body, &e) == nil {
		for _, k := range []string{"error_description", "detail", "message", "error"} {
			if s, ok := e[k].(string); ok && s != "" {
				return fmt.Sprintf("%d: %s", r.status, s)
			}
		}
	}
	s := strings.TrimSpace(string(r.body))
	if len(s) > 200 {
		s = s[:200]
	}
	return fmt.Sprintf("%d: %s", r.status, s)
}

func hdo(gf globalFlags, cfg Config, method, rawurl string, body []byte, ctype string, hdr map[string]string) (hresp, error) {
	cl, err := buildHTTPClient(cfg, gf)
	if err != nil {
		return hresp{}, err
	}
	var rd io.Reader
	if body != nil {
		rd = bytes.NewReader(body)
	}
	req, err := http.NewRequest(method, rawurl, rd)
	if err != nil {
		return hresp{}, err
	}
	if ctype != "" {
		req.Header.Set("Content-Type", ctype)
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "mcpctl/"+version)
	for k, v := range hdr {
		req.Header.Set(k, v)
	}
	resp, err := cl.Do(req)
	if err != nil {
		return hresp{}, err
	}
	defer resp.Body.Close()
	b, _ := io.ReadAll(io.LimitReader(resp.Body, 8<<20))
	return hresp{resp.StatusCode, b}, nil
}

func hjson(gf globalFlags, cfg Config, method, path, bearer string, v interface{}, hdr map[string]string) (hresp, error) {
	var b []byte
	if v != nil {
		var err error
		if raw, ok := v.([]byte); ok {
			b = raw
		} else if b, err = json.Marshal(v); err != nil {
			return hresp{}, err
		}
	}
	h := map[string]string{}
	for k, x := range hdr {
		h[k] = x
	}
	if bearer != "" {
		h["Authorization"] = "Bearer " + bearer
	}
	ct := ""
	if b != nil {
		ct = "application/json"
	}
	return hdo(gf, cfg, method, strings.TrimRight(cfg.Server, "/")+path, b, ct, h)
}

// ─── Person sign-in: OAuth 2.1 authorization code + PKCE, loopback redirect ──

type asMeta struct {
	Authorization string `json:"authorization_endpoint"`
	Token         string `json:"token_endpoint"`
	Registration  string `json:"registration_endpoint"`
}

func b64(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }

func randStr(n int) string {
	b := make([]byte, n)
	if _, err := rand.Read(b); err != nil {
		die("no randomness: %v", err)
	}
	return b64(b)
}

func openBrowser(u string) {
	var cmd *exec.Cmd
	switch runtime.GOOS {
	case "darwin":
		cmd = exec.Command("open", u)
	case "windows":
		cmd = exec.Command("rundll32", "url.dll,FileProtocolHandler", u)
	default:
		cmd = exec.Command("xdg-open", u)
	}
	cmd.Stdout, cmd.Stderr = nil, nil
	_ = cmd.Start()
}

func cmdLoginPerson(gf globalFlags, server string) {
	server = strings.TrimRight(server, "/")
	cfg := Config{Server: server, Insecure: gf.insecure, CACert: gf.caCert}
	r, err := hdo(gf, cfg, "GET", server+"/.well-known/oauth-authorization-server", nil, "", nil)
	if err != nil || r.status != 200 {
		die("could not read %s's sign-in settings: %v %s", server, err, r.errText())
	}
	var m asMeta
	if r.json(&m) != nil || m.Authorization == "" || m.Token == "" || m.Registration == "" {
		die("%s did not describe its sign-in (no OAuth endpoints)", server)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		die("could not open a local port for the sign-in: %v", err)
	}
	defer ln.Close()
	redirect := fmt.Sprintf("http://127.0.0.1:%d/callback", ln.Addr().(*net.TCPAddr).Port)

	// A public client for this sign-in (no secret: PKCE protects the code).
	r, err = hdo(gf, cfg, "POST", m.Registration, mustJSON(map[string]interface{}{
		"client_name": "mcpctl", "redirect_uris": []string{redirect},
		"grant_types": []string{"authorization_code", "refresh_token"}, "response_types": []string{"code"},
		"token_endpoint_auth_method": "none"}), "application/json", nil)
	if err != nil || (r.status != 200 && r.status != 201) {
		die("could not register mcpctl for sign-in: %v %s", err, r.errText())
	}
	var reg struct {
		ClientID string `json:"client_id"`
	}
	if r.json(&reg) != nil || reg.ClientID == "" {
		die("the sign-in registration returned no client id")
	}

	verifier := randStr(48)
	sum := sha256.Sum256([]byte(verifier))
	state := randStr(18)
	q := url.Values{"response_type": {"code"}, "client_id": {reg.ClientID}, "redirect_uri": {redirect},
		"code_challenge": {b64(sum[:])}, "code_challenge_method": {"S256"}, "state": {state}, "scope": {"mcp"}}
	authURL := m.Authorization + "?" + q.Encode()

	type result struct{ code, err string }
	done := make(chan result, 1)
	srv := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		if req.URL.Path != "/callback" {
			http.NotFound(w, req)
			return
		}
		v := req.URL.Query()
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		switch {
		case v.Get("state") != state:
			fmt.Fprint(w, "<p>This sign-in was not started here. Close this tab.</p>")
			done <- result{err: "the sign-in answer did not match (state)"}
		case v.Get("error") != "":
			fmt.Fprint(w, "<p>Sign-in was not completed. Close this tab.</p>")
			done <- result{err: v.Get("error") + ": " + v.Get("error_description")}
		default:
			fmt.Fprint(w, "<p>Signed in to Magertron&trade;. You can close this tab.</p>")
			done <- result{code: v.Get("code")}
		}
	})}
	go srv.Serve(ln)
	defer srv.Shutdown(context.Background())

	fmt.Println("Opening your browser to sign in. If it does not open, visit:")
	fmt.Println("  " + authURL)
	openBrowser(authURL)
	var res result
	select {
	case res = <-done:
	case <-time.After(5 * time.Minute):
		die("no sign-in after 5 minutes")
	}
	if res.err != "" {
		die("sign-in: %s", res.err)
	}
	form := url.Values{"grant_type": {"authorization_code"}, "code": {res.code}, "redirect_uri": {redirect},
		"client_id": {reg.ClientID}, "code_verifier": {verifier}}
	r, err = hdo(gf, cfg, "POST", m.Token, []byte(form.Encode()), "application/x-www-form-urlencoded", nil)
	if err != nil || r.status != 200 {
		die("sign-in: the token request failed: %v %s", err, r.errText())
	}
	var tok struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
		Expires int64  `json:"expires_in"`
	}
	if r.json(&tok) != nil || tok.Access == "" || tok.Refresh == "" {
		die("sign-in: no tokens in the answer")
	}
	if err := vaultPut(server, "refresh", tok.Refresh); err != nil {
		die("could not keep your sign-in in the OS vault: %v", err)
	}
	cacheToken(server, "access", tok.Access, tok.Expires)
	vaultDelete(server, "llm") // a token for whoever signed in before

	// The config file: who and where, never a token. A service-account token from an earlier
	// `login --token` is removed, so the person's sign-in is what this mcpctl uses.
	saved := loadConfigFileOnly()
	saved.Server, saved.Token = server, ""
	if gf.insecure {
		saved.Insecure = true
	}
	if gf.caCert != "" {
		saved.CACert = gf.caCert
	}
	if err := saveConfig(saved); err != nil {
		die("%v", err)
	}
	p := loadPerson()
	p.ClientID, p.Person = reg.ClientID, jwtSub(tok.Access)
	if err := savePerson(p); err != nil {
		die("%v", err)
	}
	fmt.Printf("✓ Signed in to %s as %s. Your sign-in is in the OS vault, not a file.\n", server, p.Person)
}

func mustJSON(v interface{}) []byte {
	b, err := json.Marshal(v)
	if err != nil {
		die("%v", err)
	}
	return b
}

// jwtSub: the sub claim, read without verifying - for display and for naming the person in a
// request the server then checks against the verified token.
func jwtSub(tok string) string {
	parts := strings.Split(tok, ".")
	if len(parts) < 2 {
		return ""
	}
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ""
	}
	var c struct {
		Sub string `json:"sub"`
	}
	json.Unmarshal(raw, &c)
	return c.Sub
}

// ─── Short-lived tokens, cached in the vault with their expiry ──────────────

type cached struct {
	Token string `json:"t"`
	Exp   int64  `json:"e"`
}

func cacheToken(server, name, tok string, expiresIn int64) {
	if expiresIn <= 0 {
		expiresIn = 300
	}
	_ = vaultPut(server, name, string(mustJSON(cached{tok, time.Now().Unix() + expiresIn})))
}

func cachedToken(server, name string, minLeft int64) string {
	raw, err := vaultGet(server, name)
	if err != nil {
		return ""
	}
	var c cached
	if json.Unmarshal([]byte(raw), &c) != nil || c.Exp-time.Now().Unix() < minLeft {
		return ""
	}
	return c.Token
}

// personToken: the person's access token, refreshed when it is near its end. The caller holds the lock.
func personToken(gf globalFlags, cfg Config) (string, error) {
	if t := cachedToken(cfg.Server, "access", 60); t != "" {
		return t, nil
	}
	p := loadPerson()
	refresh, err := vaultGet(cfg.Server, "refresh")
	if err != nil || p.ClientID == "" {
		return "", fmt.Errorf("not signed in as a person here - run: mcpctl login %s", cfg.Server)
	}
	r, err := hdo(gf, cfg, "GET", cfg.Server+"/.well-known/oauth-authorization-server", nil, "", nil)
	var m asMeta
	if err != nil || r.status != 200 || r.json(&m) != nil || m.Token == "" {
		return "", fmt.Errorf("could not reach %s's sign-in", cfg.Server)
	}
	form := url.Values{"grant_type": {"refresh_token"}, "refresh_token": {refresh}, "client_id": {p.ClientID}}
	r, err = hdo(gf, cfg, "POST", m.Token, []byte(form.Encode()), "application/x-www-form-urlencoded", nil)
	if err != nil {
		return "", err
	}
	if r.status != 200 {
		return "", fmt.Errorf("your sign-in has ended (%s) - run: mcpctl login %s", r.errText(), cfg.Server)
	}
	var tok struct {
		Access  string `json:"access_token"`
		Refresh string `json:"refresh_token"`
		Expires int64  `json:"expires_in"`
	}
	if r.json(&tok) != nil || tok.Access == "" {
		return "", errors.New("the refresh answered without a token")
	}
	if tok.Refresh != "" { // rotated: the old one is spent
		if err := vaultPut(cfg.Server, "refresh", tok.Refresh); err != nil {
			return "", fmt.Errorf("could not keep the new refresh token: %v", err)
		}
	}
	cacheToken(cfg.Server, "access", tok.Access, tok.Expires)
	return tok.Access, nil
}

func withLock(fn func() error) error {
	dir := filepath.Dir(configPath())
	os.MkdirAll(dir, 0o700)
	unlock, err := tokenLock(filepath.Join(dir, "token.lock"))
	if err != nil {
		return err
	}
	defer unlock()
	return fn()
}

// ─── The laptop's key: ES256, private half in the vault ─────────────────────

func keyName(harness string) string { return "harness-key:" + harness }

func loadKey(server, harness string) (*ecdsa.PrivateKey, error) {
	raw, err := vaultGet(server, keyName(harness))
	if err != nil {
		return nil, err
	}
	blk, _ := pem.Decode([]byte(raw))
	if blk == nil {
		return nil, errors.New("the laptop key in the vault is unreadable")
	}
	k, err := x509.ParseECPrivateKey(blk.Bytes)
	if err != nil {
		return nil, err
	}
	return k, nil
}

func newKey(server, harness string) (*ecdsa.PrivateKey, error) {
	k, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return nil, err
	}
	der, err := x509.MarshalECPrivateKey(k)
	if err != nil {
		return nil, err
	}
	if err := vaultPut(server, keyName(harness), string(pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: der}))); err != nil {
		return nil, err
	}
	return k, nil
}

func publicPEM(k *ecdsa.PrivateKey) string {
	der, _ := x509.MarshalPKIXPublicKey(&k.PublicKey)
	return string(pem.EncodeToMemory(&pem.Block{Type: "PUBLIC KEY", Bytes: der}))
}

// assertion: the agent's key-pair sign-in for /api/v1/token/exchange (include/mcp/sa_keys.hpp):
// iss = sub = the agent, aud = the exchange URL, one minute at most, a fresh jti.
func assertion(k *ecdsa.PrivateKey, kid, agent, aud string) (string, error) {
	now := time.Now().Unix()
	h := b64(mustJSON(map[string]string{"alg": "ES256", "kid": kid, "typ": "JWT"}))
	c := b64(mustJSON(map[string]interface{}{"iss": agent, "sub": agent, "aud": aud,
		"iat": now, "exp": now + 50, "jti": randStr(18)}))
	digest := sha256.Sum256([]byte(h + "." + c))
	r, s, err := ecdsa.Sign(rand.Reader, k, digest[:])
	if err != nil {
		return "", err
	}
	sig := make([]byte, 64)
	pad := func(b *big.Int, out []byte) { bb := b.Bytes(); copy(out[32-len(bb):], bb) }
	pad(r, sig[:32])
	pad(s, sig[32:])
	return h + "." + c + "." + b64(sig), nil
}

// ─── mcpctl token --llm ─────────────────────────────────────────────────────

// cmdToken prints ONLY the token (Claude Code's apiKeyHelper reads stdout). Everything else to stderr.
func cmdToken(gf globalFlags, args []string) {
	llm, harness := false, harnessClaudeCode
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--llm":
			llm = true
		case "--harness":
			if i+1 < len(args) {
				harness = args[i+1]
				i++
			}
		}
	}
	cfg := loadConfig()
	if cfg.Server == "" {
		die("not signed in - run: mcpctl login <url>")
	}
	var out string
	err := withLock(func() error {
		var e error
		if llm {
			out, e = llmToken(gf, cfg, harness)
		} else {
			out, e = personToken(gf, cfg)
		}
		return e
	})
	if err != nil {
		die("%v", err)
	}
	fmt.Print(out)
}

// llmToken: Claude Code's token for the person signed in here - the person's access token
// (subject) exchanged with this laptop's key-pair assertion (actor). The caller holds the lock.
func llmToken(gf globalFlags, cfg Config, harness string) (string, error) {
	var out string
	if t := cachedToken(cfg.Server, "llm", 60); t != "" {
		out = t
		return out, nil
	}
	person, err := personToken(gf, cfg)
	if err != nil {
		return "", err
	}
	p := loadPerson()
	hk, ok := p.Keys[harness]
	if !ok {
		return "", fmt.Errorf("this laptop has no %s key yet - run: mcpctl harness %s", harness, harness)
	}
	k, err := loadKey(cfg.Server, harness)
	if err != nil {
		return "", fmt.Errorf("this laptop's %s key is not in the vault (%v) - run: mcpctl harness %s", harness, err, harness)
	}
	as, err := assertion(k, hk.Kid, hk.Agent, cfg.Server+"/api/v1/token/exchange")
	if err != nil {
		return "", err
	}
	r, err := hjson(gf, cfg, "POST", "/api/v1/token/exchange", "", map[string]string{
		"grant_type":         "urn:ietf:params:oauth:grant-type:token-exchange",
		"subject_token":      person,
		"subject_token_type": "urn:ietf:params:oauth:token-type:access_token",
		"actor_token":        as,
		"actor_token_type":   "urn:ietf:params:oauth:token-type:jwt",
	}, nil)
	if err != nil {
		return "", err
	}
	if r.status != 200 {
		return "", fmt.Errorf("Magertron refused Claude Code on this laptop (%s)", r.errText())
	}
	var t struct {
		Access  string `json:"access_token"`
		Expires int64  `json:"expires_in"`
	}
	if r.json(&t) != nil || t.Access == "" {
		return "", errors.New("the exchange answered without a token")
	}
	cacheToken(cfg.Server, "llm", t.Access, t.Expires)
	out = t.Access
	return out, nil
}

// ─── mcpctl harness claude-code ─────────────────────────────────────────────

func cmdHarness(gf globalFlags, args []string) {
	if len(args) < 1 || args[0] != harnessClaudeCode {
		fmt.Println("Usage: mcpctl harness claude-code [--namespace NS] [--managed] [--no-mcp]")
		fmt.Println("  Sets up Claude Code on this laptop to call models through Magertron(TM) as you.")
		fmt.Println("  --managed   print the fleet's managed-settings.json (for Jamf / Intune / Fleet) and stop")
		os.Exit(1)
	}
	harness := args[0]
	ns, managed, noMCP := "", false, false
	for i := 1; i < len(args); i++ {
		switch args[i] {
		case "--namespace", "-n":
			if i+1 >= len(args) {
				die("--namespace needs a value")
			}
			ns = args[i+1]
			i++
		case "--managed":
			managed = true
		case "--no-mcp":
			noMCP = true
		default:
			die("unknown option %s", args[i])
		}
	}
	cfg := loadConfig()
	if cfg.Server == "" {
		die("sign in first: mcpctl login <url>")
	}
	var person string
	if err := withLock(func() error { var e error; person, e = personToken(gf, cfg); return e }); err != nil {
		die("%v", err)
	}
	if ns == "" {
		ns = pickNamespace(gf, cfg, person)
	}

	if managed {
		settings, _ := fetchSettings(gf, cfg, person, harness, ns, "")
		b, _ := json.MarshalIndent(settings["managed_settings"], "", "  ")
		fmt.Println(string(b))
		return
	}

	p := loadPerson()
	device, state := ensureKey(gf, cfg, person, &p, harness)
	settings, base := fetchSettings(gf, cfg, person, harness, ns, device)
	writeClaudeSettings(settings, base)
	if !noMCP {
		addMCPServers(gf, cfg, person)
	}
	fmt.Println()
	switch state {
	case "approved":
		fmt.Println("✓ Claude Code is set up. Start it with: claude")
	default:
		fmt.Println("⏳ Waiting for an admin: Governance -> Coding harnesses -> Claude Code.")
		fmt.Println("   Claude Code's model calls are refused until then. Then start it with: claude")
	}
}

func pickNamespace(gf globalFlags, cfg Config, person string) string {
	r, err := hjson(gf, cfg, "GET", "/api/v1/auth/my-namespaces", person, nil, nil)
	if err == nil && r.status == 200 {
		var j struct {
			Namespaces []interface{} `json:"namespaces"`
		}
		if r.json(&j) == nil && len(j.Namespaces) == 1 {
			if s, ok := j.Namespaces[0].(string); ok {
				return s
			}
			if m, ok := j.Namespaces[0].(map[string]interface{}); ok {
				if s, ok := m["name"].(string); ok {
					return s
				}
			}
		}
	}
	die("say which namespace: mcpctl harness claude-code --namespace <ns>")
	return ""
}

// ensureKey: this laptop's key, enrolled. On a laptop with AgentColonel(TM), the guard signs the
// enrollment with the device key and Magertron approves it at once; otherwise an admin approves it.
func ensureKey(gf globalFlags, cfg Config, person string, p *personConfig, harness string) (device, state string) {
	if hk, ok := p.Keys[harness]; ok {
		if _, err := loadKey(cfg.Server, harness); err == nil {
			if st := keyState(gf, cfg, person, harness, hk.Kid); st == "approved" || st == "pending" {
				fmt.Printf("✓ This laptop's Claude Code key is %s (%s).\n", st, hk.Kid)
				return "", st
			}
		}
	}
	k, err := newKey(cfg.Server, harness)
	if err != nil {
		die("could not keep this laptop's key in the OS vault: %v", err)
	}
	host, _ := os.Hostname()
	body := mustJSON(map[string]interface{}{"purpose": enrollPurpose, "harness": harness, "person": jwtSub(person),
		"public_key": publicPEM(k), "device": "", "host": host, "client": "mcpctl/" + version})
	hdr := map[string]string{}
	if sig, dev, err := guardSign(body); err == nil {
		hdr["X-Magertron-Device-Signature"] = sig
		device = dev
	} else if !errors.Is(err, os.ErrNotExist) {
		fmt.Fprintf(os.Stderr, "  AgentColonel(TM) did not sign this laptop's key (%v) - an admin approves it instead.\n", err)
	}
	r, err := hjson(gf, cfg, "POST", "/api/v1/harness/"+harness+"/keys", person, body, hdr)
	if err != nil || (r.status != 200 && r.status != 201) {
		vaultDelete(cfg.Server, keyName(harness))
		die("could not enroll this laptop's key: %v %s", err, r.errText())
	}
	var j struct {
		Key struct {
			Kid, Agent, State, Via string
		} `json:"key"`
	}
	r.json(&j)
	p.Keys[harness] = harnessKey{Kid: j.Key.Kid, Agent: j.Key.Agent}
	if err := savePerson(*p); err != nil {
		die("%v", err)
	}
	vaultDelete(cfg.Server, "llm")
	if j.Key.State == "approved" {
		fmt.Printf("✓ This laptop's Claude Code key is enrolled and approved by AgentColonel(TM) (%s).\n", j.Key.Kid)
	} else {
		fmt.Printf("✓ This laptop's Claude Code key is enrolled (%s); an admin approves it.\n", j.Key.Kid)
	}
	return device, j.Key.State
}

func keyState(gf globalFlags, cfg Config, person, harness, kid string) string {
	r, err := hjson(gf, cfg, "GET", "/api/v1/harness/"+harness+"/keys", person, nil, nil)
	if err != nil || r.status != 200 {
		return ""
	}
	var j struct {
		Keys []struct{ Kid, State string } `json:"keys"`
	}
	r.json(&j)
	for _, k := range j.Keys {
		if k.Kid == kid {
			return k.State
		}
	}
	return ""
}

// guardSign: AgentColonel(TM)'s signature over body, from the guard's socket (Linux, enrolled
// laptops). os.ErrNotExist when there is no guard here.
func guardSign(body []byte) (sig, device string, err error) {
	if runtime.GOOS != "linux" {
		return "", "", os.ErrNotExist
	}
	if _, err := os.Stat(guardSocket); err != nil {
		return "", "", os.ErrNotExist
	}
	cl := &http.Client{Timeout: 10 * time.Second, Transport: &http.Transport{
		DialContext: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "unix", guardSocket)
		}}}
	resp, err := cl.Post("http://guard/sign", "application/json", bytes.NewReader(body))
	if err != nil {
		return "", "", err
	}
	defer resp.Body.Close()
	var j map[string]string
	json.NewDecoder(io.LimitReader(resp.Body, 1<<16)).Decode(&j)
	if resp.StatusCode != 200 || j["authorization"] == "" {
		return "", "", fmt.Errorf("%d %s", resp.StatusCode, j["error"])
	}
	return j["authorization"], j["device_id"], nil
}

func fetchSettings(gf globalFlags, cfg Config, person, harness, ns, device string) (map[string]interface{}, string) {
	hdr := map[string]string{"X-Magertron-Client": "mcpctl/" + version}
	if device != "" {
		hdr["X-Magertron-Device"] = device
	}
	r, err := hjson(gf, cfg, "GET", "/api/v1/harness/"+harness+"/settings?namespace="+url.QueryEscape(ns), person, nil, hdr)
	if err != nil {
		die("%v", err)
	}
	if r.status == 404 {
		die("Claude Code is not set up for namespace %s yet - an admin saves it in Governance -> Coding harnesses", ns)
	}
	if r.status != 200 {
		die("could not read Claude Code's settings: %s", r.errText())
	}
	var j map[string]interface{}
	if r.json(&j) != nil {
		die("Claude Code's settings are not JSON")
	}
	ms, _ := j["managed_settings"].(map[string]interface{})
	env, _ := ms["env"].(map[string]interface{})
	base, _ := env["ANTHROPIC_BASE_URL"].(string)
	if base == "" {
		die("the settings name no model route (ANTHROPIC_BASE_URL)")
	}
	return j, base
}

// writeClaudeSettings merges the model route and the key helper into ~/.claude/settings.json,
// keeping everything else there. A copy of the old file is kept beside it.
func writeClaudeSettings(settings map[string]interface{}, base string) {
	home, err := os.UserHomeDir()
	if err != nil {
		die("%v", err)
	}
	path := filepath.Join(home, ".claude", "settings.json")
	cur := map[string]interface{}{}
	if b, err := os.ReadFile(path); err == nil {
		if json.Unmarshal(b, &cur) != nil {
			die("%s is not valid JSON - fix or move it, then run this again", path)
		}
		os.WriteFile(path+".bak-"+time.Now().Format("20060102-150405"), b, 0o600)
	}
	ms, _ := settings["managed_settings"].(map[string]interface{})
	menv, _ := ms["env"].(map[string]interface{})
	env, _ := cur["env"].(map[string]interface{})
	if env == nil {
		env = map[string]interface{}{}
	}
	env["ANTHROPIC_BASE_URL"] = base
	if ttl, ok := menv["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"]; ok {
		env["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"] = ttl
	}
	cur["env"] = env
	exe, err := os.Executable()
	if err != nil {
		exe = "mcpctl"
	}
	if strings.ContainsAny(exe, " '\"") {
		exe = `"` + exe + `"`
	}
	cur["apiKeyHelper"] = exe + " token --llm"
	os.MkdirAll(filepath.Dir(path), 0o700)
	b, _ := json.MarshalIndent(cur, "", "  ")
	if err := os.WriteFile(path, append(b, '\n'), 0o600); err != nil {
		die("%v", err)
	}
	fmt.Printf("✓ %s: models through %s, key from mcpctl.\n", path, base)
}

// addMCPServers adds the Magertron(TM) MCP servers this person may use, with `claude mcp add`
// (user scope), so Claude Code keeps its own file. Claude Code signs in to each one itself (OAuth).
func addMCPServers(gf globalFlags, cfg Config, person string) {
	r, err := hjson(gf, cfg, "GET", "/api/v1/portal/catalog", person, nil, nil)
	if err != nil || r.status != 200 {
		fmt.Fprintf(os.Stderr, "  Could not list your MCP servers (%v %s) - skipped.\n", err, r.errText())
		return
	}
	var cat struct {
		Servers []struct {
			Name      string `json:"name"`
			Namespace string `json:"namespace"`
			Tools     []struct {
				Access string `json:"access"`
			} `json:"tools"`
		} `json:"servers"`
	}
	r.json(&cat)
	claude, lookErr := exec.LookPath("claude")
	added := 0
	for _, s := range cat.Servers {
		usable := false
		for _, t := range s.Tools {
			if t.Access != "denied" && t.Access != "deny" {
				usable = true
			}
		}
		if !usable {
			continue
		}
		rs, err := hjson(gf, cfg, "GET", "/api/v1/servers/"+url.PathEscape(s.Namespace)+"/"+url.PathEscape(s.Name), person, nil, nil)
		var sv struct {
			GatewayURL string `json:"gateway_url"`
		}
		if err != nil || rs.status != 200 || rs.json(&sv) != nil || sv.GatewayURL == "" {
			continue
		}
		name := "magertron-" + s.Name
		if lookErr != nil {
			fmt.Printf("  claude mcp add --transport http --scope user %s %s\n", name, sv.GatewayURL)
			continue
		}
		out, err := exec.Command(claude, "mcp", "add", "--transport", "http", "--scope", "user", name, sv.GatewayURL).CombinedOutput()
		if err != nil && !strings.Contains(string(out), "already exists") {
			fmt.Fprintf(os.Stderr, "  %s: %s\n", name, strings.TrimSpace(string(out)))
			continue
		}
		added++
	}
	if lookErr != nil {
		fmt.Println("  (Claude Code is not on PATH: run the lines above once it is installed.)")
		return
	}
	fmt.Printf("✓ %d Magertron MCP server(s) in Claude Code (user scope).\n", added)
}
