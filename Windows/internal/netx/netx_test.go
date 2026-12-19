package netx

import (
	"bytes"
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/dns"
	"leapin.dev/windows/internal/policy"
)

func TestChaCha20Poly1305RFC8439Vector(t *testing.T) {
	// RFC 8439 Section 2.8.2 test vector
	key, _ := hex.DecodeString("808182838485868788898a8b8c8d8e8f909192939495969798999a9b9c9d9e9f")
	nonce, _ := hex.DecodeString("070000004041424344454647")
	aad, _ := hex.DecodeString("50515253c0c1c2c3c4c5c6c7")
	pt := []byte("Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the future, sunscreen would be it.")
	wantCT, _ := hex.DecodeString(
		"d31a8d34648e60db7b86afbc53ef7ec2a4aded51296e08fea9e2b5a736ee62d6" +
			"3dbea45e8ca9671282fafb69da92728b1a71de0a9e060b2905d6a5b67ecd3b36" +
			"92ddbd7f2d778b8c9803aee328091b58fab324e4fad675945585808b4831d7bc" +
			"3ff4def08e4b7a9de576d26586cec64b6116" +
			"1ae10b594f09e26a7e902ecbd0600691")

	aead, err := newChaCha20Poly1305(key)
	if err != nil {
		t.Fatal(err)
	}
	got := aead.Seal(nil, nonce, pt, aad)
	if !bytes.Equal(got, wantCT) {
		t.Fatalf("RFC 8439 seal mismatch:\ngot : %x\nwant: %x", got, wantCT)
	}
	opened, err := aead.Open(nil, nonce, got, aad)
	if err != nil || !bytes.Equal(opened, pt) {
		t.Fatalf("RFC 8439 open failed: err=%v pt=%q", err, opened)
	}
}

func TestShadowsocksAEADStreamRoundTrip(t *testing.T) {
	for _, cipherName := range []string{"aes-256-gcm", "aes-128-gcm", "chacha20-ietf-poly1305"} {
		spec, err := lookupSSCipher(cipherName)
		if err != nil {
			t.Fatalf("%s: %v", cipherName, err)
		}
		c1, c2 := net.Pipe()
		mk := evpBytesToKey("leapin-test-password", spec.keyLen)
		s1 := &ssAEADConn{Conn: c1, spec: spec, masterKey: mk}
		s2 := &ssAEADConn{Conn: c2, spec: spec, masterKey: mk}

		payload := bytes.Repeat([]byte("Hello Leapin Windows! "), 1000) // > maxChunk (16383)
		go func() {
			_, _ = s1.Write(payload)
			_ = s1.Close()
		}()
		got, err := io.ReadAll(s2)
		_ = s2.Close()
		if err != nil || !bytes.Equal(got, payload) {
			t.Fatalf("%s stream roundtrip failed: err=%v len=%d/%d", cipherName, err, len(got), len(payload))
		}
	}
}

func TestProxyServerHTTPAndSOCKS5EndToEnd(t *testing.T) {
	// Local target HTTP server
	target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Leapin-Test", "ok")
		_, _ = io.WriteString(w, "hello-from-target")
	}))
	defer target.Close()

	prof := core.DefaultProfile()
	prof.Rules = []core.Rule{
		{Kind: core.RuleDomain, Value: "doubleclick.net", Policy: "REJECT", Raw: "DOMAIN,doubleclick.net,REJECT"},
		{Kind: core.RuleMatch, Value: "", Policy: "DIRECT", Raw: "MATCH,DIRECT"},
	}
	ab := policy.NewAdBlockEngine(true, true, nil, nil)
	router := policy.NewRuleEngine(prof, ab, nil)
	res := dns.NewResolver(core.DNSConfig{Mode: core.DNSSystem}, ab)
	dialer := NewOutboundDialer(res)
	flows := NewFlowTracker(100)
	capStore := NewCaptureStore(100)

	srv := NewProxyServer(ProxyOptions{Port: 0, EnableHTTP: true, EnableSOCKS5: true}, router, dialer, flows, capStore)
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	defer srv.Stop()

	proxyURL, _ := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", srv.Port()))
	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)}}

	// 1. Plain HTTP through proxy
	resp, err := client.Get(target.URL + "/test?token=secret123")
	if err != nil {
		t.Fatalf("HTTP proxy request failed: %v", err)
	}
	body, _ := io.ReadAll(resp.Body)
	resp.Body.Close()
	if resp.StatusCode != 200 || string(body) != "hello-from-target" {
		t.Fatalf("unexpected HTTP proxy response: %d %q", resp.StatusCode, string(body))
	}

	// Verify capture redaction + HAR export (server records asynchronously right after flushing response)
	var caps []core.CapturedRequest
	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		caps = capStore.List(10)
		if len(caps) > 0 {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if len(caps) == 0 || !bytes.Contains([]byte(caps[0].URL), []byte("<redacted>")) {
		t.Fatalf("expected redacted capture URL, got %+v", caps)
	}
	if har, err := capStore.ExportHAR(); err != nil || !bytes.Contains(har, []byte(`"version": "1.2"`)) {
		t.Fatalf("HAR export failed: %v", err)
	}

	// 2. Blocked ad domain returns 403
	adResp, err := client.Get("http://doubleclick.net/ad.js")
	if err != nil {
		t.Fatalf("blocked domain HTTP error: %v", err)
	}
	adResp.Body.Close()
	if adResp.StatusCode != 403 {
		t.Fatalf("expected 403 for blocked ad domain, got %d", adResp.StatusCode)
	}

	// 3. SOCKS5 handshake & relay to target
	u, _ := url.Parse(target.URL)
	host, portStr, _ := net.SplitHostPort(u.Host)
	var portNum uint16
	fmt.Sscanf(portStr, "%d", &portNum)

	conn, err := dialer.dialSOCKS5Proxy(context.Background(), core.OutboundConfig{
		Type: core.OutboundSOCKS5,
		Host: "127.0.0.1",
		Port: uint16(srv.Port()),
	}, host, portNum)
	if err != nil {
		t.Fatalf("SOCKS5 dial through mixed proxy failed: %v", err)
	}
	defer conn.Close()
	_, _ = io.WriteString(conn, "GET / HTTP/1.1\r\nHost: "+u.Host+"\r\nConnection: close\r\n\r\n")
	raw, _ := io.ReadAll(conn)
	if !bytes.Contains(raw, []byte("hello-from-target")) {
		t.Fatalf("unexpected SOCKS5 response: %q", string(raw))
	}
}
