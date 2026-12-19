package dns

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/policy"
)

// TraceResult matches ControlContract DNSTraceResult.
type TraceResult struct {
	Host       string   `json:"host"`
	Source     string   `json:"source"` // hosts / cache / adblock / doh / dot / udp / system / fakeip
	Upstream   string   `json:"upstream,omitempty"`
	Resolved   []string `json:"resolved"`
	ElapsedMs  float64  `json:"elapsedMs"`
	Blocked    bool     `json:"blocked,omitempty"`
	Error      string   `json:"error,omitempty"`
}

type cacheEntry struct {
	ips       []string
	expiresAt time.Time
	source    string
	upstream  string
}

// FakeIPPool maps hostnames <-> synthetic IPs inside a CIDR (default 198.18.0.0/15).
type FakeIPPool struct {
	mu       sync.RWMutex
	base     uint32
	maskSize uint32
	next     uint32
	byHost   map[string]string
	byIP     map[string]string
}

func NewFakeIPPool(cidr string) *FakeIPPool {
	if cidr == "" {
		cidr = "198.18.0.0/15"
	}
	ip, ipNet, err := net.ParseCIDR(cidr)
	if err != nil || ip.To4() == nil {
		ip, ipNet, _ = net.ParseCIDR("198.18.0.0/15")
	}
	ones, bits := ipNet.Mask.Size()
	size := uint32(1) << uint32(bits-ones)
	if size < 4 {
		size = 65536
	}
	return &FakeIPPool{
		base:     binary.BigEndian.Uint32(ipNet.IP.To4()),
		maskSize: size,
		next:     2,
		byHost:   make(map[string]string),
		byIP:     make(map[string]string),
	}
}

func (p *FakeIPPool) IPForHost(host string) string {
	host = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(host), "."))
	p.mu.Lock()
	defer p.mu.Unlock()
	if ip, ok := p.byHost[host]; ok {
		return ip
	}
	offset := p.next
	p.next++
	if p.next >= p.maskSize-1 {
		p.next = 2
	}
	val := p.base + offset
	var b [4]byte
	binary.BigEndian.PutUint32(b[:], val)
	ipStr := net.IP(b[:]).String()
	if oldHost, exists := p.byIP[ipStr]; exists {
		delete(p.byHost, oldHost)
	}
	p.byHost[host] = ipStr
	p.byIP[ipStr] = host
	return ipStr
}

func (p *FakeIPPool) HostForIP(ip string) (string, bool) {
	p.mu.RLock()
	defer p.mu.RUnlock()
	h, ok := p.byIP[strings.TrimSpace(ip)]
	return h, ok
}

// Resolver handles DNS resolution with hosts, AdBlock NXDOMAIN, TTL cache, DoH/DoT/UDP & system fallback.
type Resolver struct {
	mu      sync.RWMutex
	cfg     core.DNSConfig
	blocker *policy.AdBlockEngine
	cache   map[string]cacheEntry
	client  *http.Client
}

func NewResolver(cfg core.DNSConfig, blocker *policy.AdBlockEngine) *Resolver {
	return &Resolver{
		cfg:     cfg,
		blocker: blocker,
		cache:   make(map[string]cacheEntry),
		client: &http.Client{
			Timeout: 4 * time.Second,
		},
	}
}

func (r *Resolver) Update(cfg core.DNSConfig, blocker *policy.AdBlockEngine) {
	r.mu.Lock()
	r.cfg = cfg
	r.blocker = blocker
	r.cache = make(map[string]cacheEntry)
	r.mu.Unlock()
}

func (r *Resolver) FlushCache() {
	r.mu.Lock()
	r.cache = make(map[string]cacheEntry)
	r.mu.Unlock()
}

func (r *Resolver) Resolve(ctx context.Context, host string) ([]string, error) {
	tr := r.Trace(ctx, host)
	if tr.Blocked {
		return nil, fmt.Errorf("domain %s blocked by adblock", host)
	}
	if tr.Error != "" && len(tr.Resolved) == 0 {
		return nil, errors.New(tr.Error)
	}
	return tr.Resolved, nil
}

func (r *Resolver) Trace(ctx context.Context, host string) TraceResult {
	start := time.Now()
	clean := strings.ToLower(strings.TrimSuffix(strings.TrimSpace(host), "."))
	if ip := net.ParseIP(clean); ip != nil {
		return TraceResult{Host: clean, Source: "literal", Resolved: []string{ip.String()}, ElapsedMs: msSince(start)}
	}

	r.mu.RLock()
	cfg := r.cfg
	blocker := r.blocker
	if ent, ok := r.cache[clean]; ok && time.Now().Before(ent.expiresAt) {
		r.mu.RUnlock()
		return TraceResult{
			Host:      clean,
			Source:    "cache",
			Upstream:  ent.upstream,
			Resolved:  append([]string(nil), ent.ips...),
			ElapsedMs: msSince(start),
		}
	}
	r.mu.RUnlock()

	// 1. Static hosts
	if ip, ok := cfg.Hosts[clean]; ok && ip != "" {
		return TraceResult{Host: clean, Source: "hosts", Resolved: []string{ip}, ElapsedMs: msSince(start)}
	}

	// 2. AdBlock NXDOMAIN
	if blocker != nil {
		if v := blocker.Check(clean, false); v.Blocked {
			return TraceResult{
				Host:      clean,
				Source:    "adblock",
				Blocked:   true,
				Resolved:  []string{},
				ElapsedMs: msSince(start),
			}
		}
	}

	// 3. Query according to mode
	var lastErr error
	if cfg.Mode != core.DNSSystem {
		for _, up := range cfg.Upstreams {
			up = strings.TrimSpace(up)
			if up == "" {
				continue
			}
			ips, ttl, source, err := r.queryUpstream(ctx, clean, up, cfg.Mode)
			if err == nil && len(ips) > 0 {
				r.putCache(clean, ips, ttl, source, up)
				return TraceResult{Host: clean, Source: source, Upstream: up, Resolved: ips, ElapsedMs: msSince(start)}
			}
			if err != nil {
				lastErr = err
			}
		}
		for _, fb := range cfg.Fallbacks {
			fb = strings.TrimSpace(fb)
			if fb == "" {
				continue
			}
			ips, ttl, source, err := r.queryUpstream(ctx, clean, fb, core.DNSUDP)
			if err == nil && len(ips) > 0 {
				r.putCache(clean, ips, ttl, source, fb)
				return TraceResult{Host: clean, Source: source, Upstream: fb, Resolved: ips, ElapsedMs: msSince(start)}
			}
			if err != nil {
				lastErr = err
			}
		}
	}

	// 4. Fallback to OS resolver
	ips, err := net.DefaultResolver.LookupHost(ctx, clean)
	if err == nil && len(ips) > 0 {
		r.putCache(clean, ips, 60*time.Second, "system", "os")
		return TraceResult{Host: clean, Source: "system", Upstream: "os", Resolved: ips, ElapsedMs: msSince(start)}
	}
	if err != nil {
		lastErr = err
	}
	errMsg := ""
	if lastErr != nil {
		errMsg = lastErr.Error()
	}
	return TraceResult{Host: clean, Source: "system", Resolved: []string{}, ElapsedMs: msSince(start), Error: errMsg}
}

func (r *Resolver) putCache(host string, ips []string, ttl time.Duration, source, upstream string) {
	if ttl < 15*time.Second {
		ttl = 15 * time.Second
	}
	if ttl > 10*time.Minute {
		ttl = 10 * time.Minute
	}
	r.mu.Lock()
	r.cache[host] = cacheEntry{
		ips:       append([]string(nil), ips...),
		expiresAt: time.Now().Add(ttl),
		source:    source,
		upstream:  upstream,
	}
	r.mu.Unlock()
}

func (r *Resolver) queryUpstream(ctx context.Context, host, upstream string, mode core.DNSMode) ([]string, time.Duration, string, error) {
	wireReq, err := buildDNSQuery(host, 1) // A record
	if err != nil {
		return nil, 0, "", err
	}
	var wireResp []byte
	var source string

	switch {
	case strings.HasPrefix(upstream, "https://") || mode == core.DNSDoH && !strings.Contains(upstream, ":"):
		source = "doh"
		req, err := http.NewRequestWithContext(ctx, http.MethodPost, upstream, bytes.NewReader(wireReq))
		if err != nil {
			return nil, 0, source, err
		}
		req.Header.Set("Content-Type", "application/dns-message")
		req.Header.Set("Accept", "application/dns-message")
		resp, err := r.client.Do(req)
		if err != nil {
			return nil, 0, source, err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return nil, 0, source, fmt.Errorf("doh HTTP %d", resp.StatusCode)
		}
		wireResp, err = io.ReadAll(io.LimitReader(resp.Body, 64*1024))
		if err != nil {
			return nil, 0, source, err
		}

	case strings.HasPrefix(upstream, "tls://") || mode == core.DNSDoT:
		source = "dot"
		addr := strings.TrimPrefix(upstream, "tls://")
		if _, _, err := net.SplitHostPort(addr); err != nil {
			addr += ":853"
		}
		d := &tls.Dialer{NetDialer: &net.Dialer{Timeout: 4 * time.Second}}
		conn, err := d.DialContext(ctx, "tcp", addr)
		if err != nil {
			return nil, 0, source, err
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(4 * time.Second))
		frame := make([]byte, 2+len(wireReq))
		binary.BigEndian.PutUint16(frame[:2], uint16(len(wireReq)))
		copy(frame[2:], wireReq)
		if _, err := conn.Write(frame); err != nil {
			return nil, 0, source, err
		}
		var lenBuf [2]byte
		if _, err := io.ReadFull(conn, lenBuf[:]); err != nil {
			return nil, 0, source, err
		}
		n := binary.BigEndian.Uint16(lenBuf[:])
		wireResp = make([]byte, n)
		if _, err := io.ReadFull(conn, wireResp); err != nil {
			return nil, 0, source, err
		}

	default:
		source = "udp"
		addr := upstream
		if _, _, err := net.SplitHostPort(addr); err != nil {
			addr += ":53"
		}
		var d net.Dialer
		d.Timeout = 3 * time.Second
		conn, err := d.DialContext(ctx, "udp", addr)
		if err != nil {
			return nil, 0, source, err
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(3 * time.Second))
		if _, err := conn.Write(wireReq); err != nil {
			return nil, 0, source, err
		}
		buf := make([]byte, 4096)
		n, err := conn.Read(buf)
		if err != nil {
			return nil, 0, source, err
		}
		wireResp = buf[:n]
	}

	ips, ttl, err := parseDNSAnswerIPs(wireResp)
	return ips, ttl, source, err
}

// Server serves local UDP + TCP DNS on 127.0.0.1:<port>.
type Server struct {
	port     uint16
	resolver *Resolver
	fakeIP   *FakeIPPool
	udpConn  *net.UDPConn
	tcpLn    net.Listener
	mu       sync.Mutex
	running  bool
	stopCh   chan struct{}
}

func NewServer(port uint16, resolver *Resolver, fakeIP *FakeIPPool) *Server {
	return &Server{port: port, resolver: resolver, fakeIP: fakeIP}
}

func (s *Server) Start() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.running || s.port == 0 {
		return nil
	}
	addr := fmt.Sprintf("127.0.0.1:%d", s.port)
	udpAddr, err := net.ResolveUDPAddr("udp", addr)
	if err != nil {
		return err
	}
	udpConn, err := net.ListenUDP("udp", udpAddr)
	if err != nil {
		return err
	}
	tcpLn, err := net.Listen("tcp", addr)
	if err != nil {
		udpConn.Close()
		return err
	}
	s.udpConn = udpConn
	s.tcpLn = tcpLn
	s.stopCh = make(chan struct{})
	s.running = true

	go s.serveUDP()
	go s.serveTCP()
	core.Log.Info("dns", "local DNS server listening on %s (UDP+TCP)", addr)
	return nil
}

func (s *Server) Stop() {
	s.mu.Lock()
	if !s.running {
		s.mu.Unlock()
		return
	}
	s.running = false
	close(s.stopCh)
	udp := s.udpConn
	tcp := s.tcpLn
	s.udpConn = nil
	s.tcpLn = nil
	s.mu.Unlock()
	if udp != nil {
		_ = udp.Close()
	}
	if tcp != nil {
		_ = tcp.Close()
	}
}

func (s *Server) serveUDP() {
	buf := make([]byte, 4096)
	for {
		n, remote, err := s.udpConn.ReadFromUDP(buf)
		if err != nil {
			return
		}
		pkt := append([]byte(nil), buf[:n]...)
		go func() {
			resp := s.handlePacket(pkt)
			if len(resp) > 0 {
				_, _ = s.udpConn.WriteToUDP(resp, remote)
			}
		}()
	}
}

func (s *Server) serveTCP() {
	for {
		conn, err := s.tcpLn.Accept()
		if err != nil {
			return
		}
		go func(c net.Conn) {
			defer c.Close()
			_ = c.SetDeadline(time.Now().Add(5 * time.Second))
			var lenBuf [2]byte
			if _, err := io.ReadFull(c, lenBuf[:]); err != nil {
				return
			}
			n := binary.BigEndian.Uint16(lenBuf[:])
			if n == 0 || n > 4096 {
				return
			}
			pkt := make([]byte, n)
			if _, err := io.ReadFull(c, pkt); err != nil {
				return
			}
			resp := s.handlePacket(pkt)
			if len(resp) > 0 {
				out := make([]byte, 2+len(resp))
				binary.BigEndian.PutUint16(out[:2], uint16(len(resp)))
				copy(out[2:], resp)
				_, _ = c.Write(out)
			}
		}(conn)
	}
}

func (s *Server) handlePacket(pkt []byte) []byte {
	qname, qtype, qend, err := parseDNSQuestion(pkt)
	if err != nil {
		return nil
	}
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()

	// Check fake-ip for A queries when enabled
	if qtype == 1 && s.fakeIP != nil {
		// Still block ad domains with NXDOMAIN
		if s.resolver != nil && s.resolver.blocker != nil {
			if v := s.resolver.blocker.Check(qname, false); v.Blocked {
				return buildDNSResponse(pkt, qend, 3, nil) // NXDOMAIN
			}
		}
		fip := net.ParseIP(s.fakeIP.IPForHost(qname)).To4()
		if fip != nil {
			return buildDNSResponse(pkt, qend, 0, []net.IP{fip})
		}
	}

	tr := s.resolver.Trace(ctx, qname)
	if tr.Blocked {
		return buildDNSResponse(pkt, qend, 3, nil) // NXDOMAIN
	}
	var addrs []net.IP
	for _, sIP := range tr.Resolved {
		ip := net.ParseIP(sIP)
		if ip == nil {
			continue
		}
		if qtype == 1 && ip.To4() != nil {
			addrs = append(addrs, ip.To4())
		} else if qtype == 28 && ip.To4() == nil && ip.To16() != nil {
			addrs = append(addrs, ip.To16())
		}
	}
	return buildDNSResponse(pkt, qend, 0, addrs)
}

// --- Minimal RFC 1035 wire encoder / decoder ---

func buildDNSQuery(host string, qtype uint16) ([]byte, error) {
	var id [2]byte
	_, _ = rand.Read(id[:])
	buf := bytes.NewBuffer(make([]byte, 0, 64))
	buf.Write(id[:])
	buf.Write([]byte{0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00})
	for _, label := range strings.Split(strings.TrimSuffix(host, "."), ".") {
		if len(label) == 0 || len(label) > 63 {
			return nil, fmt.Errorf("invalid DNS label in %q", host)
		}
		buf.WriteByte(byte(len(label)))
		buf.WriteString(label)
	}
	buf.WriteByte(0)
	_ = binary.Write(buf, binary.BigEndian, qtype)
	_ = binary.Write(buf, binary.BigEndian, uint16(1)) // IN
	return buf.Bytes(), nil
}

func parseDNSQuestion(pkt []byte) (string, uint16, int, error) {
	if len(pkt) < 12 {
		return "", 0, 0, fmt.Errorf("short DNS packet")
	}
	qdCount := binary.BigEndian.Uint16(pkt[4:6])
	if qdCount < 1 {
		return "", 0, 0, fmt.Errorf("no question")
	}
	name, offset, err := readDNSName(pkt, 12)
	if err != nil || offset+4 > len(pkt) {
		return "", 0, 0, fmt.Errorf("bad question")
	}
	qtype := binary.BigEndian.Uint16(pkt[offset : offset+2])
	return strings.ToLower(name), qtype, offset + 4, nil
}

func readDNSName(pkt []byte, offset int) (string, int, error) {
	var labels []string
	jumped := false
	origEnd := offset
	for hops := 0; hops < 64; hops++ {
		if offset >= len(pkt) {
			return "", 0, fmt.Errorf("truncated name")
		}
		l := int(pkt[offset])
		if l == 0 {
			if !jumped {
				origEnd = offset + 1
			}
			return strings.Join(labels, "."), origEnd, nil
		}
		if l&0xC0 == 0xC0 {
			if offset+1 >= len(pkt) {
				return "", 0, fmt.Errorf("truncated pointer")
			}
			ptr := int(binary.BigEndian.Uint16(pkt[offset:offset+2]) & 0x3FFF)
			if !jumped {
				origEnd = offset + 2
				jumped = true
			}
			offset = ptr
			continue
		}
		offset++
		if offset+l > len(pkt) {
			return "", 0, fmt.Errorf("truncated label")
		}
		labels = append(labels, string(pkt[offset:offset+l]))
		offset += l
	}
	return "", 0, fmt.Errorf("DNS compression loop")
}

func parseDNSAnswerIPs(pkt []byte) ([]string, time.Duration, error) {
	if len(pkt) < 12 {
		return nil, 0, fmt.Errorf("short DNS response")
	}
	rcode := pkt[3] & 0x0F
	if rcode != 0 {
		return nil, 0, fmt.Errorf("DNS rcode %d", rcode)
	}
	qdCount := int(binary.BigEndian.Uint16(pkt[4:6]))
	anCount := int(binary.BigEndian.Uint16(pkt[6:8]))
	off := 12
	for i := 0; i < qdCount; i++ {
		_, next, err := readDNSName(pkt, off)
		if err != nil || next+4 > len(pkt) {
			return nil, 0, fmt.Errorf("malformed DNS question")
		}
		off = next + 4
	}
	var ips []string
	minTTL := uint32(300)
	for i := 0; i < anCount; i++ {
		_, next, err := readDNSName(pkt, off)
		if err != nil || next+10 > len(pkt) {
			break
		}
		rtype := binary.BigEndian.Uint16(pkt[next : next+2])
		ttl := binary.BigEndian.Uint32(pkt[next+4 : next+8])
		rdlen := int(binary.BigEndian.Uint16(pkt[next+8 : next+10]))
		rdataStart := next + 10
		if rdataStart+rdlen > len(pkt) {
			break
		}
		if rtype == 1 && rdlen == 4 {
			ips = append(ips, net.IP(pkt[rdataStart:rdataStart+4]).String())
			if ttl > 0 && ttl < minTTL {
				minTTL = ttl
			}
		} else if rtype == 28 && rdlen == 16 {
			ips = append(ips, net.IP(pkt[rdataStart:rdataStart+16]).String())
			if ttl > 0 && ttl < minTTL {
				minTTL = ttl
			}
		}
		off = rdataStart + rdlen
	}
	return ips, time.Duration(minTTL) * time.Second, nil
}

func buildDNSResponse(req []byte, qend int, rcode byte, addrs []net.IP) []byte {
	out := bytes.NewBuffer(make([]byte, 0, qend+len(addrs)*28))
	// Copy header + question
	hdr := append([]byte(nil), req[:12]...)
	hdr[2] = 0x81 // QR=1, RD=1
	hdr[3] = 0x80 | (rcode & 0x0F)
	binary.BigEndian.PutUint16(hdr[4:6], 1)
	binary.BigEndian.PutUint16(hdr[6:8], uint16(len(addrs)))
	binary.BigEndian.PutUint16(hdr[8:10], 0)
	binary.BigEndian.PutUint16(hdr[10:12], 0)
	out.Write(hdr)
	out.Write(req[12:qend])
	for _, ip := range addrs {
		// Name pointer to offset 12 (0xC00C)
		out.Write([]byte{0xC0, 0x0C})
		if v4 := ip.To4(); v4 != nil {
			_ = binary.Write(out, binary.BigEndian, uint16(1))   // A
			_ = binary.Write(out, binary.BigEndian, uint16(1))   // IN
			_ = binary.Write(out, binary.BigEndian, uint32(60))  // TTL
			_ = binary.Write(out, binary.BigEndian, uint16(4))   // RDLEN
			out.Write(v4)
		} else if v6 := ip.To16(); v6 != nil {
			_ = binary.Write(out, binary.BigEndian, uint16(28)) // AAAA
			_ = binary.Write(out, binary.BigEndian, uint16(1))
			_ = binary.Write(out, binary.BigEndian, uint32(60))
			_ = binary.Write(out, binary.BigEndian, uint16(16))
			out.Write(v6)
		}
	}
	return out.Bytes()
}

func msSince(t time.Time) float64 {
	return float64(time.Since(t).Microseconds()) / 1000.0
}
