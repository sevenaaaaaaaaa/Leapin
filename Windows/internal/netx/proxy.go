package netx

import (
	"bufio"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/policy"
)

// FlowSink receives real-time connection lifecycle events.
type FlowSink func(event core.FlowEvent)

// FlowTracker maintains active and recent connections and cumulative counters.
type FlowTracker struct {
	mu           sync.RWMutex
	active       map[string]*core.FlowEvent
	history      []core.FlowEvent
	maxHistory   int
	sinks        []FlowSink
	totalIn      atomic.Int64
	totalOut     atomic.Int64
	blockedCount atomic.Int64
	proxiedCount atomic.Int64
	directCount  atomic.Int64
	seq          atomic.Uint64
}

func NewFlowTracker(maxHistory int) *FlowTracker {
	if maxHistory <= 0 {
		maxHistory = 500
	}
	return &FlowTracker{
		active:     make(map[string]*core.FlowEvent),
		maxHistory: maxHistory,
	}
}

func (f *FlowTracker) Subscribe(sink FlowSink) {
	f.mu.Lock()
	f.sinks = append(f.sinks, sink)
	f.mu.Unlock()
}

func (f *FlowTracker) NextID() string {
	n := f.seq.Add(1)
	return fmt.Sprintf("f-%d-%d", time.Now().UnixMilli(), n)
}

func (f *FlowTracker) Record(ev core.FlowEvent) {
	f.mu.Lock()
	switch ev.Phase {
	case "open":
		cp := ev
		f.active[ev.ID] = &cp
		if ev.Outbound == "DIRECT" {
			f.directCount.Add(1)
		} else if ev.Outbound != "REJECT" {
			f.proxiedCount.Add(1)
		}
	case "blocked":
		f.blockedCount.Add(1)
		f.appendHistoryLocked(ev)
	case "close":
		delete(f.active, ev.ID)
		f.appendHistoryLocked(ev)
	}
	sinks := append([]FlowSink(nil), f.sinks...)
	f.mu.Unlock()

	for _, s := range sinks {
		s(ev)
	}
}

func (f *FlowTracker) AddBytes(id string, inBytes, outBytes int64) {
	if inBytes > 0 {
		f.totalIn.Add(inBytes)
	}
	if outBytes > 0 {
		f.totalOut.Add(outBytes)
	}
	f.mu.Lock()
	if cur, ok := f.active[id]; ok {
		cur.BytesIn += inBytes
		cur.BytesOut += outBytes
	}
	f.mu.Unlock()
}

func (f *FlowTracker) appendHistoryLocked(ev core.FlowEvent) {
	f.history = append(f.history, ev)
	if len(f.history) > f.maxHistory {
		f.history = f.history[len(f.history)-f.maxHistory:]
	}
}

func (f *FlowTracker) ActiveCount() int {
	f.mu.RLock()
	defer f.mu.RUnlock()
	return len(f.active)
}

func (f *FlowTracker) Totals() (bytesIn, bytesOut, blocked, proxied, direct int64) {
	return f.totalIn.Load(), f.totalOut.Load(), f.blockedCount.Load(), f.proxiedCount.Load(), f.directCount.Load()
}

func (f *FlowTracker) Snapshot(limit int) []core.FlowEvent {
	f.mu.RLock()
	defer f.mu.RUnlock()
	if limit <= 0 {
		limit = 50
	}
	out := make([]core.FlowEvent, 0, limit)
	for _, ev := range f.active {
		out = append(out, *ev)
	}
	for i := len(f.history) - 1; i >= 0 && len(out) < limit; i-- {
		out = append(out, f.history[i])
	}
	if len(out) > limit {
		out = out[:limit]
	}
	return out
}

// CaptureStore retains recent HTTP / blocked requests and exports redacted HAR 1.2 JSON.
type CaptureStore struct {
	mu      sync.RWMutex
	enabled atomic.Bool
	items   []core.CapturedRequest
	max     int
}

func NewCaptureStore(max int) *CaptureStore {
	if max <= 0 {
		max = 300
	}
	c := &CaptureStore{max: max}
	c.enabled.Store(true)
	return c
}

func (c *CaptureStore) SetEnabled(v bool) { c.enabled.Store(v) }
func (c *CaptureStore) Enabled() bool     { return c.enabled.Load() }

func (c *CaptureStore) Add(req core.CapturedRequest) {
	if !c.enabled.Load() {
		return
	}
	req.URL = core.RedactString(req.URL)
	req.RequestHeaders = core.RedactHeaders(req.RequestHeaders)
	req.ResponseHeaders = core.RedactHeaders(req.ResponseHeaders)
	c.mu.Lock()
	c.items = append(c.items, req)
	if len(c.items) > c.max {
		c.items = c.items[len(c.items)-c.max:]
	}
	c.mu.Unlock()
}

func (c *CaptureStore) List(limit int) []core.CapturedRequest {
	c.mu.RLock()
	defer c.mu.RUnlock()
	if limit <= 0 || limit > len(c.items) {
		limit = len(c.items)
	}
	out := make([]core.CapturedRequest, 0, limit)
	for i := len(c.items) - 1; i >= 0 && len(out) < limit; i-- {
		out = append(out, c.items[i])
	}
	return out
}

func (c *CaptureStore) Clear() {
	c.mu.Lock()
	c.items = nil
	c.mu.Unlock()
}

func (c *CaptureStore) ExportHAR() ([]byte, error) {
	items := c.List(c.max)
	type harKV struct {
		Name  string `json:"name"`
		Value string `json:"value"`
	}
	entries := make([]map[string]any, 0, len(items))
	for _, it := range items {
		reqH := make([]harKV, 0, len(it.RequestHeaders))
		for k, v := range it.RequestHeaders {
			reqH = append(reqH, harKV{Name: k, Value: v})
		}
		respH := make([]harKV, 0, len(it.ResponseHeaders))
		for k, v := range it.ResponseHeaders {
			respH = append(respH, harKV{Name: k, Value: v})
		}
		entries = append(entries, map[string]any{
			"startedDateTime": time.UnixMilli(it.TimestampMs).UTC().Format(time.RFC3339Nano),
			"time":            it.DurationMs,
			"request": map[string]any{
				"method":      it.Method,
				"url":         it.URL,
				"httpVersion": "HTTP/1.1",
				"headers":     reqH,
				"headersSize": -1,
				"bodySize":    it.BytesOut,
			},
			"response": map[string]any{
				"status":      it.StatusCode,
				"statusText":  http.StatusText(it.StatusCode),
				"httpVersion": "HTTP/1.1",
				"headers":     respH,
				"headersSize": -1,
				"bodySize":    it.BytesIn,
			},
			"cache":   map[string]any{},
			"timings": map[string]any{"send": 0, "wait": it.DurationMs, "receive": 0},
		})
	}
	har := map[string]any{
		"log": map[string]any{
			"version": "1.2",
			"creator": map[string]any{"name": "Leapin Windows", "version": core.Version},
			"entries": entries,
		},
	}
	return json.MarshalIndent(har, "", "  ")
}

// ProxyOptions configures a proxy listener.
type ProxyOptions struct {
	Port         uint16
	AllowLAN     bool
	EnableHTTP   bool
	EnableSOCKS5 bool
}

// ProxyServer accepts HTTP/HTTPS CONNECT and SOCKS5 connections and routes them through RuleEngine.
type ProxyServer struct {
	opts    ProxyOptions
	dialer  *OutboundDialer
	flows   *FlowTracker
	capture *CaptureStore

	routerMu sync.RWMutex
	router   *policy.RuleEngine

	mu        sync.Mutex
	ln        net.Listener
	boundPort int
	running   bool
}

func NewProxyServer(opts ProxyOptions, router *policy.RuleEngine, dialer *OutboundDialer, flows *FlowTracker, capture *CaptureStore) *ProxyServer {
	return &ProxyServer{
		opts:    opts,
		router:  router,
		dialer:  dialer,
		flows:   flows,
		capture: capture,
	}
}

func (s *ProxyServer) SetRouter(router *policy.RuleEngine) {
	s.routerMu.Lock()
	s.router = router
	s.routerMu.Unlock()
}

func (s *ProxyServer) getRouter() *policy.RuleEngine {
	s.routerMu.RLock()
	defer s.routerMu.RUnlock()
	return s.router
}

func (s *ProxyServer) Start() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.running {
		return nil
	}
	host := "127.0.0.1"
	if s.opts.AllowLAN {
		host = "0.0.0.0"
	}
	addr := net.JoinHostPort(host, strconv.Itoa(int(s.opts.Port)))
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		return err
	}
	s.ln = ln
	s.boundPort = ln.Addr().(*net.TCPAddr).Port
	s.running = true
	go s.acceptLoop(ln)
	core.Log.Info("proxy", "listening on %s (http=%v socks5=%v)", ln.Addr().String(), s.opts.EnableHTTP, s.opts.EnableSOCKS5)
	return nil
}

func (s *ProxyServer) Stop() {
	s.mu.Lock()
	ln := s.ln
	s.ln = nil
	s.running = false
	s.boundPort = 0
	s.mu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

func (s *ProxyServer) Port() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.boundPort
}

func (s *ProxyServer) IsRunning() bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.running
}

func (s *ProxyServer) acceptLoop(ln net.Listener) {
	for {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		go s.serve(conn)
	}
}

func (s *ProxyServer) serve(client net.Conn) {
	defer client.Close()
	if tc, ok := client.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}
	_ = client.SetReadDeadline(time.Now().Add(30 * time.Second))
	br := bufio.NewReaderSize(client, 16*1024)
	first, err := br.Peek(1)
	if err != nil || len(first) == 0 {
		return
	}
	_ = client.SetReadDeadline(time.Time{})

	if first[0] == 0x05 {
		if !s.opts.EnableSOCKS5 {
			return
		}
		s.handleSOCKS5(client, br)
		return
	}
	if !s.opts.EnableHTTP {
		return
	}
	s.handleHTTP(client, br)
}

func (s *ProxyServer) handleSOCKS5(client net.Conn, br *bufio.Reader) {
	var head [2]byte
	if _, err := io.ReadFull(br, head[:]); err != nil || head[0] != 0x05 {
		return
	}
	methods := make([]byte, head[1])
	if _, err := io.ReadFull(br, methods); err != nil {
		return
	}
	// Reply: no auth required
	if _, err := client.Write([]byte{0x05, 0x00}); err != nil {
		return
	}

	var reqHead [4]byte
	if _, err := io.ReadFull(br, reqHead[:]); err != nil {
		return
	}
	if reqHead[0] != 0x05 || reqHead[1] != 0x01 {
		_, _ = client.Write([]byte{0x05, 0x07, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	var host string
	switch reqHead[3] {
	case 0x01:
		var ip [4]byte
		if _, err := io.ReadFull(br, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	case 0x03:
		l, err := br.ReadByte()
		if err != nil {
			return
		}
		buf := make([]byte, l)
		if _, err := io.ReadFull(br, buf); err != nil {
			return
		}
		host = string(buf)
	case 0x04:
		var ip [16]byte
		if _, err := io.ReadFull(br, ip[:]); err != nil {
			return
		}
		host = net.IP(ip[:]).String()
	default:
		_, _ = client.Write([]byte{0x05, 0x08, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		return
	}
	var portBuf [2]byte
	if _, err := io.ReadFull(br, portBuf[:]); err != nil {
		return
	}
	port := uint16(portBuf[0])<<8 | uint16(portBuf[1])

	decision := s.decide(client, host, port)
	id := s.flows.NextID()
	started := time.Now()

	if decision.IsBlocked {
		_, _ = client.Write([]byte{0x05, 0x02, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		s.recordBlocked(id, started, host, port, decision, "SOCKS5", fmt.Sprintf("socks5://%s:%d", host, port), nil)
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	upstream, err := s.dialer.Connect(ctx, decision.Outbound, host, port)
	cancel()
	if err != nil {
		_, _ = client.Write([]byte{0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0})
		core.Log.Warn("proxy", "socks5 dial %s:%d via %s failed: %v", host, port, decision.Outbound.Name, err)
		return
	}
	defer upstream.Close()

	if _, err := client.Write([]byte{0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0}); err != nil {
		return
	}
	s.pumpTracked(id, started, host, port, decision, &bufferedConn{Conn: client, r: br}, upstream)
}

func (s *ProxyServer) handleHTTP(client net.Conn, br *bufio.Reader) {
	req, err := http.ReadRequest(br)
	if err != nil {
		return
	}
	started := time.Now()
	id := s.flows.NextID()

	if strings.EqualFold(req.Method, http.MethodConnect) {
		host, port := splitHostPortDefault(req.Host, 443)
		decision := s.decide(client, host, port)
		if decision.IsBlocked {
			_, _ = client.Write([]byte("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
			s.recordBlocked(id, started, host, port, decision, "CONNECT", "https://"+req.Host, flattenHeaders(req.Header))
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		upstream, err := s.dialer.Connect(ctx, decision.Outbound, host, port)
		cancel()
		if err != nil {
			_, _ = client.Write([]byte("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
			core.Log.Warn("proxy", "CONNECT %s:%d via %s failed: %v", host, port, decision.Outbound.Name, err)
			return
		}
		defer upstream.Close()
		if _, err := client.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n")); err != nil {
			return
		}
		s.pumpTracked(id, started, host, port, decision, &bufferedConn{Conn: client, r: br}, upstream)
		return
	}

	// Plain HTTP proxy request
	hostStr := req.URL.Host
	if hostStr == "" {
		hostStr = req.Host
	}
	host, port := splitHostPortDefault(hostStr, 80)
	fullURL := req.URL.String()
	if !strings.HasPrefix(fullURL, "http://") && !strings.HasPrefix(fullURL, "https://") {
		fullURL = "http://" + hostStr + req.URL.RequestURI()
	}

	decision := s.decide(client, host, port)
	if decision.IsBlocked {
		_, _ = client.Write([]byte("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: 17\r\nConnection: close\r\n\r\nBlocked by Leapin"))
		s.recordBlocked(id, started, host, port, decision, req.Method, fullURL, flattenHeaders(req.Header))
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	upstream, err := s.dialer.Connect(ctx, decision.Outbound, host, port)
	cancel()
	if err != nil {
		_, _ = client.Write([]byte("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
		core.Log.Warn("proxy", "HTTP %s %s via %s failed: %v", req.Method, fullURL, decision.Outbound.Name, err)
		return
	}
	defer upstream.Close()

	s.flows.Record(core.FlowEvent{
		ID:           id,
		TimestampMs:  float64(started.UnixMilli()),
		Phase:        "open",
		Host:         host,
		Port:         int(port),
		Network:      "tcp",
		Policy:       decision.Policy,
		MatchedRule:  decision.MatchedRule,
		Outbound:     decision.Outbound.Name,
		ChainSummary: decision.ChainSummary,
	})

	// Convert proxy-form request to origin-form
	outReq := req.Clone(context.Background())
	outReq.RequestURI = ""
	outReq.URL.Scheme = ""
	outReq.URL.Host = ""
	outReq.Header.Del("Proxy-Connection")
	outReq.Header.Del("Proxy-Authorization")
	outReq.Header.Set("Connection", "close")

	cwOut := &countingWriter{w: upstream}
	if err := outReq.Write(cwOut); err != nil {
		return
	}
	upBR := bufio.NewReaderSize(upstream, 16*1024)
	resp, err := http.ReadResponse(upBR, outReq)
	if err != nil {
		return
	}
	defer resp.Body.Close()

	cwIn := &countingWriter{w: client}
	_ = resp.Write(cwIn)

	s.flows.AddBytes(id, cwIn.n, cwOut.n)
	dur := float64(time.Since(started).Microseconds()) / 1000.0
	s.flows.Record(core.FlowEvent{
		ID:           id,
		TimestampMs:  float64(time.Now().UnixMilli()),
		Phase:        "close",
		Host:         host,
		Port:         int(port),
		Network:      "tcp",
		Policy:       decision.Policy,
		MatchedRule:  decision.MatchedRule,
		Outbound:     decision.Outbound.Name,
		BytesIn:      cwIn.n,
		BytesOut:     cwOut.n,
		DurationMs:   dur,
		ChainSummary: decision.ChainSummary,
	})
	if s.capture != nil {
		s.capture.Add(core.CapturedRequest{
			ID:              id,
			TimestampMs:     started.UnixMilli(),
			Method:          req.Method,
			URL:             fullURL,
			Host:            host,
			StatusCode:      resp.StatusCode,
			RequestHeaders:  flattenHeaders(req.Header),
			ResponseHeaders: flattenHeaders(resp.Header),
			BytesIn:         cwIn.n,
			BytesOut:        cwOut.n,
			DurationMs:      dur,
			Policy:          decision.Policy,
			Outbound:        decision.Outbound.Name,
		})
	}
}

func (s *ProxyServer) decide(client net.Conn, host string, port uint16) core.RouteDecision {
	srcIP := ""
	if addr, ok := client.RemoteAddr().(*net.TCPAddr); ok {
		srcIP = addr.IP.String()
	}
	meta := core.ConnectionMeta{
		Host:     host,
		Port:     port,
		SourceIP: srcIP,
		Network:  "tcp",
	}
	if r := s.getRouter(); r != nil {
		return r.Decide(meta)
	}
	return core.RouteDecision{Policy: "DIRECT", MatchedRule: "FALLBACK,DIRECT", Outbound: core.DirectOutbound, ChainSummary: "DIRECT"}
}

func (s *ProxyServer) recordBlocked(id string, started time.Time, host string, port uint16, decision core.RouteDecision, method, fullURL string, headers map[string]string) {
	dur := float64(time.Since(started).Microseconds()) / 1000.0
	s.flows.Record(core.FlowEvent{
		ID:           id,
		TimestampMs:  float64(started.UnixMilli()),
		Phase:        "blocked",
		Host:         host,
		Port:         int(port),
		Network:      "tcp",
		Policy:       decision.Policy,
		MatchedRule:  decision.MatchedRule,
		Outbound:     "REJECT",
		BlockedBy:    decision.BlockedBy,
		DurationMs:   dur,
		ChainSummary: decision.ChainSummary,
	})
	if s.capture != nil {
		s.capture.Add(core.CapturedRequest{
			ID:             id,
			TimestampMs:    started.UnixMilli(),
			Method:         method,
			URL:            fullURL,
			Host:           host,
			StatusCode:     403,
			RequestHeaders: headers,
			DurationMs:     dur,
			Policy:         decision.Policy,
			Outbound:       "REJECT",
			Blocked:        true,
			BlockedBy:      decision.BlockedBy,
		})
	}
}

func (s *ProxyServer) pumpTracked(id string, started time.Time, host string, port uint16, decision core.RouteDecision, client, upstream net.Conn) {
	s.flows.Record(core.FlowEvent{
		ID:           id,
		TimestampMs:  float64(started.UnixMilli()),
		Phase:        "open",
		Host:         host,
		Port:         int(port),
		Network:      "tcp",
		Policy:       decision.Policy,
		MatchedRule:  decision.MatchedRule,
		Outbound:     decision.Outbound.Name,
		ChainSummary: decision.ChainSummary,
	})

	var bytesIn, bytesOut atomic.Int64
	var wg sync.WaitGroup
	wg.Add(2)

	// client -> upstream (out)
	go func() {
		defer wg.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rerr := client.Read(buf)
			if n > 0 {
				wn, werr := upstream.Write(buf[:n])
				if wn > 0 {
					bytesOut.Add(int64(wn))
					s.flows.AddBytes(id, 0, int64(wn))
				}
				if werr != nil {
					break
				}
			}
			if rerr != nil {
				break
			}
		}
		if cw, ok := upstream.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
	}()

	// upstream -> client (in)
	go func() {
		defer wg.Done()
		buf := make([]byte, 32*1024)
		for {
			n, rerr := upstream.Read(buf)
			if n > 0 {
				wn, werr := client.Write(buf[:n])
				if wn > 0 {
					bytesIn.Add(int64(wn))
					s.flows.AddBytes(id, int64(wn), 0)
				}
				if werr != nil {
					break
				}
			}
			if rerr != nil {
				break
			}
		}
		if cw, ok := client.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
	}()

	wg.Wait()
	s.flows.Record(core.FlowEvent{
		ID:           id,
		TimestampMs:  float64(time.Now().UnixMilli()),
		Phase:        "close",
		Host:         host,
		Port:         int(port),
		Network:      "tcp",
		Policy:       decision.Policy,
		MatchedRule:  decision.MatchedRule,
		Outbound:     decision.Outbound.Name,
		BytesIn:      bytesIn.Load(),
		BytesOut:     bytesOut.Load(),
		DurationMs:   float64(time.Since(started).Microseconds()) / 1000.0,
		ChainSummary: decision.ChainSummary,
	})
}

func splitHostPortDefault(raw string, def uint16) (string, uint16) {
	if h, p, err := net.SplitHostPort(raw); err == nil {
		if pv, err := strconv.Atoi(p); err == nil && pv > 0 && pv <= 65535 {
			return h, uint16(pv)
		}
		return h, def
	}
	return strings.Trim(raw, "[]"), def
}

func flattenHeaders(h http.Header) map[string]string {
	if len(h) == 0 {
		return nil
	}
	out := make(map[string]string, len(h))
	for k, vals := range h {
		out[k] = strings.Join(vals, ", ")
	}
	return out
}

type countingWriter struct {
	w io.Writer
	n int64
}

func (c *countingWriter) Write(p []byte) (int, error) {
	n, err := c.w.Write(p)
	c.n += int64(n)
	return n, err
}
