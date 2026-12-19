package core

import (
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"sync"
	"time"
)

// Version is stamped at build time via -ldflags "-X leapin.dev/windows/internal/core.Version=x.y.z".
var Version = "1.21.0"

// OutboundType matches LeapinCore OutboundType raw values.
type OutboundType string

const (
	OutboundDirect      OutboundType = "direct"
	OutboundHTTP        OutboundType = "http"
	OutboundSOCKS5      OutboundType = "socks5"
	OutboundShadowsocks OutboundType = "shadowsocks"
	OutboundTrojan      OutboundType = "trojan"
	OutboundReject      OutboundType = "reject"
	OutboundVMess       OutboundType = "vmess"
	OutboundVLESS       OutboundType = "vless"
	OutboundHysteria    OutboundType = "hysteria"
	OutboundHysteria2   OutboundType = "hysteria2"
	OutboundTUIC        OutboundType = "tuic"
	OutboundWireGuard   OutboundType = "wireguard"
	OutboundSnell       OutboundType = "snell"
	OutboundUnsupported OutboundType = "unsupported"
)

func (t OutboundType) IsDialable() bool {
	switch t {
	case OutboundDirect, OutboundHTTP, OutboundSOCKS5, OutboundShadowsocks, OutboundTrojan, OutboundReject:
		return true
	default:
		return false
	}
}

type OutboundConfig struct {
	Name           string            `json:"name"`
	Type           OutboundType      `json:"type"`
	Host           string            `json:"host,omitempty"`
	Port           uint16            `json:"port,omitempty"`
	Username       string            `json:"username,omitempty"`
	Password       string            `json:"password,omitempty"`
	Cipher         string            `json:"cipher,omitempty"`
	TLS            bool              `json:"tls,omitempty"`
	SNI            string            `json:"sni,omitempty"`
	RawType        string            `json:"rawType,omitempty"`
	UUID           string            `json:"uuid,omitempty"`
	AlterID        int               `json:"alterId,omitempty"`
	Flow           string            `json:"flow,omitempty"`
	Network        string            `json:"network,omitempty"`
	WSPath         string            `json:"wsPath,omitempty"`
	WSHost         string            `json:"wsHost,omitempty"`
	GRPCService    string            `json:"grpcServiceName,omitempty"`
	Security       string            `json:"security,omitempty"`
	SkipCertVerify bool              `json:"skipCertVerify,omitempty"`
	UDP            bool              `json:"udp,omitempty"`
	ALPN           []string          `json:"alpn,omitempty"`
	Extra          map[string]string `json:"extra,omitempty"`
}

var (
	DirectOutbound = OutboundConfig{Name: "DIRECT", Type: OutboundDirect}
	RejectOutbound = OutboundConfig{Name: "REJECT", Type: OutboundReject}
)

type RuleKind string

const (
	RuleDomain        RuleKind = "domain"
	RuleDomainSuffix  RuleKind = "domain-suffix"
	RuleDomainKeyword RuleKind = "domain-keyword"
	RuleDomainRegex   RuleKind = "domain-regex"
	RuleIPCIDR        RuleKind = "ip-cidr"
	RuleIPCIDR6       RuleKind = "ip-cidr6"
	RuleSrcIPCIDR     RuleKind = "src-ip-cidr"
	RuleProcessName   RuleKind = "process-name"
	RuleGeoIP         RuleKind = "geoip"
	RuleRuleSet       RuleKind = "rule-set"
	RuleMatch         RuleKind = "match"
)

func ParseRuleKind(token string) (RuleKind, bool) {
	t := strings.ReplaceAll(strings.ToLower(strings.TrimSpace(token)), "_", "-")
	switch t {
	case "domain":
		return RuleDomain, true
	case "domain-suffix", "domainsuffix":
		return RuleDomainSuffix, true
	case "domain-keyword", "domainkeyword":
		return RuleDomainKeyword, true
	case "domain-regex", "domainregex":
		return RuleDomainRegex, true
	case "ip-cidr", "ipcidr":
		return RuleIPCIDR, true
	case "ip-cidr6", "ipcidr6":
		return RuleIPCIDR6, true
	case "src-ip-cidr", "src-ip":
		return RuleSrcIPCIDR, true
	case "process-name", "processname":
		return RuleProcessName, true
	case "geoip":
		return RuleGeoIP, true
	case "rule-set", "ruleset":
		return RuleRuleSet, true
	case "match", "final":
		return RuleMatch, true
	default:
		return "", false
	}
}

type Rule struct {
	Kind      RuleKind `json:"kind"`
	Value     string   `json:"value"`
	Policy    string   `json:"policy"`
	Modifiers []string `json:"modifiers,omitempty"`
	Negate    bool     `json:"negate,omitempty"`
	Raw       string   `json:"raw,omitempty"`
}

func (r Rule) NoResolve() bool {
	for _, m := range r.Modifiers {
		if strings.EqualFold(m, "no-resolve") {
			return true
		}
	}
	return false
}

type PolicyGroupType string

const (
	GroupSelect      PolicyGroupType = "select"
	GroupURLTest     PolicyGroupType = "url-test"
	GroupFallback    PolicyGroupType = "fallback"
	GroupLoadBalance PolicyGroupType = "load-balance"
	GroupReject      PolicyGroupType = "reject"
)

type PolicyGroup struct {
	Name      string          `json:"name"`
	Type      PolicyGroupType `json:"type"`
	Proxies   []string        `json:"proxies"`
	URL       string          `json:"url,omitempty"`
	Interval  int             `json:"interval,omitempty"`
	Tolerance int             `json:"tolerance,omitempty"`
	Selected  string          `json:"selected,omitempty"`
	RawType   string          `json:"rawType,omitempty"`
}

type DNSMode string

const (
	DNSSystem DNSMode = "system"
	DNSDoH    DNSMode = "doh"
	DNSDoT    DNSMode = "dot"
	DNSUDP    DNSMode = "udp"
)

type DNSConfig struct {
	Mode       DNSMode           `json:"mode"`
	ListenPort uint16            `json:"listenPort"`
	Upstreams  []string          `json:"upstreams"`
	Fallbacks  []string          `json:"fallbacks,omitempty"`
	Hosts      map[string]string `json:"hosts,omitempty"`
	FakeIP     bool              `json:"fakeIP,omitempty"`
	FakeRange  string            `json:"fakeRange,omitempty"`
}

type AdBlockConfig struct {
	Enabled        bool     `json:"enabled"`
	UseBuiltinList bool     `json:"useBuiltinList"`
	ListURLs       []string `json:"listURLs,omitempty"`
	CustomRules    []string `json:"customRules,omitempty"`
	AllowList      []string `json:"allowList,omitempty"`
}

type GeneralConfig struct {
	MixedPort          uint16 `json:"mixedPort"`
	HTTPPort           uint16 `json:"httpPort"`
	SOCKSPort          uint16 `json:"socksPort"`
	ControlPort        uint16 `json:"controlPort"`
	AllowLAN           bool   `json:"allowLAN"`
	AllowControlLAN    bool   `json:"allowControlLAN"`
	EnableCapture      bool   `json:"enableCapture"`
	AutoSystemProxy    bool   `json:"autoSystemProxy"`
	BypassDomains      string `json:"bypassDomains,omitempty"`
	LogLevel           string `json:"logLevel,omitempty"`
	ActiveScene        string `json:"activeScene,omitempty"`
	ManagedKernelPath  string `json:"managedKernelPath,omitempty"`
	AutoLaunchAtLogin  bool   `json:"autoLaunchAtLogin,omitempty"`
}

type HomeResource struct {
	ID       string `json:"id"`
	Name     string `json:"name"`
	Host     string `json:"host"`
	Port     uint16 `json:"port"`
	Protocol string `json:"protocol"` // http, https, smb, ssh
	Direct   bool   `json:"direct"`
	Notes    string `json:"notes,omitempty"`
}

type CompanyAccess struct {
	ID        string         `json:"id"`
	Name      string         `json:"name"`
	Mode      string         `json:"mode"` // client, vpn, browser, http-proxy, socks5-proxy
	Enabled   bool           `json:"enabled"`
	ProxyHost string         `json:"proxyHost,omitempty"`
	ProxyPort uint16         `json:"proxyPort,omitempty"`
	Resources []HomeResource `json:"resources,omitempty"`
}

type Bookmark struct {
	ID     string `json:"id"`
	Title  string `json:"title"`
	URL    string `json:"url"`
	Folder string `json:"folder,omitempty"`
}

type Profile struct {
	ID         string           `json:"id"`
	Name       string           `json:"name"`
	General    GeneralConfig    `json:"general"`
	DNS        DNSConfig        `json:"dns"`
	AdBlock    AdBlockConfig    `json:"adBlock"`
	Outbounds  []OutboundConfig `json:"outbounds"`
	Groups     []PolicyGroup    `json:"groups"`
	Rules      []Rule           `json:"rules"`
	Selections map[string]string `json:"selections,omitempty"`
	Home       []HomeResource   `json:"home,omitempty"`
	Companies  []CompanyAccess  `json:"companies,omitempty"`
	Bookmarks  []Bookmark       `json:"bookmarks,omitempty"`
	UpdatedAt  int64            `json:"updatedAtMs"`
}

func DefaultProfile() Profile {
	return Profile{
		ID:   "default",
		Name: "Default",
		General: GeneralConfig{
			MixedPort:       7890,
			HTTPPort:        7891,
			SOCKSPort:       7892,
			ControlPort:     7900,
			AllowLAN:        false,
			AllowControlLAN: false,
			EnableCapture:   true,
			AutoSystemProxy: false,
			BypassDomains:   "localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;172.19.*;172.20.*;172.21.*;172.22.*;172.23.*;172.24.*;172.25.*;172.26.*;172.27.*;172.28.*;172.29.*;172.30.*;172.31.*;192.168.*;<local>",
			LogLevel:        "info",
			ActiveScene:     "general",
		},
		DNS: DNSConfig{
			Mode:       DNSDoH,
			ListenPort: 5354,
			Upstreams:  []string{"https://1.1.1.1/dns-query", "https://dns.google/dns-query"},
			Fallbacks:  []string{"1.1.1.1:53", "8.8.8.8:53"},
			Hosts:      map[string]string{"localhost": "127.0.0.1"},
			FakeIP:     false,
			FakeRange:  "198.18.0.0/15",
		},
		AdBlock: AdBlockConfig{
			Enabled:        true,
			UseBuiltinList: true,
			AllowList:      []string{},
		},
		Outbounds: []OutboundConfig{
			DirectOutbound,
			RejectOutbound,
		},
		Groups: []PolicyGroup{
			{
				Name:     "PROXY",
				Type:     GroupSelect,
				Proxies:  []string{"DIRECT"},
				Selected: "DIRECT",
			},
		},
		Rules: []Rule{
			{Kind: RuleDomainSuffix, Value: "local", Policy: "DIRECT", Raw: "DOMAIN-SUFFIX,local,DIRECT"},
			{Kind: RuleIPCIDR, Value: "127.0.0.0/8", Policy: "DIRECT", Modifiers: []string{"no-resolve"}, Raw: "IP-CIDR,127.0.0.0/8,DIRECT,no-resolve"},
			{Kind: RuleIPCIDR, Value: "10.0.0.0/8", Policy: "DIRECT", Modifiers: []string{"no-resolve"}, Raw: "IP-CIDR,10.0.0.0/8,DIRECT,no-resolve"},
			{Kind: RuleIPCIDR, Value: "172.16.0.0/12", Policy: "DIRECT", Modifiers: []string{"no-resolve"}, Raw: "IP-CIDR,172.16.0.0/12,DIRECT,no-resolve"},
			{Kind: RuleIPCIDR, Value: "192.168.0.0/16", Policy: "DIRECT", Modifiers: []string{"no-resolve"}, Raw: "IP-CIDR,192.168.0.0/16,DIRECT,no-resolve"},
			{Kind: RuleGeoIP, Value: "CN", Policy: "DIRECT", Raw: "GEOIP,CN,DIRECT"},
			{Kind: RuleMatch, Value: "", Policy: "PROXY", Raw: "MATCH,PROXY"},
		},
		Selections: map[string]string{
			"PROXY": "DIRECT",
		},
		UpdatedAt: time.Now().UnixMilli(),
	}
}

type ConnectionMeta struct {
	Host          string `json:"host"`
	Port          uint16 `json:"port"`
	DestinationIP string `json:"destinationIP,omitempty"`
	SourceIP      string `json:"sourceIP,omitempty"`
	SourceApp     string `json:"sourceApp,omitempty"`
	SourcePID     int32  `json:"sourcePID,omitempty"`
	Network       string `json:"network,omitempty"` // tcp / udp
}

type RouteDecision struct {
	Policy       string         `json:"policy"`
	MatchedRule  string         `json:"matchedRule"`
	Outbound     OutboundConfig `json:"outbound"`
	IsBlocked    bool           `json:"isBlocked"`
	BlockedBy    string         `json:"blockedBy,omitempty"`
	ChainSteps   []string       `json:"chainSteps,omitempty"`
	ChainSummary string         `json:"chainSummary,omitempty"`
	Trace        []string       `json:"trace,omitempty"`
}

type FlowEvent struct {
	ID           string  `json:"id"`
	TimestampMs  float64 `json:"timestampMs"`
	Phase        string  `json:"phase"` // open / update / close / blocked
	Host         string  `json:"host"`
	Port         int     `json:"port"`
	Network      string  `json:"network"`
	Policy       string  `json:"policy"`
	MatchedRule  string  `json:"matchedRule"`
	Outbound     string  `json:"outbound"`
	SourceApp    string  `json:"sourceApp"`
	SourcePID    int32   `json:"sourcePID"`
	BytesIn      int64   `json:"bytesIn"`
	BytesOut     int64   `json:"bytesOut"`
	DurationMs   float64 `json:"durationMs"`
	BlockedBy    string  `json:"blockedBy,omitempty"`
	ChainSummary string  `json:"chainSummary,omitempty"`
}

type CapturedRequest struct {
	ID              string            `json:"id"`
	TimestampMs     int64             `json:"timestampMs"`
	Method          string            `json:"method"`
	URL             string            `json:"url"`
	Host            string            `json:"host"`
	StatusCode      int               `json:"statusCode"`
	RequestHeaders  map[string]string `json:"requestHeaders,omitempty"`
	ResponseHeaders map[string]string `json:"responseHeaders,omitempty"`
	BytesIn         int64             `json:"bytesIn"`
	BytesOut        int64             `json:"bytesOut"`
	DurationMs      float64           `json:"durationMs"`
	Policy          string            `json:"policy"`
	Outbound        string            `json:"outbound"`
	Blocked         bool              `json:"blocked"`
	BlockedBy       string            `json:"blockedBy,omitempty"`
}

// ProfileRoot returns the persistent directory for Leapin data.
// Respects LEAPIN_PROFILE_ROOT, falling back to %APPDATA%\Leapin on Windows
// or ~/.config/leapin on Unix.
func ProfileRoot() string {
	if env := strings.TrimSpace(os.Getenv("LEAPIN_PROFILE_ROOT")); env != "" {
		return env
	}
	if runtime.GOOS == "windows" {
		if appData := strings.TrimSpace(os.Getenv("APPDATA")); appData != "" {
			return filepath.Join(appData, "Leapin")
		}
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return filepath.Join(os.TempDir(), "leapin")
	}
	if runtime.GOOS == "darwin" {
		return filepath.Join(home, "Library", "Application Support", "Leapin")
	}
	return filepath.Join(home, ".config", "leapin")
}

// Redactor strips credentials, cookies, bearer tokens and secrets from logs/HAR.
var (
	reAuthHeader = regexp.MustCompile(`(?i)(authorization|proxy-authorization|cookie|set-cookie|x-api-key|x-leapin-token)\s*[:=]\s*[^\r\n,;]+`)
	reQueryToken = regexp.MustCompile(`(?i)([?&](?:token|access_token|api_key|apikey|password|passwd|secret|key|auth)=)([^&\s]+)`)
	reUserInfo   = regexp.MustCompile(`([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s:@]+:[^/\s@]+@)`)
)

func RedactString(s string) string {
	if s == "" {
		return s
	}
	s = reAuthHeader.ReplaceAllString(s, "$1: <redacted>")
	s = reQueryToken.ReplaceAllString(s, "$1<redacted>")
	s = reUserInfo.ReplaceAllString(s, "$1<redacted>@")
	return s
}

func RedactHeaders(headers map[string]string) map[string]string {
	if len(headers) == 0 {
		return nil
	}
	out := make(map[string]string, len(headers))
	for k, v := range headers {
		lk := strings.ToLower(k)
		if lk == "authorization" || lk == "proxy-authorization" || lk == "cookie" || lk == "set-cookie" ||
			lk == "x-api-key" || lk == "x-leapin-token" || strings.Contains(lk, "secret") || strings.Contains(lk, "token") {
			out[k] = "<redacted>"
		} else {
			out[k] = RedactString(v)
		}
	}
	return out
}

// LogEntry represents an in-memory redacted structured log line.
type LogEntry struct {
	TimestampMs int64  `json:"timestampMs"`
	Level       string `json:"level"`
	Subsystem   string `json:"subsystem"`
	Message     string `json:"message"`
}

type Logger struct {
	mu      sync.RWMutex
	entries []LogEntry
	max     int
}

var Log = &Logger{max: 500}

func (l *Logger) log(level, subsystem, format string, args ...any) {
	msg := RedactString(fmt.Sprintf(format, args...))
	entry := LogEntry{
		TimestampMs: time.Now().UnixMilli(),
		Level:       level,
		Subsystem:   subsystem,
		Message:     msg,
	}
	l.mu.Lock()
	l.entries = append(l.entries, entry)
	if len(l.entries) > l.max {
		l.entries = l.entries[len(l.entries)-l.max:]
	}
	l.mu.Unlock()
}

func (l *Logger) Info(subsystem, format string, args ...any)  { l.log("info", subsystem, format, args...) }
func (l *Logger) Warn(subsystem, format string, args ...any)  { l.log("warn", subsystem, format, args...) }
func (l *Logger) Error(subsystem, format string, args ...any) { l.log("error", subsystem, format, args...) }

func (l *Logger) Recent(limit int) []LogEntry {
	l.mu.RLock()
	defer l.mu.RUnlock()
	if limit <= 0 || limit > len(l.entries) {
		limit = len(l.entries)
	}
	out := make([]LogEntry, limit)
	copy(out, l.entries[len(l.entries)-limit:])
	return out
}

// DeviceIdentity holds a persistent Ed25519 keypair matching LeapinSync.
type DeviceIdentity struct {
	DeviceID    string `json:"deviceID"`
	Name        string `json:"name"`
	PublicKey   string `json:"publicKey"`
	PrivateKey  string `json:"privateKey,omitempty"`
	Fingerprint string `json:"fingerprint"`
}

func LoadOrCreateDeviceIdentity(root string) (*DeviceIdentity, error) {
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, err
	}
	path := filepath.Join(root, "device-identity.json")
	if data, err := os.ReadFile(path); err == nil {
		var id DeviceIdentity
		if json.Unmarshal(data, &id) == nil && id.DeviceID != "" && id.PublicKey != "" && id.PrivateKey != "" {
			return &id, nil
		}
	}
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(pub)
	fp := formatFingerprint(sum[:16])
	host, _ := os.Hostname()
	if host == "" {
		host = "Leapin-Windows"
	}
	id := &DeviceIdentity{
		DeviceID:    hex.EncodeToString(sum[:8]),
		Name:        host,
		PublicKey:   base64.StdEncoding.EncodeToString(pub),
		PrivateKey:  base64.StdEncoding.EncodeToString(priv),
		Fingerprint: fp,
	}
	raw, err := json.MarshalIndent(id, "", "  ")
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(path, raw, 0o600); err != nil {
		return nil, err
	}
	return id, nil
}

func formatFingerprint(b []byte) string {
	parts := make([]string, len(b))
	for i, v := range b {
		parts[i] = fmt.Sprintf("%02X", v)
	}
	return strings.Join(parts, ":")
}
