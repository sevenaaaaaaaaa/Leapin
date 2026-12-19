package policy

import (
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"time"

	"leapin.dev/windows/internal/core"
)

// ImportReport summarises what was parsed from a Clash YAML, Surge INI, JSON, or URI subscription.
type ImportReport struct {
	Format           string   `json:"format"`
	Outbounds        int      `json:"outbounds"`
	DialableCount    int      `json:"dialableCount"`
	UnsupportedCount int      `json:"unsupportedCount"`
	Groups           int      `json:"groups"`
	Rules            int      `json:"rules"`
	Warnings         []string `json:"warnings,omitempty"`
}

// ImportProfile parses Clash YAML, Surge INI, Leapin JSON, or base64/plain proxy URI subscriptions.
func ImportProfile(name, content string) (core.Profile, ImportReport, error) {
	trimmed := strings.TrimSpace(content)
	if trimmed == "" {
		return core.Profile{}, ImportReport{}, fmt.Errorf("empty configuration content")
	}

	// 1. Leapin JSON
	if strings.HasPrefix(trimmed, "{") {
		var p core.Profile
		if err := json.Unmarshal([]byte(trimmed), &p); err == nil && (len(p.Outbounds) > 0 || len(p.Rules) > 0 || p.General.MixedPort > 0) {
			if p.Name == "" {
				p.Name = name
			}
			p.UpdatedAt = time.Now().UnixMilli()
			return p, summarizeImport("json", p, nil), nil
		}
	}

	// 2. Surge INI
	if strings.Contains(trimmed, "[Proxy]") || strings.Contains(trimmed, "[Rule]") || strings.Contains(trimmed, "[General]") {
		p, warns := parseSurge(name, trimmed)
		return p, summarizeImport("surge", p, warns), nil
	}

	// 3. Clash YAML
	if strings.Contains(trimmed, "proxies:") || strings.Contains(trimmed, "proxy-groups:") || strings.Contains(trimmed, "rules:") {
		p, warns := parseClashYAML(name, trimmed)
		return p, summarizeImport("clash", p, warns), nil
	}

	// 4. Plain or Base64 URI list (ss://, trojan://, http://, socks5://)
	decoded := trimmed
	if !strings.Contains(trimmed, "://") {
		if raw, err := decodeBase64Flexible(trimmed); err == nil && strings.Contains(string(raw), "://") {
			decoded = string(raw)
		}
	}
	if strings.Contains(decoded, "://") {
		p, warns := parseURIList(name, decoded)
		if len(p.Outbounds) > 2 {
			return p, summarizeImport("uri-subscription", p, warns), nil
		}
	}

	return core.Profile{}, ImportReport{}, fmt.Errorf("unrecognized configuration format (supported: Clash YAML, Surge INI, JSON, or ss/trojan/http/socks5 URI list)")
}

func summarizeImport(format string, p core.Profile, warnings []string) ImportReport {
	dialable := 0
	unsupported := 0
	for _, ob := range p.Outbounds {
		if ob.Type == core.OutboundDirect || ob.Type == core.OutboundReject {
			continue
		}
		if ob.Type.IsDialable() {
			dialable++
		} else {
			unsupported++
		}
	}
	return ImportReport{
		Format:           format,
		Outbounds:        len(p.Outbounds),
		DialableCount:    dialable,
		UnsupportedCount: unsupported,
		Groups:           len(p.Groups),
		Rules:            len(p.Rules),
		Warnings:         warnings,
	}
}

func decodeBase64Flexible(s string) ([]byte, error) {
	s = strings.Map(func(r rune) rune {
		if r == '\r' || r == '\n' || r == ' ' || r == '\t' {
			return -1
		}
		return r
	}, s)
	if m := len(s) % 4; m != 0 {
		s += strings.Repeat("=", 4-m)
	}
	if b, err := base64.StdEncoding.DecodeString(s); err == nil {
		return b, nil
	}
	return base64.URLEncoding.DecodeString(s)
}

func parseURIList(name, text string) (core.Profile, []string) {
	p := core.DefaultProfile()
	if name != "" {
		p.Name = name
	}
	var warns []string
	var nodeNames []string
	idx := 0
	for _, line := range strings.Split(text, "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		ob, err := parseProxyURI(line, idx+1)
		if err != nil {
			warns = append(warns, err.Error())
			continue
		}
		idx++
		p.Outbounds = append(p.Outbounds, ob)
		nodeNames = append(nodeNames, ob.Name)
	}
	if len(nodeNames) > 0 {
		p.Groups = []core.PolicyGroup{
			{
				Name:     "PROXY",
				Type:     core.GroupSelect,
				Proxies:  append(nodeNames, "DIRECT"),
				Selected: nodeNames[0],
			},
		}
		p.Selections = map[string]string{"PROXY": nodeNames[0]}
	}
	p.UpdatedAt = time.Now().UnixMilli()
	return p, warns
}

func parseProxyURI(uri string, idx int) (core.OutboundConfig, error) {
	switch {
	case strings.HasPrefix(uri, "ss://"):
		return parseSSURI(uri, idx)
	case strings.HasPrefix(uri, "trojan://"):
		u, err := url.Parse(uri)
		if err != nil {
			return core.OutboundConfig{}, err
		}
		port, _ := strconv.Atoi(u.Port())
		if port == 0 {
			port = 443
		}
		name := u.Fragment
		if unesc, err := url.QueryUnescape(name); err == nil && unesc != "" {
			name = unesc
		}
		if name == "" {
			name = fmt.Sprintf("Trojan-%d", idx)
		}
		sni := u.Query().Get("sni")
		if sni == "" {
			sni = u.Query().Get("peer")
		}
		skip := u.Query().Get("allowInsecure") == "1" || u.Query().Get("skip-cert-verify") == "true"
		return core.OutboundConfig{
			Name:           name,
			Type:           core.OutboundTrojan,
			RawType:        "trojan",
			Host:           u.Hostname(),
			Port:           uint16(port),
			Password:       u.User.Username(),
			TLS:            true,
			SNI:            sni,
			SkipCertVerify: skip,
		}, nil
	case strings.HasPrefix(uri, "http://"), strings.HasPrefix(uri, "https://"), strings.HasPrefix(uri, "socks5://"):
		u, err := url.Parse(uri)
		if err != nil {
			return core.OutboundConfig{}, err
		}
		t := core.OutboundHTTP
		if u.Scheme == "socks5" {
			t = core.OutboundSOCKS5
		}
		port, _ := strconv.Atoi(u.Port())
		if port == 0 {
			if u.Scheme == "https" {
				port = 443
			} else if t == core.OutboundSOCKS5 {
				port = 1080
			} else {
				port = 80
			}
		}
		name := u.Fragment
		if name == "" {
			name = fmt.Sprintf("%s-%d", strings.ToUpper(u.Scheme), idx)
		}
		pw, _ := u.User.Password()
		return core.OutboundConfig{
			Name:     name,
			Type:     t,
			RawType:  u.Scheme,
			Host:     u.Hostname(),
			Port:     uint16(port),
			Username: u.User.Username(),
			Password: pw,
			TLS:      u.Scheme == "https",
		}, nil
	default:
		return core.OutboundConfig{}, fmt.Errorf("unsupported URI scheme: %s", strings.SplitN(uri, "://", 2)[0])
	}
}

func parseSSURI(uri string, idx int) (core.OutboundConfig, error) {
	rest := strings.TrimPrefix(uri, "ss://")
	name := ""
	if hash := strings.IndexByte(rest, '#'); hash >= 0 {
		rawName := rest[hash+1:]
		rest = rest[:hash]
		if unesc, err := url.QueryUnescape(rawName); err == nil {
			name = unesc
		} else {
			name = rawName
		}
	}
	if q := strings.IndexByte(rest, '?'); q >= 0 {
		rest = rest[:q]
	}
	var method, password, host string
	var port int
	if at := strings.LastIndexByte(rest, '@'); at >= 0 {
		userInfo := rest[:at]
		hostPort := rest[at+1:]
		if !strings.Contains(userInfo, ":") {
			if dec, err := decodeBase64Flexible(userInfo); err == nil {
				userInfo = string(dec)
			}
		}
		mp := strings.SplitN(userInfo, ":", 2)
		if len(mp) != 2 {
			return core.OutboundConfig{}, fmt.Errorf("invalid ss userinfo")
		}
		method, password = mp[0], mp[1]
		u, err := url.Parse("ss://" + hostPort)
		if err != nil {
			return core.OutboundConfig{}, err
		}
		host = u.Hostname()
		port, _ = strconv.Atoi(u.Port())
	} else {
		dec, err := decodeBase64Flexible(rest)
		if err != nil {
			return core.OutboundConfig{}, err
		}
		s := string(dec)
		at := strings.LastIndexByte(s, '@')
		if at < 0 {
			return core.OutboundConfig{}, fmt.Errorf("invalid legacy ss URI")
		}
		mp := strings.SplitN(s[:at], ":", 2)
		if len(mp) != 2 {
			return core.OutboundConfig{}, fmt.Errorf("invalid legacy ss cipher")
		}
		method, password = mp[0], mp[1]
		u, err := url.Parse("ss://" + s[at+1:])
		if err != nil {
			return core.OutboundConfig{}, err
		}
		host = u.Hostname()
		port, _ = strconv.Atoi(u.Port())
	}
	if host == "" || port <= 0 {
		return core.OutboundConfig{}, fmt.Errorf("ss URI missing host or port")
	}
	if name == "" {
		name = fmt.Sprintf("SS-%d", idx)
	}
	return core.OutboundConfig{
		Name:     name,
		Type:     core.OutboundShadowsocks,
		RawType:  "ss",
		Host:     host,
		Port:     uint16(port),
		Cipher:   method,
		Password: password,
	}, nil
}

// parseSurge parses a Surge INI profile.
func parseSurge(name, text string) (core.Profile, []string) {
	p := core.DefaultProfile()
	if name != "" {
		p.Name = name
	}
	p.Rules = nil
	p.Groups = nil
	section := ""
	var warns []string

	for _, rawLine := range strings.Split(text, "\n") {
		line := strings.TrimSpace(rawLine)
		if line == "" || strings.HasPrefix(line, "#") || strings.HasPrefix(line, "//") || strings.HasPrefix(line, ";") {
			continue
		}
		if strings.HasPrefix(line, "[") && strings.HasSuffix(line, "]") {
			section = strings.ToLower(strings.TrimSpace(line[1 : len(line)-1]))
			continue
		}
		switch section {
		case "proxy":
			eq := strings.IndexByte(line, '=')
			if eq < 0 {
				continue
			}
			pName := strings.TrimSpace(line[:eq])
			parts := splitTrim(line[eq+1:], ",")
			if len(parts) < 3 {
				continue
			}
			kind := strings.ToLower(parts[0])
			host := parts[1]
			port, _ := strconv.Atoi(parts[2])
			ob := core.OutboundConfig{
				Name:    pName,
				Host:    host,
				Port:    uint16(port),
				RawType: kind,
				Type:    mapOutboundType(kind),
			}
			for _, kv := range parts[3:] {
				k, v, hasEq := strings.Cut(kv, "=")
				if !hasEq {
					continue
				}
				k = strings.ToLower(strings.TrimSpace(k))
				v = strings.TrimSpace(v)
				switch k {
				case "encrypt-method", "cipher":
					ob.Cipher = v
				case "password":
					ob.Password = v
				case "username":
					ob.Username = v
				case "sni":
					ob.SNI = v
				case "tls":
					ob.TLS = v == "true"
				case "skip-cert-verify":
					ob.SkipCertVerify = v == "true"
				}
			}
			if ob.Type == core.OutboundTrojan {
				ob.TLS = true
			}
			p.Outbounds = append(p.Outbounds, ob)
		case "proxy group":
			eq := strings.IndexByte(line, '=')
			if eq < 0 {
				continue
			}
			gName := strings.TrimSpace(line[:eq])
			parts := splitTrim(line[eq+1:], ",")
			if len(parts) < 2 {
				continue
			}
			gType := mapGroupType(parts[0])
			var members []string
			for _, item := range parts[1:] {
				if strings.Contains(item, "=") {
					continue
				}
				if item != "" {
					members = append(members, item)
				}
			}
			sel := ""
			if len(members) > 0 {
				sel = members[0]
			}
			p.Groups = append(p.Groups, core.PolicyGroup{
				Name:     gName,
				Type:     gType,
				Proxies:  members,
				Selected: sel,
				RawType:  parts[0],
			})
		case "rule":
			r, err := ParseRuleLine(line)
			if err != nil {
				warns = append(warns, err.Error())
				continue
			}
			p.Rules = append(p.Rules, r)
		}
	}
	if len(p.Groups) == 0 {
		p.Groups = core.DefaultProfile().Groups
	}
	if len(p.Rules) == 0 {
		p.Rules = core.DefaultProfile().Rules
	}
	p.UpdatedAt = time.Now().UnixMilli()
	return p, warns
}

// parseClashYAML parses a practical subset of Clash / Mihomo YAML without external libraries.
// Supports both block style and flow-mapping style (`- { name: ..., type: ... }`).
func parseClashYAML(name, text string) (core.Profile, []string) {
	p := core.DefaultProfile()
	if name != "" {
		p.Name = name
	}
	p.Rules = nil
	p.Groups = nil
	var warns []string

	lines := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	section := ""
	var curProxy map[string]string
	var curGroup *core.PolicyGroup
	inGroupProxies := false

	flushProxy := func() {
		if len(curProxy) == 0 {
			return
		}
		ob := mapToOutbound(curProxy)
		if ob.Name != "" {
			p.Outbounds = append(p.Outbounds, ob)
		}
		curProxy = nil
	}
	flushGroup := func() {
		if curGroup == nil {
			return
		}
		if curGroup.Selected == "" && len(curGroup.Proxies) > 0 {
			curGroup.Selected = curGroup.Proxies[0]
		}
		if curGroup.Name != "" {
			p.Groups = append(p.Groups, *curGroup)
		}
		curGroup = nil
		inGroupProxies = false
	}

	for _, rawLine := range lines {
		trimmed := strings.TrimSpace(rawLine)
		if trimmed == "" || strings.HasPrefix(trimmed, "#") {
			continue
		}
		indent := countIndent(rawLine)
		if indent == 0 && strings.HasSuffix(trimmed, ":") || (indent == 0 && strings.Contains(trimmed, ":")) {
			key, val, _ := strings.Cut(trimmed, ":")
			key = strings.TrimSpace(key)
			val = strings.TrimSpace(val)
			if val == "" {
				flushProxy()
				flushGroup()
				section = key
				continue
			}
			// Top-level scalar
			switch key {
			case "mixed-port":
				if port, err := strconv.Atoi(val); err == nil && port > 0 && port <= 65535 {
					p.General.MixedPort = uint16(port)
				}
			case "port":
				if port, err := strconv.Atoi(val); err == nil && port > 0 && port <= 65535 {
					p.General.HTTPPort = uint16(port)
				}
			case "socks-port":
				if port, err := strconv.Atoi(val); err == nil && port > 0 && port <= 65535 {
					p.General.SOCKSPort = uint16(port)
				}
			case "allow-lan":
				p.General.AllowLAN = strings.EqualFold(val, "true")
			}
			continue
		}

		switch section {
		case "proxies":
			if strings.HasPrefix(trimmed, "- {") && strings.HasSuffix(trimmed, "}") {
				flushProxy()
				m := parseFlowMap(trimmed[2:])
				ob := mapToOutbound(m)
				if ob.Name != "" {
					p.Outbounds = append(p.Outbounds, ob)
				}
			} else if strings.HasPrefix(trimmed, "- ") {
				flushProxy()
				curProxy = make(map[string]string)
				k, v, ok := strings.Cut(strings.TrimPrefix(trimmed, "- "), ":")
				if ok {
					curProxy[strings.TrimSpace(k)] = unquoteYAML(v)
				}
			} else if curProxy != nil {
				if k, v, ok := strings.Cut(trimmed, ":"); ok {
					curProxy[strings.TrimSpace(k)] = unquoteYAML(v)
				}
			}

		case "proxy-groups":
			if strings.HasPrefix(trimmed, "- {") && strings.HasSuffix(trimmed, "}") {
				flushGroup()
				g := parseFlowGroup(trimmed[2:])
				if g.Name != "" {
					p.Groups = append(p.Groups, g)
				}
			} else if strings.HasPrefix(trimmed, "- ") && indent <= 2 {
				flushGroup()
				curGroup = &core.PolicyGroup{Type: core.GroupSelect}
				inGroupProxies = false
				k, v, ok := strings.Cut(strings.TrimPrefix(trimmed, "- "), ":")
				if ok {
					applyGroupField(curGroup, strings.TrimSpace(k), unquoteYAML(v))
				}
			} else if curGroup != nil {
				if inGroupProxies && strings.HasPrefix(trimmed, "- ") {
					member := unquoteYAML(strings.TrimPrefix(trimmed, "- "))
					if member != "" {
						curGroup.Proxies = append(curGroup.Proxies, member)
					}
				} else if k, v, ok := strings.Cut(trimmed, ":"); ok {
					k = strings.TrimSpace(k)
					v = strings.TrimSpace(v)
					if k == "proxies" {
						if strings.HasPrefix(v, "[") && strings.HasSuffix(v, "]") {
							inGroupProxies = false
							for _, item := range splitFlowList(v) {
								curGroup.Proxies = append(curGroup.Proxies, item)
							}
						} else {
							inGroupProxies = true
						}
					} else {
						inGroupProxies = false
						applyGroupField(curGroup, k, unquoteYAML(v))
					}
				}
			}

		case "rules":
			if strings.HasPrefix(trimmed, "- ") {
				r, err := ParseRuleLine(trimmed)
				if err != nil {
					warns = append(warns, err.Error())
					continue
				}
				p.Rules = append(p.Rules, r)
			}
		}
	}
	flushProxy()
	flushGroup()

	if len(p.Groups) == 0 {
		var names []string
		for _, ob := range p.Outbounds {
			if ob.Type != core.OutboundDirect && ob.Type != core.OutboundReject {
				names = append(names, ob.Name)
			}
		}
		names = append(names, "DIRECT")
		p.Groups = []core.PolicyGroup{{Name: "PROXY", Type: core.GroupSelect, Proxies: names, Selected: names[0]}}
	}
	p.Selections = make(map[string]string, len(p.Groups))
	for _, g := range p.Groups {
		if g.Selected != "" {
			p.Selections[g.Name] = g.Selected
		}
	}
	if len(p.Rules) == 0 {
		p.Rules = core.DefaultProfile().Rules
	}
	p.UpdatedAt = time.Now().UnixMilli()
	return p, warns
}

func applyGroupField(g *core.PolicyGroup, k, v string) {
	switch k {
	case "name":
		g.Name = v
	case "type":
		g.RawType = v
		g.Type = mapGroupType(v)
	case "url":
		g.URL = v
	case "interval":
		g.Interval, _ = strconv.Atoi(v)
	case "tolerance":
		g.Tolerance, _ = strconv.Atoi(v)
	}
}

func parseFlowGroup(s string) core.PolicyGroup {
	g := core.PolicyGroup{Type: core.GroupSelect}
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(s, "{")
	s = strings.TrimSuffix(s, "}")
	// Handle nested [a, b, c] list for proxies
	if idx := strings.Index(s, "proxies:"); idx >= 0 {
		rest := s[idx+len("proxies:"):]
		if lbr := strings.IndexByte(rest, '['); lbr >= 0 {
			if rbr := strings.IndexByte(rest[lbr:], ']'); rbr >= 0 {
				listStr := rest[lbr : lbr+rbr+1]
				g.Proxies = splitFlowList(listStr)
				s = s[:idx] + rest[lbr+rbr+1:]
			}
		}
	}
	for k, v := range parseFlowMap("{" + s + "}") {
		applyGroupField(&g, k, v)
	}
	if len(g.Proxies) > 0 {
		g.Selected = g.Proxies[0]
	}
	return g
}

func parseFlowMap(s string) map[string]string {
	out := make(map[string]string)
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(s, "{")
	s = strings.TrimSuffix(s, "}")
	depth := 0
	inSingle := false
	inDouble := false
	start := 0
	var parts []string
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '\'':
			if !inDouble {
				inSingle = !inSingle
			}
		case '"':
			if !inSingle {
				inDouble = !inDouble
			}
		case '{', '[':
			if !inSingle && !inDouble {
				depth++
			}
		case '}', ']':
			if !inSingle && !inDouble && depth > 0 {
				depth--
			}
		case ',':
			if !inSingle && !inDouble && depth == 0 {
				parts = append(parts, s[start:i])
				start = i + 1
			}
		}
	}
	if start < len(s) {
		parts = append(parts, s[start:])
	}
	for _, part := range parts {
		if k, v, ok := strings.Cut(part, ":"); ok {
			k = strings.TrimSpace(k)
			if k != "" {
				out[k] = unquoteYAML(v)
			}
		}
	}
	return out
}

func splitFlowList(s string) []string {
	s = strings.TrimSpace(s)
	s = strings.TrimPrefix(s, "[")
	s = strings.TrimSuffix(s, "]")
	var out []string
	for _, part := range strings.Split(s, ",") {
		v := unquoteYAML(part)
		if v != "" {
			out = append(out, v)
		}
	}
	return out
}

func mapToOutbound(m map[string]string) core.OutboundConfig {
	rawType := strings.ToLower(m["type"])
	port, _ := strconv.Atoi(m["port"])
	ob := core.OutboundConfig{
		Name:           m["name"],
		Type:           mapOutboundType(rawType),
		RawType:        rawType,
		Host:           m["server"],
		Port:           uint16(port),
		Username:       m["username"],
		Password:       m["password"],
		Cipher:         m["cipher"],
		TLS:            strings.EqualFold(m["tls"], "true") || rawType == "trojan" || rawType == "https",
		SNI:            firstNonEmpty(m["sni"], m["servername"]),
		UUID:           m["uuid"],
		Flow:           m["flow"],
		Network:        m["network"],
		SkipCertVerify: strings.EqualFold(m["skip-cert-verify"], "true"),
		UDP:            strings.EqualFold(m["udp"], "true"),
	}
	return ob
}

func mapOutboundType(raw string) core.OutboundType {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "direct":
		return core.OutboundDirect
	case "reject":
		return core.OutboundReject
	case "http", "https":
		return core.OutboundHTTP
	case "socks5", "socks":
		return core.OutboundSOCKS5
	case "ss", "shadowsocks":
		return core.OutboundShadowsocks
	case "trojan":
		return core.OutboundTrojan
	case "vmess":
		return core.OutboundVMess
	case "vless":
		return core.OutboundVLESS
	case "hysteria":
		return core.OutboundHysteria
	case "hysteria2", "hy2":
		return core.OutboundHysteria2
	case "tuic":
		return core.OutboundTUIC
	case "wireguard":
		return core.OutboundWireGuard
	case "snell":
		return core.OutboundSnell
	default:
		return core.OutboundUnsupported
	}
}

func mapGroupType(raw string) core.PolicyGroupType {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "url-test":
		return core.GroupURLTest
	case "fallback":
		return core.GroupFallback
	case "load-balance":
		return core.GroupLoadBalance
	case "reject":
		return core.GroupReject
	default:
		return core.GroupSelect
	}
}

func countIndent(s string) int {
	n := 0
	for _, r := range s {
		if r == ' ' {
			n++
		} else {
			break
		}
	}
	return n
}

func unquoteYAML(s string) string {
	s = strings.TrimSpace(s)
	if len(s) >= 2 && ((s[0] == '"' && s[len(s)-1] == '"') || (s[0] == '\'' && s[len(s)-1] == '\'')) {
		return s[1 : len(s)-1]
	}
	return s
}

func splitTrim(s, sep string) []string {
	parts := strings.Split(s, sep)
	for i := range parts {
		parts[i] = strings.TrimSpace(parts[i])
	}
	return parts
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if strings.TrimSpace(v) != "" {
			return v
		}
	}
	return ""
}

// ExportClash exports a Profile to Clash YAML format.
func ExportClash(p core.Profile) string {
	var b strings.Builder
	fmt.Fprintf(&b, "mixed-port: %d\n", p.General.MixedPort)
	fmt.Fprintf(&b, "port: %d\n", p.General.HTTPPort)
	fmt.Fprintf(&b, "socks-port: %d\n", p.General.SOCKSPort)
	fmt.Fprintf(&b, "allow-lan: %v\n", p.General.AllowLAN)
	b.WriteString("mode: rule\n\nproxies:\n")
	for _, ob := range p.Outbounds {
		if ob.Type == core.OutboundDirect || ob.Type == core.OutboundReject {
			continue
		}
		t := ob.RawType
		if t == "" {
			t = string(ob.Type)
		}
		if t == "shadowsocks" {
			t = "ss"
		}
		fmt.Fprintf(&b, "  - name: %q\n    type: %s\n    server: %s\n    port: %d\n", ob.Name, t, ob.Host, ob.Port)
		if ob.Cipher != "" {
			fmt.Fprintf(&b, "    cipher: %s\n", ob.Cipher)
		}
		if ob.Username != "" {
			fmt.Fprintf(&b, "    username: %q\n", ob.Username)
		}
		if ob.Password != "" {
			fmt.Fprintf(&b, "    password: %q\n", ob.Password)
		}
		if ob.SNI != "" {
			fmt.Fprintf(&b, "    sni: %s\n", ob.SNI)
		}
		if ob.SkipCertVerify {
			b.WriteString("    skip-cert-verify: true\n")
		}
	}
	b.WriteString("\nproxy-groups:\n")
	for _, g := range p.Groups {
		fmt.Fprintf(&b, "  - name: %q\n    type: %s\n    proxies:\n", g.Name, g.Type)
		for _, m := range g.Proxies {
			fmt.Fprintf(&b, "      - %q\n", m)
		}
	}
	b.WriteString("\nrules:\n")
	for _, r := range p.Rules {
		if r.Kind == core.RuleMatch {
			fmt.Fprintf(&b, "  - MATCH,%s\n", r.Policy)
		} else {
			line := fmt.Sprintf("%s,%s,%s", strings.ToUpper(string(r.Kind)), r.Value, r.Policy)
			if len(r.Modifiers) > 0 {
				line += "," + strings.Join(r.Modifiers, ",")
			}
			fmt.Fprintf(&b, "  - %s\n", line)
		}
	}
	return b.String()
}

// ExportSurge exports a Profile to Surge INI format.
func ExportSurge(p core.Profile) string {
	var b strings.Builder
	b.WriteString("[General]\n")
	fmt.Fprintf(&b, "http-listen = 127.0.0.1:%d\n", p.General.HTTPPort)
	fmt.Fprintf(&b, "socks5-listen = 127.0.0.1:%d\n\n[Proxy]\n", p.General.SOCKSPort)
	for _, ob := range p.Outbounds {
		if ob.Type == core.OutboundDirect || ob.Type == core.OutboundReject {
			continue
		}
		t := ob.RawType
		if t == "" {
			t = string(ob.Type)
		}
		fmt.Fprintf(&b, "%s = %s, %s, %d", ob.Name, t, ob.Host, ob.Port)
		if ob.Cipher != "" {
			fmt.Fprintf(&b, ", encrypt-method=%s", ob.Cipher)
		}
		if ob.Password != "" {
			fmt.Fprintf(&b, ", password=%s", ob.Password)
		}
		if ob.SNI != "" {
			fmt.Fprintf(&b, ", sni=%s", ob.SNI)
		}
		b.WriteByte('\n')
	}
	b.WriteString("\n[Proxy Group]\n")
	for _, g := range p.Groups {
		fmt.Fprintf(&b, "%s = %s, %s\n", g.Name, g.Type, strings.Join(g.Proxies, ", "))
	}
	b.WriteString("\n[Rule]\n")
	for _, r := range p.Rules {
		if r.Kind == core.RuleMatch {
			fmt.Fprintf(&b, "FINAL,%s\n", r.Policy)
		} else {
			line := fmt.Sprintf("%s,%s,%s", strings.ToUpper(string(r.Kind)), r.Value, r.Policy)
			if len(r.Modifiers) > 0 {
				line += "," + strings.Join(r.Modifiers, ",")
			}
			b.WriteString(line + "\n")
		}
	}
	return b.String()
}
