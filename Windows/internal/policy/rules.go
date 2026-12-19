package policy

import (
	"fmt"
	"net"
	"regexp"
	"strings"
	"sync"

	"leapin.dev/windows/internal/core"
)

// ParseRuleLine parses a single Clash or Surge rule line.
func ParseRuleLine(line string) (core.Rule, error) {
	raw := strings.TrimSpace(line)
	if raw == "" || strings.HasPrefix(raw, "#") || strings.HasPrefix(raw, "//") || strings.HasPrefix(raw, ";") {
		return core.Rule{}, fmt.Errorf("comment or empty")
	}
	cleaned := raw
	if strings.HasPrefix(cleaned, "- ") {
		cleaned = strings.TrimSpace(strings.TrimPrefix(cleaned, "- "))
	}
	cleaned = strings.Trim(cleaned, `"'`)
	parts := strings.Split(cleaned, ",")
	for i := range parts {
		parts[i] = strings.TrimSpace(parts[i])
	}
	if len(parts) < 2 {
		return core.Rule{}, fmt.Errorf("invalid rule line: %s", raw)
	}
	kind, ok := core.ParseRuleKind(parts[0])
	if !ok {
		return core.Rule{}, fmt.Errorf("unsupported rule kind: %s", parts[0])
	}
	if kind == core.RuleMatch {
		return core.Rule{
			Kind:   core.RuleMatch,
			Value:  "",
			Policy: parts[1],
			Raw:    raw,
		}, nil
	}
	if len(parts) < 3 {
		return core.Rule{}, fmt.Errorf("rule missing policy: %s", raw)
	}
	var modifiers []string
	if len(parts) > 3 {
		for _, m := range parts[3:] {
			if m != "" {
				modifiers = append(modifiers, strings.ToLower(m))
			}
		}
	}
	return core.Rule{
		Kind:      kind,
		Value:     parts[1],
		Policy:    parts[2],
		Modifiers: modifiers,
		Raw:       raw,
	}, nil
}

func ParseRules(text string) ([]core.Rule, []string) {
	var rules []core.Rule
	var errs []string
	for idx, line := range strings.Split(text, "\n") {
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") || strings.HasPrefix(trimmed, "//") || strings.HasPrefix(trimmed, ";") {
			continue
		}
		r, err := ParseRuleLine(trimmed)
		if err != nil {
			errs = append(errs, fmt.Sprintf("line %d: %v", idx+1, err))
			continue
		}
		rules = append(rules, r)
	}
	return rules, errs
}

// PolicyResolver resolves policy names through policy groups to concrete OutboundConfig.
type PolicyResolver struct {
	mu         sync.RWMutex
	outbounds  map[string]core.OutboundConfig
	groups     map[string]core.PolicyGroup
	selections map[string]string
	order      []string
}

func NewPolicyResolver(profile core.Profile) *PolicyResolver {
	r := &PolicyResolver{
		outbounds:  make(map[string]core.OutboundConfig, len(profile.Outbounds)+2),
		groups:     make(map[string]core.PolicyGroup, len(profile.Groups)),
		selections: make(map[string]string, len(profile.Selections)),
	}
	r.outbounds["DIRECT"] = core.DirectOutbound
	r.outbounds["REJECT"] = core.RejectOutbound
	for _, ob := range profile.Outbounds {
		if ob.Name != "" {
			r.outbounds[ob.Name] = ob
		}
	}
	for _, g := range profile.Groups {
		if g.Name != "" {
			r.groups[g.Name] = g
			r.order = append(r.order, g.Name)
		}
	}
	for k, v := range profile.Selections {
		r.selections[k] = v
	}
	return r
}

func (r *PolicyResolver) Select(groupName, member string) (string, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	g, ok := r.groups[groupName]
	if !ok {
		return "", fmt.Errorf("policy group %q not found", groupName)
	}
	found := false
	for _, m := range g.Proxies {
		if m == member {
			found = true
			break
		}
	}
	if !found {
		return "", fmt.Errorf("member %q not in group %q", member, groupName)
	}
	r.selections[groupName] = member
	ob, _ := r.resolveLocked(groupName, map[string]bool{})
	return ob.Name, nil
}

func (r *PolicyResolver) Resolve(policy string) (core.OutboundConfig, []string) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	return r.resolveLocked(policy, map[string]bool{})
}

func (r *PolicyResolver) resolveLocked(policy string, visited map[string]bool) (core.OutboundConfig, []string) {
	upper := strings.ToUpper(strings.TrimSpace(policy))
	if upper == "" || upper == "DIRECT" {
		return core.DirectOutbound, []string{"DIRECT"}
	}
	if upper == "REJECT" || upper == "REJECT-DROP" {
		return core.RejectOutbound, []string{"REJECT"}
	}
	if ob, ok := r.outbounds[policy]; ok {
		return ob, []string{ob.Name}
	}
	if visited[policy] {
		return core.DirectOutbound, []string{policy, "DIRECT(loop-fallback)"}
	}
	if g, ok := r.groups[policy]; ok {
		visited[policy] = true
		if g.Type == core.GroupReject {
			return core.RejectOutbound, []string{g.Name, "REJECT"}
		}
		chosen := r.selections[g.Name]
		if chosen == "" {
			chosen = g.Selected
		}
		if chosen == "" && len(g.Proxies) > 0 {
			chosen = g.Proxies[0]
		}
		if chosen == "" {
			return core.DirectOutbound, []string{g.Name, "DIRECT"}
		}
		ob, sub := r.resolveLocked(chosen, visited)
		return ob, append([]string{g.Name}, sub...)
	}
	return core.DirectOutbound, []string{policy, "DIRECT(fallback)"}
}

func (r *PolicyResolver) GroupSnapshots() []GroupSnapshot {
	r.mu.RLock()
	defer r.mu.RUnlock()
	out := make([]GroupSnapshot, 0, len(r.order))
	for _, name := range r.order {
		g := r.groups[name]
		sel := r.selections[name]
		if sel == "" {
			sel = g.Selected
		}
		if sel == "" && len(g.Proxies) > 0 {
			sel = g.Proxies[0]
		}
		ob, _ := r.resolveLocked(name, map[string]bool{})
		out = append(out, GroupSnapshot{
			Name:      g.Name,
			Type:      string(g.Type),
			Selected:  sel,
			Effective: ob.Name,
			Members:   append([]string(nil), g.Proxies...),
		})
	}
	return out
}

type GroupSnapshot struct {
	Name      string   `json:"name"`
	Type      string   `json:"type"`
	Selected  string   `json:"selected"`
	Effective string   `json:"effective"`
	Members   []string `json:"members"`
}

// GeoIPDatabase provides a compact built-in CN CIDR lookup table.
type GeoIPDatabase struct {
	cnNets []*net.IPNet
}

func NewGeoIPDatabase() *GeoIPDatabase {
	// Representative mainland China allocation blocks (APNIC/CNNIC/CT/CU/CMCC).
	cidrs := []string{
		"1.0.1.0/24", "1.0.2.0/23", "1.0.8.0/21", "1.0.32.0/19",
		"1.1.0.0/24", "1.1.2.0/23", "1.1.4.0/22", "1.1.8.0/21",
		"1.2.0.0/23", "1.2.4.0/24", "1.2.8.0/21", "1.4.0.0/23",
		"1.12.0.0/14", "1.24.0.0/13", "1.45.0.0/16", "1.48.0.0/15",
		"1.50.0.0/16", "1.56.0.0/13", "1.68.0.0/14", "1.80.0.0/13",
		"1.92.0.0/14", "1.116.0.0/14", "1.180.0.0/14", "1.188.0.0/14",
		"1.192.0.0/13", "1.202.0.0/15", "1.204.0.0/14",
		"14.0.0.0/10", "27.0.0.0/10", "36.0.0.0/10", "39.64.0.0/10",
		"42.0.0.0/10", "49.64.0.0/10", "58.14.0.0/15", "58.16.0.0/12",
		"58.32.0.0/11", "58.60.0.0/14", "58.66.0.0/15", "58.100.0.0/14",
		"58.128.0.0/11", "58.192.0.0/11", "58.240.0.0/12",
		"59.32.0.0/11", "59.64.0.0/11", "59.108.0.0/14", "59.172.0.0/14",
		"60.0.0.0/10", "61.48.0.0/13", "61.128.0.0/10", "61.232.0.0/13",
		"101.0.0.0/10", "106.0.0.0/10", "110.0.0.0/9", "111.0.0.0/10",
		"112.0.0.0/9", "113.0.0.0/9", "114.64.0.0/10", "114.112.0.0/12",
		"114.212.0.0/14", "114.220.0.0/14", "114.240.0.0/12",
		"115.0.0.0/9", "116.0.0.0/9", "117.0.0.0/9", "118.64.0.0/10",
		"118.112.0.0/12", "118.144.0.0/12", "118.176.0.0/12", "118.192.0.0/11",
		"119.0.0.0/9", "120.0.0.0/9", "121.0.0.0/10", "121.64.0.0/11",
		"121.192.0.0/10", "122.0.0.0/9", "123.0.0.0/9", "124.64.0.0/10",
		"124.112.0.0/12", "124.128.0.0/11", "124.160.0.0/12", "124.192.0.0/11",
		"125.32.0.0/11", "125.64.0.0/10", "139.128.0.0/10", "139.196.0.0/14",
		"140.205.0.0/16", "140.206.0.0/15", "140.240.0.0/12",
		"150.138.0.0/15", "153.0.0.0/10", "171.0.0.0/10", "175.0.0.0/10",
		"180.64.0.0/10", "180.128.0.0/10", "182.0.0.0/10", "183.0.0.0/9",
		"202.96.0.0/12", "202.112.0.0/12", "210.0.0.0/10", "211.64.0.0/10",
		"218.0.0.0/9", "219.128.0.0/10", "220.160.0.0/11", "220.192.0.0/10",
		"221.0.0.0/9", "222.0.0.0/9", "223.64.0.0/10", "223.192.0.0/10",
	}
	nets := make([]*net.IPNet, 0, len(cidrs))
	for _, c := range cidrs {
		if _, n, err := net.ParseCIDR(c); err == nil {
			nets = append(nets, n)
		}
	}
	return &GeoIPDatabase{cnNets: nets}
}

func (g *GeoIPDatabase) Country(ipStr string) string {
	ip := net.ParseIP(strings.TrimSpace(ipStr))
	if ip == nil {
		return ""
	}
	if ip.IsLoopback() || ip.IsPrivate() {
		return "LAN"
	}
	for _, n := range g.cnNets {
		if n.Contains(ip) {
			return "CN"
		}
	}
	return ""
}

type compiledRule struct {
	rule  core.Rule
	re    *regexp.Regexp
	cidr  *net.IPNet
	value string
}

// RuleEngine evaluates ConnectionMeta in profile order and resolves the final outbound.
type RuleEngine struct {
	rules    []compiledRule
	resolver *PolicyResolver
	geoIP    *GeoIPDatabase
	adBlock  *AdBlockEngine
	// Exact host rules injected dynamically by Home / Company Access features.
	overrideHosts map[string]string // lower(host) -> policy
}

func NewRuleEngine(profile core.Profile, adBlock *AdBlockEngine, geoIP *GeoIPDatabase) *RuleEngine {
	if geoIP == nil {
		geoIP = NewGeoIPDatabase()
	}
	resolver := NewPolicyResolver(profile)
	compiled := make([]compiledRule, 0, len(profile.Rules))
	for _, r := range profile.Rules {
		cr := compiledRule{
			rule:  r,
			value: strings.ToLower(strings.TrimSpace(r.Value)),
		}
		switch r.Kind {
		case core.RuleDomainRegex:
			if re, err := regexp.Compile(r.Value); err == nil {
				cr.re = re
			}
		case core.RuleIPCIDR, core.RuleIPCIDR6, core.RuleSrcIPCIDR:
			if _, n, err := net.ParseCIDR(strings.TrimSpace(r.Value)); err == nil {
				cr.cidr = n
			}
		}
		compiled = append(compiled, cr)
	}
	overrides := make(map[string]string)
	for _, h := range profile.Home {
		if h.Direct && h.Host != "" {
			overrides[strings.ToLower(strings.TrimSpace(h.Host))] = "DIRECT"
		}
	}
	for _, c := range profile.Companies {
		if !c.Enabled {
			continue
		}
		for _, res := range c.Resources {
			if res.Host == "" {
				continue
			}
			overrides[strings.ToLower(strings.TrimSpace(res.Host))] = "DIRECT"
		}
	}
	return &RuleEngine{
		rules:         compiled,
		resolver:      resolver,
		geoIP:         geoIP,
		adBlock:       adBlock,
		overrideHosts: overrides,
	}
}

func (e *RuleEngine) Resolver() *PolicyResolver { return e.resolver }
func (e *RuleEngine) RuleCount() int            { return len(e.rules) }

func (e *RuleEngine) Decide(meta core.ConnectionMeta) core.RouteDecision {
	host := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(meta.Host), "."))
	var trace []string

	// 1. AdBlock check (if enabled)
	if e.adBlock != nil && host != "" {
		if verdict := e.adBlock.Check(host, false); verdict.Blocked {
			trace = append(trace, fmt.Sprintf("adblock matched %s", verdict.Rule))
			return core.RouteDecision{
				Policy:       "REJECT",
				MatchedRule:  "ADBLOCK," + verdict.Rule,
				Outbound:     core.RejectOutbound,
				IsBlocked:    true,
				BlockedBy:    verdict.Rule,
				ChainSteps:   []string{"ADBLOCK", "REJECT"},
				ChainSummary: "ADBLOCK -> REJECT",
				Trace:        trace,
			}
		}
	}

	// 2. Home / Company exact-host override
	if pol, ok := e.overrideHosts[host]; ok {
		ob, steps := e.resolver.Resolve(pol)
		trace = append(trace, fmt.Sprintf("fuse-override %s -> %s", host, pol))
		return core.RouteDecision{
			Policy:       pol,
			MatchedRule:  "FUSE-HOST," + host + "," + pol,
			Outbound:     ob,
			IsBlocked:    ob.Type == core.OutboundReject,
			ChainSteps:   steps,
			ChainSummary: strings.Join(steps, " -> "),
			Trace:        trace,
		}
	}

	// 3. Evaluate rules in file order
	destIP := meta.DestinationIP
	if destIP == "" && net.ParseIP(host) != nil {
		destIP = host
	}

	for _, cr := range e.rules {
		matched := e.matchRule(cr, host, destIP, meta)
		if cr.rule.Negate {
			matched = !matched
		}
		if matched {
			raw := cr.rule.Raw
			if raw == "" {
				raw = fmt.Sprintf("%s,%s,%s", strings.ToUpper(string(cr.rule.Kind)), cr.rule.Value, cr.rule.Policy)
			}
			trace = append(trace, fmt.Sprintf("matched %s", raw))
			ob, steps := e.resolver.Resolve(cr.rule.Policy)
			trace = append(trace, fmt.Sprintf("resolved %s -> %s (%s)", cr.rule.Policy, ob.Name, ob.Type))
			return core.RouteDecision{
				Policy:       cr.rule.Policy,
				MatchedRule:  raw,
				Outbound:     ob,
				IsBlocked:    ob.Type == core.OutboundReject,
				ChainSteps:   steps,
				ChainSummary: strings.Join(steps, " -> "),
				Trace:        trace,
			}
		}
	}

	trace = append(trace, "no rule matched -> fallback DIRECT")
	return core.RouteDecision{
		Policy:       "DIRECT",
		MatchedRule:  "FALLBACK,DIRECT",
		Outbound:     core.DirectOutbound,
		IsBlocked:    false,
		ChainSteps:   []string{"DIRECT"},
		ChainSummary: "DIRECT",
		Trace:        trace,
	}
}

func (e *RuleEngine) matchRule(cr compiledRule, host, destIP string, meta core.ConnectionMeta) bool {
	switch cr.rule.Kind {
	case core.RuleDomain:
		return host == cr.value
	case core.RuleDomainSuffix:
		return host == cr.value || strings.HasSuffix(host, "."+cr.value)
	case core.RuleDomainKeyword:
		return cr.value != "" && strings.Contains(host, cr.value)
	case core.RuleDomainRegex:
		return cr.re != nil && cr.re.MatchString(host)
	case core.RuleIPCIDR, core.RuleIPCIDR6:
		if cr.cidr == nil || destIP == "" {
			return false
		}
		ip := net.ParseIP(destIP)
		return ip != nil && cr.cidr.Contains(ip)
	case core.RuleSrcIPCIDR:
		if cr.cidr == nil || meta.SourceIP == "" {
			return false
		}
		ip := net.ParseIP(meta.SourceIP)
		return ip != nil && cr.cidr.Contains(ip)
	case core.RuleProcessName:
		return meta.SourceApp != "" && strings.EqualFold(meta.SourceApp, cr.rule.Value)
	case core.RuleGeoIP:
		if destIP == "" {
			return false
		}
		return strings.EqualFold(e.geoIP.Country(destIP), cr.rule.Value)
	case core.RuleMatch:
		return true
	default:
		return false
	}
}
