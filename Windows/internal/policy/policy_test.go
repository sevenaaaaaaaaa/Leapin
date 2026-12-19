package policy

import (
	"encoding/base64"
	"strings"
	"testing"

	"leapin.dev/windows/internal/core"
)

func TestAdBlockTrieAndAllowList(t *testing.T) {
	ab := NewAdBlockEngine(true, true, []string{
		"||tracker.test^",
		"0.0.0.0 badhost.example",
		"@@||ok.doubleclick.net^",
	}, []string{"allowed.tracker.test"})

	if ab.RuleCount() < 80 {
		t.Fatalf("expected builtin + custom rules, got %d", ab.RuleCount())
	}
	if v := ab.Check("ads.doubleclick.net", false); !v.Blocked {
		t.Fatal("expected ads.doubleclick.net to be blocked")
	}
	if v := ab.Check("ok.doubleclick.net", false); v.Blocked {
		t.Fatal("expected exception rule @@||ok.doubleclick.net^ to allow")
	}
	if v := ab.Check("sub.tracker.test", false); !v.Blocked {
		t.Fatal("expected sub.tracker.test to be blocked")
	}
	if v := ab.Check("allowed.tracker.test", false); v.Blocked {
		t.Fatal("expected allowlist domain to pass")
	}
	if v := ab.Check("badhost.example", false); !v.Blocked {
		t.Fatal("expected hosts entry to block")
	}
}

func TestRuleEngineAndPolicyResolver(t *testing.T) {
	prof := core.DefaultProfile()
	prof.Outbounds = append(prof.Outbounds, core.OutboundConfig{
		Name: "JP-01", Type: core.OutboundTrojan, Host: "192.0.2.10", Port: 443, Password: "secret", TLS: true,
	})
	prof.Groups = []core.PolicyGroup{
		{Name: "PROXY", Type: core.GroupSelect, Proxies: []string{"JP-01", "DIRECT"}, Selected: "JP-01"},
	}
	prof.Selections = map[string]string{"PROXY": "JP-01"}
	prof.Home = []core.HomeResource{{ID: "h1", Name: "NAS", Host: "nas.home.ts.net", Port: 5000, Protocol: "http", Direct: true}}

	ab := NewAdBlockEngine(true, true, nil, nil)
	eng := NewRuleEngine(prof, ab, nil)

	// Ad domain blocked first
	if d := eng.Decide(core.ConnectionMeta{Host: "doubleclick.net", Port: 443}); !d.IsBlocked || d.Outbound.Type != core.OutboundReject {
		t.Fatalf("expected ad domain blocked, got %+v", d)
	}
	// Fuse home resource direct
	if d := eng.Decide(core.ConnectionMeta{Host: "nas.home.ts.net", Port: 5000}); d.Outbound.Name != "DIRECT" || !strings.HasPrefix(d.MatchedRule, "FUSE-HOST") {
		t.Fatalf("expected fuse home override DIRECT, got %+v", d)
	}
	// CN IP -> GEOIP,CN,DIRECT
	if d := eng.Decide(core.ConnectionMeta{Host: "114.114.114.114", Port: 443}); d.Outbound.Name != "DIRECT" {
		t.Fatalf("expected CN IP DIRECT, got %+v", d)
	}
	// Foreign domain -> MATCH,PROXY -> JP-01
	if d := eng.Decide(core.ConnectionMeta{Host: "example.org", Port: 443}); d.Outbound.Name != "JP-01" {
		t.Fatalf("expected JP-01, got %+v", d)
	}
	// Switch selection dynamically
	eff, err := eng.Resolver().Select("PROXY", "DIRECT")
	if err != nil || eff != "DIRECT" {
		t.Fatalf("select failed: %v %s", err, eff)
	}
	if d := eng.Decide(core.ConnectionMeta{Host: "example.org", Port: 443}); d.Outbound.Name != "DIRECT" {
		t.Fatalf("expected DIRECT after selection, got %+v", d)
	}
}

func TestImportExportClashSurgeAndURI(t *testing.T) {
	clash := `
mixed-port: 7895
proxies:
  - { name: "HK-SS", type: ss, server: 192.0.2.1, port: 8388, cipher: aes-256-gcm, password: "pw1" }
  - name: "US-Trojan"
    type: trojan
    server: 192.0.2.2
    port: 443
    password: "pw2"
    sni: example.com
proxy-groups:
  - name: "PROXY"
    type: select
    proxies:
      - "HK-SS"
      - "US-Trojan"
      - "DIRECT"
rules:
  - DOMAIN-SUFFIX,github.com,PROXY
  - MATCH,DIRECT
`
	p, rep, err := ImportProfile("test", clash)
	if err != nil {
		t.Fatalf("import clash failed: %v", err)
	}
	if rep.Format != "clash" || rep.DialableCount != 2 || len(p.Rules) != 2 || p.General.MixedPort != 7895 {
		t.Fatalf("unexpected clash import: %+v rules=%d port=%d", rep, len(p.Rules), p.General.MixedPort)
	}

	surgeText := ExportSurge(p)
	p2, rep2, err := ImportProfile("surge-rt", surgeText)
	if err != nil || rep2.Format != "surge" || len(p2.Rules) != 2 {
		t.Fatalf("surge roundtrip failed: err=%v rep=%+v", err, rep2)
	}

	// Base64 URI subscription
	rawURIs := "ss://" + base64.StdEncoding.EncodeToString([]byte("chacha20-ietf-poly1305:pass123")) + "@192.0.2.5:8388#SG-Node\n" +
		"trojan://mytoken@192.0.2.6:443?sni=test.example#JP-Trojan\n"
	b64Sub := base64.StdEncoding.EncodeToString([]byte(rawURIs))
	p3, rep3, err := ImportProfile("sub", b64Sub)
	if err != nil || rep3.Format != "uri-subscription" || rep3.DialableCount != 2 {
		t.Fatalf("URI sub import failed: err=%v rep=%+v", err, rep3)
	}
	if len(p3.Groups) == 0 || p3.Groups[0].Selected != "SG-Node" {
		t.Fatalf("unexpected groups from URI sub: %+v", p3.Groups)
	}
}
