package netx

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"leapin.dev/windows/internal/core"
	"leapin.dev/windows/internal/dns"
)

// OutboundDialer establishes connections via DIRECT, HTTP, SOCKS5, Shadowsocks AEAD, or Trojan.
type OutboundDialer struct {
	Resolver *dns.Resolver
	Timeout  time.Duration
}

func NewOutboundDialer(resolver *dns.Resolver) *OutboundDialer {
	return &OutboundDialer{Resolver: resolver, Timeout: 12 * time.Second}
}

func (d *OutboundDialer) Connect(ctx context.Context, ob core.OutboundConfig, targetHost string, targetPort uint16) (net.Conn, error) {
	switch ob.Type {
	case core.OutboundReject:
		return nil, errors.New("connection rejected by policy")
	case core.OutboundDirect:
		return d.dialTCP(ctx, targetHost, targetPort)
	case core.OutboundHTTP:
		return d.dialHTTPProxy(ctx, ob, targetHost, targetPort)
	case core.OutboundSOCKS5:
		return d.dialSOCKS5Proxy(ctx, ob, targetHost, targetPort)
	case core.OutboundShadowsocks:
		return d.dialShadowsocks(ctx, ob, targetHost, targetPort)
	case core.OutboundTrojan:
		return d.dialTrojan(ctx, ob, targetHost, targetPort)
	default:
		return nil, fmt.Errorf("outbound %q protocol %q requires managed kernel (e.g. mihomo)", ob.Name, ob.Type)
	}
}

func (d *OutboundDialer) dialTCP(ctx context.Context, host string, port uint16) (net.Conn, error) {
	timeout := d.Timeout
	if timeout <= 0 {
		timeout = 12 * time.Second
	}
	dialHost := host
	if net.ParseIP(host) == nil && d.Resolver != nil {
		if ips, err := d.Resolver.Resolve(ctx, host); err == nil && len(ips) > 0 {
			dialHost = ips[0]
		}
	}
	nd := &net.Dialer{Timeout: timeout, KeepAlive: 30 * time.Second}
	conn, err := nd.DialContext(ctx, "tcp", net.JoinHostPort(dialHost, strconv.Itoa(int(port))))
	if err != nil {
		return nil, err
	}
	if tc, ok := conn.(*net.TCPConn); ok {
		_ = tc.SetNoDelay(true)
	}
	return conn, nil
}

func (d *OutboundDialer) dialHTTPProxy(ctx context.Context, ob core.OutboundConfig, host string, port uint16) (net.Conn, error) {
	conn, err := d.dialTCP(ctx, ob.Host, ob.Port)
	if err != nil {
		return nil, err
	}
	if ob.TLS {
		sni := ob.SNI
		if sni == "" {
			sni = ob.Host
		}
		tconn := tls.Client(conn, &tls.Config{ServerName: sni, InsecureSkipVerify: ob.SkipCertVerify})
		if err := tconn.HandshakeContext(ctx); err != nil {
			conn.Close()
			return nil, err
		}
		conn = tconn
	}
	target := net.JoinHostPort(host, strconv.Itoa(int(port)))
	var req strings.Builder
	fmt.Fprintf(&req, "CONNECT %s HTTP/1.1\r\nHost: %s\r\n", target, target)
	if ob.Username != "" || ob.Password != "" {
		cred := base64.StdEncoding.EncodeToString([]byte(ob.Username + ":" + ob.Password))
		fmt.Fprintf(&req, "Proxy-Authorization: Basic %s\r\n", cred)
	}
	req.WriteString("\r\n")
	if _, err := conn.Write([]byte(req.String())); err != nil {
		conn.Close()
		return nil, err
	}
	br := bufio.NewReader(conn)
	statusLine, err := br.ReadString('\n')
	if err != nil {
		conn.Close()
		return nil, err
	}
	if !strings.Contains(statusLine, " 200") {
		conn.Close()
		return nil, fmt.Errorf("upstream HTTP proxy rejected CONNECT: %s", strings.TrimSpace(statusLine))
	}
	for {
		line, err := br.ReadString('\n')
		if err != nil {
			conn.Close()
			return nil, err
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	if br.Buffered() > 0 {
		return &bufferedConn{Conn: conn, r: br}, nil
	}
	return conn, nil
}

func (d *OutboundDialer) dialSOCKS5Proxy(ctx context.Context, ob core.OutboundConfig, host string, port uint16) (net.Conn, error) {
	conn, err := d.dialTCP(ctx, ob.Host, ob.Port)
	if err != nil {
		return nil, err
	}
	hasAuth := ob.Username != "" || ob.Password != ""
	var greet []byte
	if hasAuth {
		greet = []byte{0x05, 0x02, 0x00, 0x02}
	} else {
		greet = []byte{0x05, 0x01, 0x00}
	}
	if _, err := conn.Write(greet); err != nil {
		conn.Close()
		return nil, err
	}
	var resp [2]byte
	if _, err := io.ReadFull(conn, resp[:]); err != nil {
		conn.Close()
		return nil, err
	}
	if resp[0] != 0x05 {
		conn.Close()
		return nil, errors.New("upstream SOCKS5 invalid version")
	}
	if resp[1] == 0x02 {
		if !hasAuth {
			conn.Close()
			return nil, errors.New("upstream SOCKS5 requires credentials")
		}
		u := []byte(ob.Username)
		p := []byte(ob.Password)
		authReq := make([]byte, 0, 3+len(u)+len(p))
		authReq = append(authReq, 0x01, byte(len(u)))
		authReq = append(authReq, u...)
		authReq = append(authReq, byte(len(p)))
		authReq = append(authReq, p...)
		if _, err := conn.Write(authReq); err != nil {
			conn.Close()
			return nil, err
		}
		var authResp [2]byte
		if _, err := io.ReadFull(conn, authResp[:]); err != nil || authResp[1] != 0x00 {
			conn.Close()
			return nil, errors.New("upstream SOCKS5 auth failed")
		}
	} else if resp[1] != 0x00 {
		conn.Close()
		return nil, fmt.Errorf("upstream SOCKS5 rejected auth method 0x%02x", resp[1])
	}

	addrBytes, err := encodeSOCKS5Address(host, port)
	if err != nil {
		conn.Close()
		return nil, err
	}
	req := append([]byte{0x05, 0x01, 0x00}, addrBytes...)
	if _, err := conn.Write(req); err != nil {
		conn.Close()
		return nil, err
	}
	var head [4]byte
	if _, err := io.ReadFull(conn, head[:]); err != nil {
		conn.Close()
		return nil, err
	}
	if head[1] != 0x00 {
		conn.Close()
		return nil, fmt.Errorf("upstream SOCKS5 connect error 0x%02x", head[1])
	}
	switch head[3] {
	case 0x01:
		_, err = io.CopyN(io.Discard, conn, 4+2)
	case 0x03:
		var l [1]byte
		if _, err = io.ReadFull(conn, l[:]); err == nil {
			_, err = io.CopyN(io.Discard, conn, int64(l[0])+2)
		}
	case 0x04:
		_, err = io.CopyN(io.Discard, conn, 16+2)
	default:
		err = errors.New("upstream SOCKS5 unknown atyp")
	}
	if err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

func (d *OutboundDialer) dialTrojan(ctx context.Context, ob core.OutboundConfig, host string, port uint16) (net.Conn, error) {
	rawConn, err := d.dialTCP(ctx, ob.Host, ob.Port)
	if err != nil {
		return nil, err
	}
	sni := ob.SNI
	if sni == "" {
		sni = ob.Host
	}
	tconn := tls.Client(rawConn, &tls.Config{
		ServerName:         sni,
		InsecureSkipVerify: ob.SkipCertVerify,
	})
	if err := tconn.HandshakeContext(ctx); err != nil {
		rawConn.Close()
		return nil, err
	}
	addrBytes, err := encodeSOCKS5Address(host, port)
	if err != nil {
		tconn.Close()
		return nil, err
	}
	sum := sha256.Sum224([]byte(ob.Password))
	hashHex := hex.EncodeToString(sum[:])
	head := make([]byte, 0, len(hashHex)+2+1+len(addrBytes)+2)
	head = append(head, []byte(hashHex)...)
	head = append(head, '\r', '\n', 0x01)
	head = append(head, addrBytes...)
	head = append(head, '\r', '\n')
	if _, err := tconn.Write(head); err != nil {
		tconn.Close()
		return nil, err
	}
	return tconn, nil
}

// --- Shadowsocks AEAD (SIP004) ---

type ssCipherSpec struct {
	keyLen  int
	saltLen int
	make    func(key []byte) (cipher.AEAD, error)
}

func lookupSSCipher(name string) (ssCipherSpec, error) {
	norm := strings.ToLower(strings.TrimSpace(name))
	norm = strings.TrimPrefix(norm, "aead_")
	norm = strings.ReplaceAll(norm, "_", "-")
	switch norm {
	case "aes-256-gcm":
		return ssCipherSpec{keyLen: 32, saltLen: 32, make: func(k []byte) (cipher.AEAD, error) {
			b, err := aes.NewCipher(k)
			if err != nil {
				return nil, err
			}
			return cipher.NewGCM(b)
		}}, nil
	case "aes-128-gcm":
		return ssCipherSpec{keyLen: 16, saltLen: 16, make: func(k []byte) (cipher.AEAD, error) {
			b, err := aes.NewCipher(k)
			if err != nil {
				return nil, err
			}
			return cipher.NewGCM(b)
		}}, nil
	case "chacha20-ietf-poly1305", "chacha20-poly1305":
		return ssCipherSpec{keyLen: 32, saltLen: 32, make: newChaCha20Poly1305}, nil
	default:
		return ssCipherSpec{}, fmt.Errorf("unsupported shadowsocks cipher %q", name)
	}
}

func evpBytesToKey(password string, keyLen int) []byte {
	var key []byte
	var prev []byte
	pw := []byte(password)
	for len(key) < keyLen {
		h := md5.New()
		h.Write(prev)
		h.Write(pw)
		prev = h.Sum(nil)
		key = append(key, prev...)
	}
	return key[:keyLen]
}

// hkdfSHA1 implements RFC 5869 Extract + Expand with SHA-1 for SIP004 ("ss-subkey").
func hkdfSHA1(ikm, salt, info []byte, length int) []byte {
	ex := hmac.New(sha1.New, salt)
	ex.Write(ikm)
	prk := ex.Sum(nil)

	var out []byte
	var t []byte
	for counter := byte(1); len(out) < length; counter++ {
		mac := hmac.New(sha1.New, prk)
		mac.Write(t)
		mac.Write(info)
		mac.Write([]byte{counter})
		t = mac.Sum(nil)
		out = append(out, t...)
	}
	return out[:length]
}

func incrementNonceLE(nonce []byte) {
	for i := range nonce {
		nonce[i]++
		if nonce[i] != 0 {
			return
		}
	}
}

type ssAEADConn struct {
	net.Conn
	spec      ssCipherSpec
	masterKey []byte

	wMu    sync.Mutex
	wAEAD  cipher.AEAD
	wNonce [12]byte

	rMu    sync.Mutex
	rAEAD  cipher.AEAD
	rNonce [12]byte
	rBuf   bytes.Buffer
}

func (d *OutboundDialer) dialShadowsocks(ctx context.Context, ob core.OutboundConfig, host string, port uint16) (net.Conn, error) {
	spec, err := lookupSSCipher(ob.Cipher)
	if err != nil {
		return nil, err
	}
	rawConn, err := d.dialTCP(ctx, ob.Host, ob.Port)
	if err != nil {
		return nil, err
	}
	sc := &ssAEADConn{
		Conn:      rawConn,
		spec:      spec,
		masterKey: evpBytesToKey(ob.Password, spec.keyLen),
	}
	addrBytes, err := encodeSOCKS5Address(host, port)
	if err != nil {
		rawConn.Close()
		return nil, err
	}
	if _, err := sc.Write(addrBytes); err != nil {
		rawConn.Close()
		return nil, err
	}
	return sc, nil
}

func (s *ssAEADConn) Write(p []byte) (int, error) {
	s.wMu.Lock()
	defer s.wMu.Unlock()

	var out bytes.Buffer
	if s.wAEAD == nil {
		salt := make([]byte, s.spec.saltLen)
		if _, err := rand.Read(salt); err != nil {
			return 0, err
		}
		subkey := hkdfSHA1(s.masterKey, salt, []byte("ss-subkey"), s.spec.keyLen)
		aead, err := s.spec.make(subkey)
		if err != nil {
			return 0, err
		}
		s.wAEAD = aead
		out.Write(salt)
	}

	const maxChunk = 0x3FFF
	total := 0
	for len(p) > 0 {
		n := len(p)
		if n > maxChunk {
			n = maxChunk
		}
		chunk := p[:n]
		var lenBytes [2]byte
		binary.BigEndian.PutUint16(lenBytes[:], uint16(n))
		encLen := s.wAEAD.Seal(nil, s.wNonce[:], lenBytes[:], nil)
		incrementNonceLE(s.wNonce[:])
		encPayload := s.wAEAD.Seal(nil, s.wNonce[:], chunk, nil)
		incrementNonceLE(s.wNonce[:])
		out.Write(encLen)
		out.Write(encPayload)
		p = p[n:]
		total += n
	}
	if _, err := s.Conn.Write(out.Bytes()); err != nil {
		return 0, err
	}
	return total, nil
}

func (s *ssAEADConn) Read(p []byte) (int, error) {
	s.rMu.Lock()
	defer s.rMu.Unlock()

	if s.rBuf.Len() > 0 {
		return s.rBuf.Read(p)
	}
	if s.rAEAD == nil {
		salt := make([]byte, s.spec.saltLen)
		if _, err := io.ReadFull(s.Conn, salt); err != nil {
			return 0, err
		}
		subkey := hkdfSHA1(s.masterKey, salt, []byte("ss-subkey"), s.spec.keyLen)
		aead, err := s.spec.make(subkey)
		if err != nil {
			return 0, err
		}
		s.rAEAD = aead
	}

	overhead := s.rAEAD.Overhead()
	encLen := make([]byte, 2+overhead)
	if _, err := io.ReadFull(s.Conn, encLen); err != nil {
		return 0, err
	}
	lenPlain, err := s.rAEAD.Open(nil, s.rNonce[:], encLen, nil)
	if err != nil {
		return 0, err
	}
	incrementNonceLE(s.rNonce[:])
	payloadLen := int(binary.BigEndian.Uint16(lenPlain) & 0x3FFF)

	encPayload := make([]byte, payloadLen+overhead)
	if _, err := io.ReadFull(s.Conn, encPayload); err != nil {
		return 0, err
	}
	plain, err := s.rAEAD.Open(nil, s.rNonce[:], encPayload, nil)
	if err != nil {
		return 0, err
	}
	incrementNonceLE(s.rNonce[:])

	s.rBuf.Write(plain)
	return s.rBuf.Read(p)
}

func encodeSOCKS5Address(host string, port uint16) ([]byte, error) {
	var out []byte
	if ip := net.ParseIP(host); ip != nil {
		if v4 := ip.To4(); v4 != nil {
			out = append(out, 0x01)
			out = append(out, v4...)
		} else if v6 := ip.To16(); v6 != nil {
			out = append(out, 0x04)
			out = append(out, v6...)
		}
	} else {
		if len(host) == 0 || len(host) > 255 {
			return nil, fmt.Errorf("invalid hostname %q", host)
		}
		out = append(out, 0x03, byte(len(host)))
		out = append(out, []byte(host)...)
	}
	out = append(out, byte(port>>8), byte(port&0xFF))
	return out, nil
}

type bufferedConn struct {
	net.Conn
	r *bufio.Reader
}

func (b *bufferedConn) Read(p []byte) (int, error) {
	return b.r.Read(p)
}

func (b *bufferedConn) CloseWrite() error {
	if cw, ok := b.Conn.(interface{ CloseWrite() error }); ok {
		return cw.CloseWrite()
	}
	return nil
}

// HTTPProbeResult matches ControlContract HTTPProbeResult.
type HTTPProbeResult struct {
	URL        string  `json:"url"`
	StatusCode *int    `json:"statusCode,omitempty"`
	ElapsedMs  float64 `json:"elapsedMs"`
	Bytes      int     `json:"bytes"`
	Error      string  `json:"error,omitempty"`
}

func ProbeHTTP(ctx context.Context, targetURL string, timeoutMs int, proxyPort uint16) HTTPProbeResult {
	start := time.Now()
	if timeoutMs <= 0 {
		timeoutMs = 10000
	}
	transport := &http.Transport{
		DialContext: (&net.Dialer{Timeout: time.Duration(timeoutMs) * time.Millisecond}).DialContext,
	}
	if proxyPort > 0 {
		if pu, err := url.Parse(fmt.Sprintf("http://127.0.0.1:%d", proxyPort)); err == nil {
			transport.Proxy = http.ProxyURL(pu)
		}
	}
	client := &http.Client{
		Transport: transport,
		Timeout:   time.Duration(timeoutMs) * time.Millisecond,
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, targetURL, nil)
	if err != nil {
		return HTTPProbeResult{URL: targetURL, ElapsedMs: float64(time.Since(start).Microseconds()) / 1000.0, Error: err.Error()}
	}
	resp, err := client.Do(req)
	if err != nil {
		return HTTPProbeResult{URL: targetURL, ElapsedMs: float64(time.Since(start).Microseconds()) / 1000.0, Error: err.Error()}
	}
	defer resp.Body.Close()
	n, _ := io.Copy(io.Discard, io.LimitReader(resp.Body, 512*1024))
	code := resp.StatusCode
	return HTTPProbeResult{
		URL:        targetURL,
		StatusCode: &code,
		ElapsedMs:  float64(time.Since(start).Microseconds()) / 1000.0,
		Bytes:      int(n),
	}
}

// TestNodeLatency measures TCP/protocol connect latency through an outbound node.
func (d *OutboundDialer) TestNodeLatency(ctx context.Context, ob core.OutboundConfig) (int, error) {
	if !ob.Type.IsDialable() || ob.Type == core.OutboundDirect || ob.Type == core.OutboundReject {
		return 0, fmt.Errorf("outbound %q is not testable", ob.Name)
	}
	start := time.Now()
	cctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	conn, err := d.Connect(cctx, ob, "1.1.1.1", 80)
	if err != nil {
		return 0, err
	}
	_ = conn.Close()
	ms := int(time.Since(start).Milliseconds())
	if ms < 1 {
		ms = 1
	}
	return ms, nil
}
