package runtime

import (
	"context"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/dns"
	"leapin.dev/windows/internal/netx"
	"leapin.dev/windows/internal/policy"
	"leapin.dev/windows/internal/sysproxy"
)

// NodeObservation caches the latest latency check result for an outbound node.
type NodeObservation struct {
	LatencyMs           *int     `json:"latencyMs,omitempty"`
	CheckedAtMs         *float64 `json:"checkedAtMs,omitempty"`
	LastError           string   `json:"lastError,omitempty"`
	ConsecutiveFailures int      `json:"consecutiveFailures"`
}

// ExternalToolStatus reports whether a third-party companion binary (mihomo, mitmdump, cloudflared) exists.
type ExternalToolStatus struct {
	Name    string `json:"name"`
	Found   bool   `json:"found"`
	Path    string `json:"path,omitempty"`
	Version string `json:"version,omitempty"`
	Site    string `json:"site"`
	License string `json:"license"`
}

// Engine coordinates profile persistence, rule evaluation, adblock, DNS, proxies, capture, and system proxy.
type Engine struct {
	mu sync.RWMutex

	root        string
	profilePath string
	profile     core.Profile
	identity    *core.DeviceIdentity

	adBlock  *policy.AdBlockEngine
	router   *policy.RuleEngine
	geoIP    *policy.GeoIPDatabase
	resolver *dns.Resolver
	fakeIP   *dns.FakeIPPool
	dnsSrv   *dns.Server
	dialer   *netx.OutboundDialer
	flows    *netx.FlowTracker
	capture  *netx.CaptureStore

	mixedProxy *netx.ProxyServer
	httpProxy  *netx.ProxyServer
	socksProxy *netx.ProxyServer

	startedAt     time.Time
	running       bool
	sysProxyOwned bool
	controlPort   int

	nodeObsMu sync.RWMutex
	nodeObs   map[string]NodeObservation
}

func NewEngine(root string) (*Engine, error) {
	if root == "" {
		root = core.ProfileRoot()
	}
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, err
	}
	id, err := core.LoadOrCreateDeviceIdentity(root)
	if err != nil {
		return nil, err
	}
	profilePath := filepath.Join(root, "profile.json")
	prof := core.DefaultProfile()
	if raw, err := os.ReadFile(profilePath); err == nil {
		var loaded core.Profile
		if json.Unmarshal(raw, &loaded) == nil && loaded.General.MixedPort > 0 {
			prof = loaded
		}
	} else {
		_ = writeProfileFile(profilePath, prof)
	}

	geo := policy.NewGeoIPDatabase()
	ab := policy.NewAdBlockEngine(prof.AdBlock.Enabled, prof.AdBlock.UseBuiltinList, prof.AdBlock.CustomRules, prof.AdBlock.AllowList)
	router := policy.NewRuleEngine(prof, ab, geo)
	resolver := dns.NewResolver(prof.DNS, ab)
	var fakePool *dns.FakeIPPool
	if prof.DNS.FakeIP {
		fakePool = dns.NewFakeIPPool(prof.DNS.FakeRange)
	}
	dialer := netx.NewOutboundDialer(resolver)
	flows := netx.NewFlowTracker(500)
	capture := netx.NewCaptureStore(300)
	capture.SetEnabled(prof.General.EnableCapture)

	return &Engine{
		root:        root,
		profilePath: profilePath,
		profile:     prof,
		identity:    id,
		adBlock:     ab,
		router:      router,
		geoIP:       geo,
		resolver:    resolver,
		fakeIP:      fakePool,
		dialer:      dialer,
		flows:       flows,
		capture:     capture,
		nodeObs:     make(map[string]NodeObservation),
	}, nil
}

func writeProfileFile(path string, p core.Profile) error {
	p.UpdatedAt = time.Now().UnixMilli()
	data, err := json.MarshalIndent(p, "", "  ")
	if err != nil {
		return err
	}
	tmp := path + ".tmp"
	if err := os.WriteFile(tmp, data, 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

func (e *Engine) Root() string                   { return e.root }
func (e *Engine) Identity() *core.DeviceIdentity { return e.identity }
func (e *Engine) Flows() *netx.FlowTracker       { return e.flows }
func (e *Engine) Capture() *netx.CaptureStore    { return e.capture }

func (e *Engine) SetControlPort(port int) {
	e.mu.Lock()
	e.controlPort = port
	e.mu.Unlock()
}

func (e *Engine) Profile() core.Profile {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.profile
}

func (e *Engine) Start() error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.running {
		return nil
	}
	return e.startLocked()
}

func (e *Engine) startLocked() error {
	p := e.profile
	e.mixedProxy = netx.NewProxyServer(netx.ProxyOptions{
		Port:         p.General.MixedPort,
		AllowLAN:     p.General.AllowLAN,
		EnableHTTP:   true,
		EnableSOCKS5: true,
	}, e.router, e.dialer, e.flows, e.capture)
	if err := e.mixedProxy.Start(); err != nil {
		return fmt.Errorf("mixed proxy on %d: %w", p.General.MixedPort, err)
	}

	if p.General.HTTPPort > 0 && p.General.HTTPPort != p.General.MixedPort {
		e.httpProxy = netx.NewProxyServer(netx.ProxyOptions{
			Port:         p.General.HTTPPort,
			AllowLAN:     p.General.AllowLAN,
			EnableHTTP:   true,
			EnableSOCKS5: false,
		}, e.router, e.dialer, e.flows, e.capture)
		if err := e.httpProxy.Start(); err != nil {
			core.Log.Warn("runtime", "dedicated HTTP proxy port %d unavailable: %v", p.General.HTTPPort, err)
			e.httpProxy = nil
		}
	}

	if p.General.SOCKSPort > 0 && p.General.SOCKSPort != p.General.MixedPort && p.General.SOCKSPort != p.General.HTTPPort {
		e.socksProxy = netx.NewProxyServer(netx.ProxyOptions{
			Port:         p.General.SOCKSPort,
			AllowLAN:     p.General.AllowLAN,
			EnableHTTP:   false,
			EnableSOCKS5: true,
		}, e.router, e.dialer, e.flows, e.capture)
		if err := e.socksProxy.Start(); err != nil {
			core.Log.Warn("runtime", "dedicated SOCKS5 proxy port %d unavailable: %v", p.General.SOCKSPort, err)
			e.socksProxy = nil
		}
	}

	if p.DNS.ListenPort > 0 {
		e.dnsSrv = dns.NewServer(p.DNS.ListenPort, e.resolver, e.fakeIP)
		if err := e.dnsSrv.Start(); err != nil {
			core.Log.Warn("runtime", "local DNS server port %d unavailable: %v", p.DNS.ListenPort, err)
			e.dnsSrv = nil
		}
	}

	e.startedAt = time.Now()
	e.running = true
	core.Log.Info("runtime", "engine started (mixed=%d http=%d socks=%d rules=%d adblock=%d)",
		e.mixedPortLocked(), e.httpPortLocked(), e.socksPortLocked(), e.router.RuleCount(), e.adBlock.RuleCount())
	return nil
}

func (e *Engine) Stop() {
	e.mu.Lock()
	defer e.mu.Unlock()
	e.stopLocked(true)
}

func (e *Engine) stopLocked(clearSystemProxy bool) {
	if clearSystemProxy && e.sysProxyOwned {
		if err := sysproxy.Disable(); err != nil {
			core.Log.Warn("sysproxy", "failed to disable system proxy on stop: %v", err)
		}
		e.sysProxyOwned = false
	}
	if e.mixedProxy != nil {
		e.mixedProxy.Stop()
		e.mixedProxy = nil
	}
	if e.httpProxy != nil {
		e.httpProxy.Stop()
		e.httpProxy = nil
	}
	if e.socksProxy != nil {
		e.socksProxy.Stop()
		e.socksProxy = nil
	}
	if e.dnsSrv != nil {
		e.dnsSrv.Stop()
		e.dnsSrv = nil
	}
	e.running = false
}

func (e *Engine) IsRunning() bool {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.running
}

func (e *Engine) mixedPortLocked() int {
	if e.mixedProxy != nil && e.mixedProxy.Port() > 0 {
		return e.mixedProxy.Port()
	}
	return int(e.profile.General.MixedPort)
}

func (e *Engine) httpPortLocked() int {
	if e.httpProxy != nil && e.httpProxy.Port() > 0 {
		return e.httpProxy.Port()
	}
	return int(e.profile.General.HTTPPort)
}

func (e *Engine) socksPortLocked() int {
	if e.socksProxy != nil && e.socksProxy.Port() > 0 {
		return e.socksProxy.Port()
	}
	return int(e.profile.General.SOCKSPort)
}

func (e *Engine) MixedPort() int {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.mixedPortLocked()
}

func (e *Engine) SetSystemProxy(enable bool) error {
	e.mu.Lock()
	defer e.mu.Unlock()
	if enable {
		if !e.running {
			if err := e.startLocked(); err != nil {
				return err
			}
		}
		port := uint16(e.mixedPortLocked())
		if err := sysproxy.Enable("127.0.0.1", port, e.profile.General.BypassDomains); err != nil {
			return err
		}
		e.sysProxyOwned = true
		core.Log.Info("sysproxy", "enabled Windows system proxy -> 127.0.0.1:%d", port)
		return nil
	}
	if err := sysproxy.Disable(); err != nil {
		return err
	}
	e.sysProxyOwned = false
	core.Log.Info("sysproxy", "disabled Windows system proxy")
	return nil
}

func (e *Engine) SystemProxyActive() bool {
	return sysproxy.GetStatus().Enabled
}

// ReloadResult matches ControlContract ControlReloadResult.
type ReloadResult struct {
	Restarted bool     `json:"restarted"`
	Applied   []string `json:"applied"`
	Skipped   []string `json:"skipped"`
	RuleCount int      `json:"ruleCount"`
	ElapsedMs float64  `json:"elapsedMs"`
}

func (e *Engine) Reload() (ReloadResult, error) {
	start := time.Now()
	e.mu.Lock()
	defer e.mu.Unlock()

	if raw, err := os.ReadFile(e.profilePath); err == nil {
		var loaded core.Profile
		if json.Unmarshal(raw, &loaded) == nil && loaded.General.MixedPort > 0 {
			e.profile = loaded
		}
	}
	return e.applyProfileLocked(start, false)
}

func (e *Engine) UpdateProfile(updated core.Profile) (ReloadResult, error) {
	start := time.Now()
	e.mu.Lock()
	defer e.mu.Unlock()

	needRestart := updated.General.MixedPort != e.profile.General.MixedPort ||
		updated.General.HTTPPort != e.profile.General.HTTPPort ||
		updated.General.SOCKSPort != e.profile.General.SOCKSPort ||
		updated.General.AllowLAN != e.profile.General.AllowLAN ||
		updated.DNS.ListenPort != e.profile.DNS.ListenPort

	e.profile = updated
	if err := writeProfileFile(e.profilePath, e.profile); err != nil {
		return ReloadResult{}, err
	}
	return e.applyProfileLocked(start, needRestart)
}

func (e *Engine) applyProfileLocked(start time.Time, restartListeners bool) (ReloadResult, error) {
	p := e.profile
	e.adBlock = policy.NewAdBlockEngine(p.AdBlock.Enabled, p.AdBlock.UseBuiltinList, p.AdBlock.CustomRules, p.AdBlock.AllowList)
	e.router = policy.NewRuleEngine(p, e.adBlock, e.geoIP)
	e.resolver.Update(p.DNS, e.adBlock)
	if p.DNS.FakeIP {
		e.fakeIP = dns.NewFakeIPPool(p.DNS.FakeRange)
	} else {
		e.fakeIP = nil
	}
	e.capture.SetEnabled(p.General.EnableCapture)

	applied := []string{"rules", "policies", "adblock", "dns"}
	restarted := false
	if restartListeners && e.running {
		wasSys := e.sysProxyOwned
		e.stopLocked(false)
		if err := e.startLocked(); err != nil {
			return ReloadResult{}, err
		}
		if wasSys {
			_ = sysproxy.Enable("127.0.0.1", uint16(e.mixedPortLocked()), p.General.BypassDomains)
			e.sysProxyOwned = true
		}
		restarted = true
		applied = append(applied, "listeners")
	} else {
		if e.mixedProxy != nil {
			e.mixedProxy.SetRouter(e.router)
		}
		if e.httpProxy != nil {
			e.httpProxy.SetRouter(e.router)
		}
		if e.socksProxy != nil {
			e.socksProxy.SetRouter(e.router)
		}
	}

	return ReloadResult{
		Restarted: restarted,
		Applied:   applied,
		Skipped:   []string{},
		RuleCount: e.router.RuleCount(),
		ElapsedMs: float64(time.Since(start).Microseconds()) / 1000.0,
	}, nil
}

func (e *Engine) SelectPolicy(group, outbound string) (effective string, err error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	eff, err := e.router.Resolver().Select(group, outbound)
	if err != nil {
		return "", err
	}
	if e.profile.Selections == nil {
		e.profile.Selections = make(map[string]string)
	}
	e.profile.Selections[group] = outbound
	for i := range e.profile.Groups {
		if e.profile.Groups[i].Name == group {
			e.profile.Groups[i].Selected = outbound
		}
	}
	_ = writeProfileFile(e.profilePath, e.profile)
	core.Log.Info("policy", "selected %s -> %s (effective: %s)", group, outbound, eff)
	return eff, nil
}

func (e *Engine) Policies() []policy.GroupSnapshot {
	e.mu.RLock()
	router := e.router
	e.mu.RUnlock()
	return router.Resolver().GroupSnapshots()
}

func (e *Engine) Explain(host string, port uint16) core.RouteDecision {
	e.mu.RLock()
	router := e.router
	e.mu.RUnlock()
	return router.Decide(core.ConnectionMeta{Host: host, Port: port, Network: "tcp"})
}

func (e *Engine) CheckAdBlock(domain string) policy.BlockVerdict {
	e.mu.RLock()
	ab := e.adBlock
	e.mu.RUnlock()
	return ab.Check(domain, false)
}

func (e *Engine) DNSTrace(ctx context.Context, host string) dns.TraceResult {
	e.mu.RLock()
	res := e.resolver
	e.mu.RUnlock()
	return res.Trace(ctx, host)
}

func (e *Engine) HTTPProbe(ctx context.Context, targetURL string, timeoutMs int) netx.HTTPProbeResult {
	port := uint16(0)
	if e.IsRunning() {
		port = uint16(e.MixedPort())
	}
	return netx.ProbeHTTP(ctx, targetURL, timeoutMs, port)
}

func (e *Engine) StatusSnapshot() map[string]any {
	e.mu.RLock()
	defer e.mu.RUnlock()
	state := "stopped"
	uptime := 0.0
	if e.running {
		state = "running"
		uptime = time.Since(e.startedAt).Seconds()
	}
	bIn, bOut, blocked, proxied, direct := e.flows.Totals()
	return map[string]any{
		"engineState":       state,
		"mixedPort":         e.mixedPortLocked(),
		"httpPort":          e.httpPortLocked(),
		"socksPort":         e.socksPortLocked(),
		"controlPort":       e.controlPort,
		"dnsPort":           int(e.profile.DNS.ListenPort),
		"ruleCount":         e.router.RuleCount(),
		"adblockRuleCount":  e.adBlock.RuleCount(),
		"adblockEnabled":    e.adBlock.Enabled(),
		"activeConnections": e.flows.ActiveCount(),
		"systemProxyActive": sysproxy.GetStatus().Enabled,
		"uptimeSeconds":     uptime,
		"version":           core.Version,
		"platform":          "windows",
		"bytesIn":           bIn,
		"bytesOut":          bOut,
		"blockedTotal":      blocked,
		"proxiedTotal":      proxied,
		"directTotal":       direct,
		"activeScene":       e.profile.General.ActiveScene,
	}
}

type NodeInfo struct {
	Name                string   `json:"name"`
	Type                string   `json:"type"`
	Server              string   `json:"server"`
	Port                int      `json:"port"`
	Dialable            bool     `json:"dialable"`
	Groups              []string `json:"groups"`
	LatencyMs           *int     `json:"latencyMs,omitempty"`
	CheckedAtMs         *float64 `json:"checkedAtMs,omitempty"`
	LastError           string   `json:"lastError,omitempty"`
	ConsecutiveFailures int      `json:"consecutiveFailures"`
}

func (e *Engine) Nodes() []NodeInfo {
	e.mu.RLock()
	prof := e.profile
	e.mu.RUnlock()

	memberOf := make(map[string][]string)
	for _, g := range prof.Groups {
		for _, m := range g.Proxies {
			memberOf[m] = append(memberOf[m], g.Name)
		}
	}
	e.nodeObsMu.RLock()
	defer e.nodeObsMu.RUnlock()

	out := make([]NodeInfo, 0, len(prof.Outbounds))
	for _, ob := range prof.Outbounds {
		t := ob.RawType
		if t == "" {
			t = string(ob.Type)
		}
		obs := e.nodeObs[ob.Name]
		groups := memberOf[ob.Name]
		if groups == nil {
			groups = []string{}
		}
		out = append(out, NodeInfo{
			Name:                ob.Name,
			Type:                t,
			Server:              ob.Host,
			Port:                int(ob.Port),
			Dialable:            ob.Type.IsDialable() && ob.Type != core.OutboundDirect && ob.Type != core.OutboundReject,
			Groups:              groups,
			LatencyMs:           obs.LatencyMs,
			CheckedAtMs:         obs.CheckedAtMs,
			LastError:           obs.LastError,
			ConsecutiveFailures: obs.ConsecutiveFailures,
		})
	}
	return out
}

type NodeTestResult struct {
	Name        string  `json:"name"`
	LatencyMs   *int    `json:"latencyMs,omitempty"`
	Error       string  `json:"error,omitempty"`
	CheckedAtMs float64 `json:"checkedAtMs"`
}

func (e *Engine) TestNodes(ctx context.Context, names []string) []NodeTestResult {
	e.mu.RLock()
	prof := e.profile
	dialer := e.dialer
	e.mu.RUnlock()

	filter := make(map[string]bool, len(names))
	for _, n := range names {
		filter[n] = true
	}

	var targets []core.OutboundConfig
	for _, ob := range prof.Outbounds {
		if !ob.Type.IsDialable() || ob.Type == core.OutboundDirect || ob.Type == core.OutboundReject {
			continue
		}
		if len(filter) > 0 && !filter[ob.Name] {
			continue
		}
		targets = append(targets, ob)
	}

	results := make([]NodeTestResult, len(targets))
	var wg sync.WaitGroup
	for i, ob := range targets {
		wg.Add(1)
		go func(idx int, cfg core.OutboundConfig) {
			defer wg.Done()
			ms, err := dialer.TestNodeLatency(ctx, cfg)
			now := float64(time.Now().UnixMilli())
			res := NodeTestResult{Name: cfg.Name, CheckedAtMs: now}
			obs := NodeObservation{CheckedAtMs: &now}
			if err != nil {
				res.Error = err.Error()
				obs.LastError = err.Error()
				e.nodeObsMu.Lock()
				obs.ConsecutiveFailures = e.nodeObs[cfg.Name].ConsecutiveFailures + 1
				e.nodeObs[cfg.Name] = obs
				e.nodeObsMu.Unlock()
			} else {
				res.LatencyMs = &ms
				obs.LatencyMs = &ms
				e.nodeObsMu.Lock()
				e.nodeObs[cfg.Name] = obs
				e.nodeObsMu.Unlock()
			}
			results[idx] = res
		}(i, ob)
	}
	wg.Wait()
	return results
}

func (e *Engine) ImportContent(name, content string, apply bool) (policy.ImportReport, error) {
	prof, rep, err := policy.ImportProfile(name, content)
	if err != nil {
		return rep, err
	}
	if apply {
		cur := e.Profile()
		// Preserve local ports, home/company resources, and bookmarks.
		prof.General.ControlPort = cur.General.ControlPort
		prof.General.AllowControlLAN = cur.General.AllowControlLAN
		prof.General.BypassDomains = cur.General.BypassDomains
		prof.Home = cur.Home
		prof.Companies = cur.Companies
		prof.Bookmarks = cur.Bookmarks
		if prof.General.MixedPort == 0 {
			prof.General.MixedPort = cur.General.MixedPort
		}
		if _, err := e.UpdateProfile(prof); err != nil {
			return rep, err
		}
	}
	return rep, nil
}

// DiscoverTools locates optional external binaries (mihomo, mitmdump, cloudflared) on PATH.
func (e *Engine) DiscoverTools() []ExternalToolStatus {
	specs := []struct {
		name    string
		bins    []string
		site    string
		license string
		verArg  string
	}{
		{"Mihomo", []string{"mihomo", "mihomo.exe", "clash-meta"}, "https://github.com/MetaCubeX/mihomo", "GPL-3.0", "-v"},
		{"mitmproxy (mitmdump)", []string{"mitmdump", "mitmdump.exe"}, "https://mitmproxy.org", "MIT", "--version"},
		{"cloudflared", []string{"cloudflared", "cloudflared.exe"}, "https://github.com/cloudflare/cloudflared", "Apache-2.0", "--version"},
	}
	out := make([]ExternalToolStatus, 0, len(specs))
	for _, s := range specs {
		st := ExternalToolStatus{Name: s.name, Site: s.site, License: s.license}
		for _, bin := range s.bins {
			if p, err := exec.LookPath(bin); err == nil {
				st.Found = true
				st.Path = p
				ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
				if b, err := exec.CommandContext(ctx, p, s.verArg).CombinedOutput(); err == nil {
					line := strings.TrimSpace(strings.SplitN(string(b), "\n", 2)[0])
					st.Version = line
				}
				cancel()
				break
			}
		}
		out = append(out, st)
	}
	return out
}

// LocalLANIPs returns non-loopback IPv4 addresses for phone pairing hints.
func LocalLANIPs() []string {
	var ips []string
	ifaces, err := net.Interfaces()
	if err != nil {
		return ips
	}
	for _, ifc := range ifaces {
		if ifc.Flags&net.FlagUp == 0 || ifc.Flags&net.FlagLoopback != 0 {
			continue
		}
		addrs, _ := ifc.Addrs()
		for _, a := range addrs {
			if ipn, ok := a.(*net.IPNet); ok {
				if v4 := ipn.IP.To4(); v4 != nil && !v4.IsLoopback() {
					ips = append(ips, v4.String())
				}
			}
		}
	}
	return ips
}
