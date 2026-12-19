package control

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"io/fs"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/policy"
	"leapin.dev/windows/internal/runtime"
	"leapin.dev/windows/internal/sysproxy"
)

type AuditRecord struct {
	TimestampMs int64  `json:"timestampMs"`
	Method      string `json:"method"`
	Path        string `json:"path"`
	Action      string `json:"action"`
	Status      int    `json:"status"`
	Remote      string `json:"remote"`
	Allowed     bool   `json:"allowed"`
	TokenPrefix string `json:"tokenPrefix"`
	Detail      string `json:"detail"`
}

type sseEvent struct {
	Seq         int     `json:"seq"`
	TimestampMs float64 `json:"timestampMs"`
	Phase       string  `json:"phase"`
	Host        string  `json:"host"`
	Port        int     `json:"port"`
	Policy      string  `json:"policy"`
	MatchedRule string  `json:"matchedRule"`
	Outbound    string  `json:"outbound"`
	SourceApp   string  `json:"sourceApp"`
	BytesIn     int64   `json:"bytesIn"`
	BytesOut    int64   `json:"bytesOut"`
	DurationMs  float64 `json:"durationMs"`
	BlockedBy   string  `json:"blockedBy"`
}

// Server serves the /v1 control plane (100% wire-compatible with Leapin macOS/iOS/Android)
// as well as the embedded desktop Web UI under /ui/ and desktop management endpoints under /api/.
type Server struct {
	engine    *runtime.Engine
	token     string
	tokenPath string
	auditPath string
	allowLAN  bool
	port      uint16
	uiFS      fs.FS

	mu        sync.Mutex
	srv       *http.Server
	ln        net.Listener
	boundPort int
	auditMu   sync.Mutex

	sseMu      sync.Mutex
	lastSeq    int
	replay     []sseEvent
	sseClients map[chan sseEvent]struct{}
}

func NewServer(engine *runtime.Engine, port uint16, allowLAN bool, uiFS fs.FS) (*Server, error) {
	root := engine.Root()
	tokenPath := filepath.Join(root, "control-token")
	auditPath := filepath.Join(root, "control-audit.jsonl")

	tok, err := loadOrCreateToken(tokenPath)
	if err != nil {
		return nil, err
	}

	s := &Server{
		engine:     engine,
		token:      tok,
		tokenPath:  tokenPath,
		auditPath:  auditPath,
		allowLAN:   allowLAN,
		port:       port,
		uiFS:       uiFS,
		sseClients: make(map[chan sseEvent]struct{}),
	}

	engine.Flows().Subscribe(func(ev core.FlowEvent) {
		s.publishEvent(ev)
	})
	return s, nil
}

func loadOrCreateToken(path string) (string, error) {
	if raw, err := os.ReadFile(path); err == nil {
		t := strings.TrimSpace(string(raw))
		if len(t) >= 32 {
			return t, nil
		}
	}
	var buf [32]byte
	if _, err := rand.Read(buf[:]); err != nil {
		return "", err
	}
	tok := hex.EncodeToString(buf[:])
	if err := os.WriteFile(path, []byte(tok+"\n"), 0o600); err != nil {
		return "", err
	}
	return tok, nil
}

func (s *Server) Token() string     { return s.token }
func (s *Server) TokenPath() string { return s.tokenPath }

func (s *Server) Port() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.boundPort
}

func (s *Server) Start() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.ln != nil {
		return nil
	}
	host := "127.0.0.1"
	if s.allowLAN {
		host = "0.0.0.0"
	}
	ln, err := net.Listen("tcp", net.JoinHostPort(host, strconv.Itoa(int(s.port))))
	if err != nil {
		return err
	}
	s.ln = ln
	s.boundPort = ln.Addr().(*net.TCPAddr).Port
	s.engine.SetControlPort(s.boundPort)

	mux := http.NewServeMux()
	mux.HandleFunc("/", s.handleRoot)
	if s.uiFS != nil {
		mux.Handle("/ui/", http.StripPrefix("/ui/", http.FileServer(http.FS(s.uiFS))))
	}
	mux.HandleFunc("/v1/", s.handleV1)
	mux.HandleFunc("/api/", s.handleDesktopAPI)

	s.srv = &http.Server{
		Handler:           mux,
		ReadHeaderTimeout: 10 * time.Second,
	}
	go func() {
		_ = s.srv.Serve(ln)
	}()
	core.Log.Info("control", "control & UI server listening on %s", ln.Addr().String())
	return nil
}

func (s *Server) Stop() {
	s.mu.Lock()
	srv := s.srv
	ln := s.ln
	s.srv = nil
	s.ln = nil
	s.boundPort = 0
	s.mu.Unlock()
	if srv != nil {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		_ = srv.Shutdown(ctx)
		cancel()
	}
	if ln != nil {
		_ = ln.Close()
	}
}

func (s *Server) UIURL() string {
	return fmt.Sprintf("http://127.0.0.1:%d/ui/?token=%s", s.Port(), s.token)
}

func (s *Server) handleRoot(w http.ResponseWriter, r *http.Request) {
	if r.URL.Path == "/" {
		http.Redirect(w, r, "/ui/", http.StatusFound)
		return
	}
	http.NotFound(w, r)
}

func (s *Server) publishEvent(ev core.FlowEvent) {
	s.sseMu.Lock()
	s.lastSeq++
	se := sseEvent{
		Seq:         s.lastSeq,
		TimestampMs: ev.TimestampMs,
		Phase:       ev.Phase,
		Host:        ev.Host,
		Port:        ev.Port,
		Policy:      ev.Policy,
		MatchedRule: ev.MatchedRule,
		Outbound:    ev.Outbound,
		SourceApp:   ev.SourceApp,
		BytesIn:     ev.BytesIn,
		BytesOut:    ev.BytesOut,
		DurationMs:  ev.DurationMs,
		BlockedBy:   ev.BlockedBy,
	}
	s.replay = append(s.replay, se)
	if len(s.replay) > 500 {
		s.replay = s.replay[len(s.replay)-500:]
	}
	clients := make([]chan sseEvent, 0, len(s.sseClients))
	for ch := range s.sseClients {
		clients = append(clients, ch)
	}
	s.sseMu.Unlock()

	for _, ch := range clients {
		select {
		case ch <- se:
		default:
		}
	}
}

func (s *Server) authenticate(r *http.Request) (string, bool) {
	var presented string
	if auth := strings.TrimSpace(r.Header.Get("Authorization")); auth != "" {
		if strings.HasPrefix(strings.ToLower(auth), "bearer ") {
			presented = strings.TrimSpace(auth[7:])
		} else {
			presented = auth
		}
	}
	if presented == "" {
		presented = strings.TrimSpace(r.Header.Get("X-Leapin-Token"))
	}
	if presented == "" {
		presented = strings.TrimSpace(r.URL.Query().Get("token"))
	}
	if presented == "" {
		return "", false
	}
	ok := subtle.ConstantTimeCompare([]byte(presented), []byte(s.token)) == 1
	return presented, ok
}

func (s *Server) writeAudit(rec AuditRecord) {
	s.auditMu.Lock()
	defer s.auditMu.Unlock()
	if st, err := os.Stat(s.auditPath); err == nil && st.Size() > 5*1024*1024 {
		_ = os.Rename(s.auditPath, s.auditPath+".1")
	}
	f, err := os.OpenFile(s.auditPath, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	defer f.Close()
	if raw, err := json.Marshal(rec); err == nil {
		_, _ = f.Write(append(raw, '\n'))
	}
}

func (s *Server) readAudit(limit int) []AuditRecord {
	s.auditMu.Lock()
	defer s.auditMu.Unlock()
	f, err := os.Open(s.auditPath)
	if err != nil {
		return []AuditRecord{}
	}
	defer f.Close()
	var all []AuditRecord
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		var rec AuditRecord
		if json.Unmarshal(sc.Bytes(), &rec) == nil {
			all = append(all, rec)
		}
	}
	if limit <= 0 || limit > len(all) {
		limit = len(all)
	}
	out := make([]AuditRecord, 0, limit)
	for i := len(all) - 1; i >= len(all)-limit; i-- {
		out = append(out, all[i])
	}
	return out
}

// --- /v1 Control Plane (wire-compatible with macOS/iOS/Android) ---

func (s *Server) handleV1(w http.ResponseWriter, r *http.Request) {
	presented, ok := s.authenticate(r)
	prefix := presented
	if len(prefix) > 8 {
		prefix = prefix[:8]
	}
	if !ok {
		s.writeAudit(AuditRecord{
			TimestampMs: time.Now().UnixMilli(),
			Method:      r.Method,
			Path:        r.URL.Path,
			Action:      r.Method + " " + r.URL.Path,
			Status:      401,
			Remote:      r.RemoteAddr,
			Allowed:     false,
			TokenPrefix: prefix,
			Detail:      "unauthorized",
		})
		writeError(w, 401, "unauthorized", "missing or invalid control token")
		return
	}

	auditOK := func(status int, detail string) {
		s.writeAudit(AuditRecord{
			TimestampMs: time.Now().UnixMilli(),
			Method:      r.Method,
			Path:        r.URL.Path,
			Action:      r.Method + " " + r.URL.Path,
			Status:      status,
			Remote:      r.RemoteAddr,
			Allowed:     true,
			TokenPrefix: s.token[:8],
			Detail:      detail,
		})
	}

	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/v1/status":
		st := s.engine.StatusSnapshot()
		st["ok"] = true
		auditOK(200, fmt.Sprintf("engine=%v", st["engineState"]))
		writeJSON(w, 200, st)

	case r.Method == http.MethodGet && r.URL.Path == "/v1/connections":
		limit := queryInt(r, "limit", 50, 1000)
		conns := s.engine.Flows().Snapshot(limit)
		auditOK(200, fmt.Sprintf("count=%d", len(conns)))
		writeJSON(w, 200, map[string]any{"ok": true, "count": len(conns), "connections": conns})

	case r.Method == http.MethodGet && r.URL.Path == "/v1/policies":
		pols := s.engine.Policies()
		auditOK(200, fmt.Sprintf("count=%d", len(pols)))
		writeJSON(w, 200, map[string]any{"ok": true, "count": len(pols), "policies": pols})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/policies/select":
		var body struct {
			Group    string `json:"group"`
			Outbound string `json:"outbound"`
		}
		if err := decodeJSONBody(r, &body); err != nil || body.Group == "" || body.Outbound == "" {
			writeError(w, 400, "bad_request", "group and outbound are required")
			return
		}
		eff, err := s.engine.SelectPolicy(body.Group, body.Outbound)
		if err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		auditOK(200, fmt.Sprintf("group=%s outbound=%s", body.Group, body.Outbound))
		writeJSON(w, 200, map[string]any{
			"ok":        true,
			"group":     body.Group,
			"outbound":  body.Outbound,
			"effective": eff,
			"persisted": true,
		})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/reload":
		res, err := s.engine.Reload()
		if err != nil {
			writeError(w, 500, "reload_failed", err.Error())
			return
		}
		auditOK(200, fmt.Sprintf("rules=%d", res.RuleCount))
		writeJSON(w, 200, map[string]any{
			"ok":        true,
			"restarted": res.Restarted,
			"applied":   res.Applied,
			"skipped":   res.Skipped,
			"ruleCount": res.RuleCount,
			"elapsedMs": res.ElapsedMs,
		})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/explain":
		var body struct {
			Host string `json:"host"`
			Port int    `json:"port"`
		}
		if err := decodeJSONBody(r, &body); err != nil || strings.TrimSpace(body.Host) == "" {
			writeError(w, 400, "bad_request", "host is required")
			return
		}
		if body.Port <= 0 || body.Port > 65535 {
			body.Port = 443
		}
		dec := s.engine.Explain(body.Host, uint16(body.Port))
		auditOK(200, fmt.Sprintf("host=%s policy=%s", body.Host, dec.Policy))
		writeJSON(w, 200, map[string]any{
			"ok":           true,
			"host":         body.Host,
			"port":         body.Port,
			"policy":       dec.Policy,
			"matchedRule":  dec.MatchedRule,
			"trace":        dec.Trace,
			"chainSummary": dec.ChainSummary,
			"chainSteps":   dec.ChainSteps,
			"outbound":     dec.Outbound.Name,
			"isBlocked":    dec.IsBlocked,
			"diagnostics":  []any{},
		})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/dns/trace":
		var body struct {
			Host string `json:"host"`
		}
		if err := decodeJSONBody(r, &body); err != nil || strings.TrimSpace(body.Host) == "" {
			writeError(w, 400, "bad_request", "host is required")
			return
		}
		tr := s.engine.DNSTrace(r.Context(), body.Host)
		auditOK(200, fmt.Sprintf("host=%s source=%s", tr.Host, tr.Source))
		writeJSON(w, 200, map[string]any{"ok": true, "trace": tr})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/http/probe":
		var body struct {
			URL       string `json:"url"`
			TimeoutMs int    `json:"timeoutMs"`
		}
		if err := decodeJSONBody(r, &body); err != nil || strings.TrimSpace(body.URL) == "" {
			writeError(w, 400, "bad_request", "url is required")
			return
		}
		pr := s.engine.HTTPProbe(r.Context(), body.URL, body.TimeoutMs)
		auditOK(200, fmt.Sprintf("url=%s", body.URL))
		writeJSON(w, 200, map[string]any{"ok": true, "probe": pr})

	case r.Method == http.MethodGet && r.URL.Path == "/v1/nodes":
		nodes := s.engine.Nodes()
		auditOK(200, fmt.Sprintf("count=%d", len(nodes)))
		writeJSON(w, 200, map[string]any{"ok": true, "count": len(nodes), "nodes": nodes})

	case r.Method == http.MethodPost && r.URL.Path == "/v1/nodes/test":
		var body struct {
			Names []string `json:"names"`
		}
		_ = decodeJSONBody(r, &body)
		results := s.engine.TestNodes(r.Context(), body.Names)
		auditOK(200, fmt.Sprintf("count=%d", len(results)))
		writeJSON(w, 200, map[string]any{"ok": true, "count": len(results), "results": results})

	case r.Method == http.MethodGet && r.URL.Path == "/v1/audit":
		limit := queryInt(r, "limit", 100, 1000)
		recs := s.readAudit(limit)
		writeJSON(w, 200, map[string]any{"ok": true, "count": len(recs), "records": recs})

	case r.Method == http.MethodGet && r.URL.Path == "/v1/events":
		s.serveSSE(w, r)

	default:
		writeError(w, 404, "not_found", "unknown control path "+r.URL.Path)
	}
}

func (s *Server) serveSSE(w http.ResponseWriter, r *http.Request) {
	flusher, ok := w.(http.Flusher)
	if !ok {
		writeError(w, 500, "sse_unsupported", "streaming unsupported")
		return
	}
	since := queryInt(r, "since", 0, 1_000_000_000)

	w.Header().Set("Content-Type", "text/event-stream; charset=utf-8")
	w.Header().Set("Cache-Control", "no-cache, no-transform")
	w.Header().Set("Connection", "keep-alive")
	w.Header().Set("X-Accel-Buffering", "no")
	w.WriteHeader(200)
	flusher.Flush()

	ch := make(chan sseEvent, 128)
	s.sseMu.Lock()
	var replay []sseEvent
	for _, ev := range s.replay {
		if ev.Seq > since {
			replay = append(replay, ev)
		}
	}
	s.sseClients[ch] = struct{}{}
	s.sseMu.Unlock()

	defer func() {
		s.sseMu.Lock()
		delete(s.sseClients, ch)
		s.sseMu.Unlock()
	}()

	writeEv := func(ev sseEvent) bool {
		raw, err := json.Marshal(ev)
		if err != nil {
			return true
		}
		_, err = fmt.Fprintf(w, "id: %d\nevent: flow\ndata: %s\n\n", ev.Seq, raw)
		if err != nil {
			return false
		}
		flusher.Flush()
		return true
	}

	for _, ev := range replay {
		if !writeEv(ev) {
			return
		}
	}

	ticker := time.NewTicker(15 * time.Second)
	defer ticker.Stop()
	for {
		select {
		case <-r.Context().Done():
			return
		case ev := <-ch:
			if !writeEv(ev) {
				return
			}
		case <-ticker.C:
			if _, err := io.WriteString(w, ": ping\n\n"); err != nil {
				return
			}
			flusher.Flush()
		}
	}
}

// --- /api Desktop UI Endpoints ---

func (s *Server) handleDesktopAPI(w http.ResponseWriter, r *http.Request) {
	if _, ok := s.authenticate(r); !ok {
		writeError(w, 401, "unauthorized", "missing or invalid control token")
		return
	}

	switch {
	case r.Method == http.MethodGet && r.URL.Path == "/api/profile":
		writeJSON(w, 200, map[string]any{"ok": true, "profile": s.engine.Profile()})

	case r.Method == http.MethodPut && r.URL.Path == "/api/profile":
		var prof core.Profile
		if err := decodeJSONBody(r, &prof); err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		res, err := s.engine.UpdateProfile(prof)
		if err != nil {
			writeError(w, 500, "save_failed", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"ok": true, "reload": res})

	case r.Method == http.MethodPost && r.URL.Path == "/api/engine/toggle":
		var body struct {
			Running bool `json:"running"`
		}
		if err := decodeJSONBody(r, &body); err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		if body.Running {
			if err := s.engine.Start(); err != nil {
				writeError(w, 500, "start_failed", err.Error())
				return
			}
		} else {
			s.engine.Stop()
		}
		writeJSON(w, 200, map[string]any{"ok": true, "status": s.engine.StatusSnapshot()})

	case r.Method == http.MethodPost && r.URL.Path == "/api/sysproxy":
		var body struct {
			Enabled bool `json:"enabled"`
		}
		if err := decodeJSONBody(r, &body); err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		if err := s.engine.SetSystemProxy(body.Enabled); err != nil {
			writeError(w, 500, "sysproxy_failed", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"ok": true, "sysproxy": sysproxy.GetStatus(), "status": s.engine.StatusSnapshot()})

	case r.Method == http.MethodPost && r.URL.Path == "/api/import":
		var body struct {
			Name    string `json:"name"`
			Content string `json:"content"`
			Apply   bool   `json:"apply"`
		}
		if err := decodeJSONBody(r, &body); err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		rep, err := s.engine.ImportContent(body.Name, body.Content, body.Apply)
		if err != nil {
			writeError(w, 400, "import_failed", err.Error())
			return
		}
		writeJSON(w, 200, map[string]any{"ok": true, "report": rep, "applied": body.Apply})

	case r.Method == http.MethodGet && r.URL.Path == "/api/export":
		format := strings.ToLower(r.URL.Query().Get("format"))
		prof := s.engine.Profile()
		switch format {
		case "surge":
			w.Header().Set("Content-Type", "text/plain; charset=utf-8")
			_, _ = io.WriteString(w, policy.ExportSurge(prof))
		case "json":
			writeJSON(w, 200, prof)
		default:
			w.Header().Set("Content-Type", "text/yaml; charset=utf-8")
			_, _ = io.WriteString(w, policy.ExportClash(prof))
		}

	case r.Method == http.MethodPost && r.URL.Path == "/api/adblock/check":
		var body struct {
			Domain string `json:"domain"`
		}
		if err := decodeJSONBody(r, &body); err != nil || body.Domain == "" {
			writeError(w, 400, "bad_request", "domain is required")
			return
		}
		writeJSON(w, 200, map[string]any{"ok": true, "verdict": s.engine.CheckAdBlock(body.Domain)})

	case r.Method == http.MethodGet && r.URL.Path == "/api/captures":
		limit := queryInt(r, "limit", 100, 300)
		writeJSON(w, 200, map[string]any{"ok": true, "enabled": s.engine.Capture().Enabled(), "items": s.engine.Capture().List(limit)})

	case r.Method == http.MethodDelete && r.URL.Path == "/api/captures":
		s.engine.Capture().Clear()
		writeJSON(w, 200, map[string]any{"ok": true})

	case r.Method == http.MethodGet && r.URL.Path == "/api/captures/har":
		har, err := s.engine.Capture().ExportHAR()
		if err != nil {
			writeError(w, 500, "har_failed", err.Error())
			return
		}
		w.Header().Set("Content-Type", "application/json; charset=utf-8")
		w.Header().Set("Content-Disposition", `attachment; filename="leapin-capture.har"`)
		_, _ = w.Write(har)

	case r.Method == http.MethodGet && r.URL.Path == "/api/logs":
		limit := queryInt(r, "limit", 100, 500)
		writeJSON(w, 200, map[string]any{"ok": true, "entries": core.Log.Recent(limit)})

	case r.Method == http.MethodGet && r.URL.Path == "/api/tools":
		writeJSON(w, 200, map[string]any{"ok": true, "tools": s.engine.DiscoverTools()})

	case r.Method == http.MethodGet && r.URL.Path == "/api/pairing":
		writeJSON(w, 200, map[string]any{
			"ok":          true,
			"device":      s.engine.Identity(),
			"controlPort": s.Port(),
			"allowLAN":    s.allowLAN,
			"lanIPs":      runtime.LocalLANIPs(),
			"token":       s.token,
		})

	case r.Method == http.MethodPost && r.URL.Path == "/api/autostart":
		var body struct {
			Enabled bool `json:"enabled"`
		}
		if err := decodeJSONBody(r, &body); err != nil {
			writeError(w, 400, "bad_request", err.Error())
			return
		}
		exe, _ := os.Executable()
		if err := sysproxy.SetAutoStart(body.Enabled, exe); err != nil {
			writeError(w, 500, "autostart_failed", err.Error())
			return
		}
		prof := s.engine.Profile()
		prof.General.AutoLaunchAtLogin = body.Enabled
		_, _ = s.engine.UpdateProfile(prof)
		writeJSON(w, 200, map[string]any{"ok": true, "enabled": body.Enabled})

	default:
		writeError(w, 404, "not_found", "unknown desktop API path "+r.URL.Path)
	}
}

func decodeJSONBody(r *http.Request, dst any) error {
	defer r.Body.Close()
	return json.NewDecoder(io.LimitReader(r.Body, 2<<20)).Decode(dst)
}

func queryInt(r *http.Request, key string, def, maxVal int) int {
	v, err := strconv.Atoi(r.URL.Query().Get(key))
	if err != nil || v <= 0 {
		return def
	}
	if v > maxVal {
		return maxVal
	}
	return v
}

func writeJSON(w http.ResponseWriter, status int, v any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(v)
}

func writeError(w http.ResponseWriter, status int, code, msg string) {
	writeJSON(w, status, map[string]any{
		"ok":    false,
		"error": map[string]string{"code": code, "message": msg},
	})
}
