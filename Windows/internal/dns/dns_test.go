package dns

import (
	"context"
	"net"
	"testing"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/policy"
)

func TestFakeIPPoolRoundTrip(t *testing.T) {
	pool := NewFakeIPPool("198.18.0.0/15")
	ip1 := pool.IPForHost("api.example.com")
	ip2 := pool.IPForHost("api.example.com")
	if ip1 != ip2 {
		t.Fatalf("expected stable fake IP, got %s vs %s", ip1, ip2)
	}
	host, ok := pool.HostForIP(ip1)
	if !ok || host != "api.example.com" {
		t.Fatalf("reverse lookup failed: %q %v", host, ok)
	}
}

func TestDNSWireAndAdBlockNXDOMAIN(t *testing.T) {
	ab := policy.NewAdBlockEngine(true, true, nil, nil)
	res := NewResolver(core.DNSConfig{
		Mode:  core.DNSSystem,
		Hosts: map[string]string{"local.leapin": "127.0.0.1"},
	}, ab)

	tr := res.Trace(context.Background(), "local.leapin")
	if tr.Source != "hosts" || len(tr.Resolved) != 1 || tr.Resolved[0] != "127.0.0.1" {
		t.Fatalf("hosts trace failed: %+v", tr)
	}

	adTr := res.Trace(context.Background(), "doubleclick.net")
	if !adTr.Blocked || adTr.Source != "adblock" {
		t.Fatalf("expected adblock trace, got %+v", adTr)
	}

	q, err := buildDNSQuery("local.leapin", 1)
	if err != nil {
		t.Fatalf("buildDNSQuery: %v", err)
	}
	name, qtype, qend, err := parseDNSQuestion(q)
	if err != nil || name != "local.leapin" || qtype != 1 {
		t.Fatalf("parseDNSQuestion: %q %d %v", name, qtype, err)
	}
	resp := buildDNSResponse(q, qend, 0, []net.IP{net.ParseIP("127.0.0.1").To4()})
	ips, _, err := parseDNSAnswerIPs(resp)
	if err != nil || len(ips) != 1 || ips[0] != "127.0.0.1" {
		t.Fatalf("parseDNSAnswerIPs: %v %v", ips, err)
	}
}
