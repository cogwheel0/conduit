package main

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"net/http"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

type dialContextFunc func(ctx context.Context, network, addr string) (net.Conn, error)

// localTailscaleProxy is a loopback-only HTTP and HTTP CONNECT proxy that
// forwards authenticated requests through tsnet's userspace WireGuard dialer.
type localTailscaleProxy struct {
	listener  net.Listener
	server    *http.Server
	transport *http.Transport
	dial      dialContextFunc
	username  string
	password  string
	authValue string
	port      int

	// A request with tailnetUsername (the same password), or to a host in
	// tailnetOnly, is reached over the tailnet or refused. Its connections
	// are pooled apart: one dialled for another request may have gone over
	// the device's own network.
	tailnetTransport *http.Transport
	tailnetDial      dialContextFunc
	tailnetUsername  string
	tailnetAuthValue string
	tailnetOnly      atomic.Pointer[tailnetOnlyHosts]

	closeOnce sync.Once

	// What is under way. Shutdown does not track hijacked connections, so
	// Close ends them itself.
	trafficMu   sync.Mutex
	closed      bool
	nextTraffic uint64
	underWay    map[uint64]traffic
}

// traffic is a connection being made, a request or a hijacked connection.
// ordinary is the address of one that may leave over the device's own
// network, empty for the tailnet's.
type traffic struct {
	ordinary string
	end      func()
}

// tailnetOnlyHosts are the hosts of servers set to Always use Tailscale, for
// web views: they carry one set of credentials for every host. A host is
// false while its server is only being signed in to, not saved. every is for
// while those servers are not known.
type tailnetOnlyHosts struct {
	every bool
	hosts map[string]bool
}

func newLocalTailscaleProxy(dial, tailnetDial dialContextFunc) (*localTailscaleProxy, error) {
	if dial == nil || tailnetDial == nil {
		return nil, errors.New("dialer is required")
	}

	username, err := randomHex(16)
	if err != nil {
		return nil, err
	}
	password, err := randomHex(32)
	if err != nil {
		return nil, err
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return nil, err
	}

	tcpAddr, ok := ln.Addr().(*net.TCPAddr)
	if !ok {
		_ = ln.Close()
		return nil, errors.New("unexpected listener address")
	}

	transport := func(dial dialContextFunc) *http.Transport {
		return &http.Transport{
			DialContext:           dial,
			ForceAttemptHTTP2:     false,
			DisableCompression:    true,
			MaxIdleConns:          64,
			IdleConnTimeout:       90 * time.Second,
			TLSHandshakeTimeout:   15 * time.Second,
			ExpectContinueTimeout: 2 * time.Second,
		}
	}
	authValue := func(username string) string {
		return "Basic " + base64.StdEncoding.EncodeToString([]byte(username+":"+password))
	}
	tailnetUsername := username + "-tailnet"

	p := &localTailscaleProxy{
		listener:         ln,
		username:         username,
		password:         password,
		authValue:        authValue(username),
		port:             tcpAddr.Port,
		tailnetTransport: transport(tailnetDial),
		tailnetDial:      tailnetDial,
		tailnetUsername:  tailnetUsername,
		tailnetAuthValue: authValue(tailnetUsername),
	}
	// A transport lets a connection it is making outlive the request.
	p.dial = func(ctx context.Context, network, addr string) (net.Conn, error) {
		ctx, cancel := context.WithCancel(ctx)
		defer cancel()
		defer p.track(traffic{addr, cancel})()
		return dial(ctx, network, addr)
	}
	p.transport = transport(p.dial)
	p.tailnetOnly.Store(&tailnetOnlyHosts{every: true})
	p.server = &http.Server{
		Handler:           p,
		ReadHeaderTimeout: 30 * time.Second,
	}

	go func() {
		_ = p.server.Serve(ln)
	}()

	return p, nil
}

func (p *localTailscaleProxy) Close() error {
	var closeErr error
	p.closeOnce.Do(func() {
		p.transport.CloseIdleConnections()
		p.tailnetTransport.CloseIdleConnections()
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		closeErr = p.server.Shutdown(ctx)
		// Shutdown gives up after the timeout without closing a response a
		// client stopped reading; Close ends whatever is left.
		_ = p.server.Close()
		_ = p.listener.Close()

		p.trafficMu.Lock()
		p.closed = true
		left := p.underWay
		p.underWay = nil
		p.trafficMu.Unlock()
		for _, t := range left {
			t.end()
		}
	})
	return closeErr
}

// track lets Close and setTailnetOnly end t, ending it at once if they
// already would have. The returned func forgets it.
func (p *localTailscaleProxy) track(t traffic) (untrack func()) {
	p.trafficMu.Lock()
	if p.closed || p.tailnetOnly.Load().saved(t.ordinary) {
		p.trafficMu.Unlock()
		t.end()
		return func() {}
	}
	if p.underWay == nil {
		p.underWay = map[uint64]traffic{}
	}
	id := p.nextTraffic
	p.nextTraffic++
	p.underWay[id] = t
	p.trafficMu.Unlock()
	return func() {
		p.trafficMu.Lock()
		delete(p.underWay, id)
		p.trafficMu.Unlock()
	}
}

func (p *localTailscaleProxy) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	authorized, tailnetOnly := p.authorize(r)
	if !authorized {
		w.Header().Set("Proxy-Authenticate", `Basic realm="conduit-tailscale"`)
		w.Header().Set(notReachedHeader, notReachedFailed)
		http.Error(w, "Proxy authentication required", http.StatusProxyAuthRequired)
		return
	}

	if r.Method == http.MethodConnect {
		p.handleConnect(w, r, tailnetOnly)
		return
	}

	p.handleHTTP(w, r, tailnetOnly)
}

// authorize says whether r carries the proxy's credentials, and whether they
// are those of a request that must stay on the tailnet.
func (p *localTailscaleProxy) authorize(r *http.Request) (authorized, tailnetOnly bool) {
	got := []byte(r.Header.Get("Proxy-Authorization"))
	tailnetOnly = subtle.ConstantTimeCompare(got, []byte(p.tailnetAuthValue)) == 1
	return tailnetOnly || subtle.ConstantTimeCompare(got, []byte(p.authValue)) == 1, tailnetOnly
}

// setTailnetOnly replaces the hosts reached only over the tailnet; nil is
// every host. What is under way over the device's own network to a saved one
// is ended. For every host nothing is: it was let out while the servers were
// known, and they are read again too often to cut it each time.
func (p *localTailscaleProxy) setTailnetOnly(hosts map[string]bool) {
	only := &tailnetOnlyHosts{every: hosts == nil, hosts: map[string]bool{}}
	for host, saved := range hosts {
		key := hostKey(host)
		only.hosts[key] = only.hosts[key] || saved
	}
	p.tailnetOnly.Store(only)

	// Under the lock, so none is ended once it is over and its connection
	// serves another request.
	p.trafficMu.Lock()
	for id, t := range p.underWay {
		if only.saved(t.ordinary) {
			t.end()
			delete(p.underWay, id)
		}
	}
	p.trafficMu.Unlock()
	if len(hosts) > 0 {
		p.transport.CloseIdleConnections()
	}
}

// staysOnTailnet reports whether addr (host or host:port) is one of the hosts
// setTailnetOnly named.
func (p *localTailscaleProxy) staysOnTailnet(addr string) bool {
	only := p.tailnetOnly.Load()
	_, named := only.hosts[addrKey(addr)]
	return only.every || named
}

// saved reports whether addr (host or host:port) is at the host of a saved
// server.
func (only *tailnetOnlyHosts) saved(addr string) bool {
	return only.hosts[addrKey(addr)]
}

// addrKey is the hostKey of addr (host or host:port).
func addrKey(addr string) string {
	if host, _, err := net.SplitHostPort(addr); err == nil {
		addr = host
	}
	return hostKey(addr)
}

// hostKey is host in one spelling: lower case, no root dot, no brackets, an
// IPv4 address written as IPv6 as IPv4.
func hostKey(host string) string {
	host = strings.TrimRight(strings.ToLower(strings.Trim(host, "[]")), ".")
	if ip, err := netip.ParseAddr(host); err == nil {
		return ip.Unmap().String()
	}
	return host
}

func (p *localTailscaleProxy) handleConnect(w http.ResponseWriter, r *http.Request, tailnetOnly bool) {
	targetAddr := r.Host
	if targetAddr == "" {
		targetAddr = r.URL.Host
	}
	if !strings.Contains(targetAddr, ":") {
		targetAddr += ":443"
	}

	dial, ordinary := p.dial, targetAddr
	if tailnetOnly || p.staysOnTailnet(targetAddr) {
		dial, ordinary = p.tailnetDial, ""
	}
	dialCtx, cancel := context.WithTimeout(r.Context(), 30*time.Second)
	upstream, err := dial(dialCtx, "tcp", targetAddr)
	cancel()
	if err != nil {
		refuseConnect(w, err)
		return
	}

	hijacker, ok := w.(http.Hijacker)
	if !ok {
		_ = upstream.Close()
		http.Error(w, "Proxy hijacking unavailable", http.StatusInternalServerError)
		return
	}

	clientConn, clientBuf, err := hijacker.Hijack()
	if err != nil {
		_ = upstream.Close()
		return
	}
	defer p.track(traffic{ordinary, func() {
		_ = clientConn.Close()
		_ = upstream.Close()
	}})()

	_, err = clientConn.Write([]byte("HTTP/1.1 200 Connection Established\r\n\r\n"))
	if err != nil {
		_ = upstream.Close()
		_ = clientConn.Close()
		return
	}

	tunnelBidirectional(clientConn, clientBuf, upstream)
}

func (p *localTailscaleProxy) handleHTTP(w http.ResponseWriter, r *http.Request, tailnetOnly bool) {
	ctx, cancel := context.WithCancel(r.Context())
	defer cancel()
	outReq := r.Clone(ctx)
	outReq.RequestURI = ""
	// The server fills in the trailers' values once the body is read, which
	// is after the clone: the transport sends them from the same map.
	outReq.Trailer = r.Trailer
	if outReq.URL.Scheme == "" {
		outReq.URL.Scheme = "http"
	}
	if outReq.URL.Host == "" {
		outReq.URL.Host = r.Host
	}

	isUpgrade := isWebSocketUpgrade(outReq.Header)
	stripHopByHopHeaders(outReq.Header, isUpgrade)

	transport, ordinary := p.transport, outReq.URL.Host
	if tailnetOnly || p.staysOnTailnet(outReq.URL.Host) {
		transport, ordinary = p.tailnetTransport, ""
	}
	defer p.track(traffic{ordinary, func() {
		cancel()
		// A client that stopped reading would hold the response open.
		_ = http.NewResponseController(w).SetWriteDeadline(time.Now())
	}})()
	resp, err := transport.RoundTrip(outReq)
	if err != nil {
		refuseRequest(w, "Tailscale request failed: ", err)
		return
	}
	defer resp.Body.Close()
	resp.Header.Del(notReachedHeader)

	if resp.StatusCode == http.StatusSwitchingProtocols {
		p.handleProtocolUpgrade(w, resp, ordinary)
		return
	}

	stripHopByHopHeaders(resp.Header, false)
	dstHeaders := w.Header()
	for k, vals := range resp.Header {
		for _, v := range vals {
			dstHeaders.Add(k, v)
		}
	}
	// The transport keeps the trailer names it was told of in resp.Trailer,
	// not the header; their values arrive after the body.
	announced := len(resp.Trailer)
	if announced > 0 {
		names := make([]string, 0, announced)
		for k := range resp.Trailer {
			names = append(names, k)
		}
		dstHeaders.Set("Trailer", strings.Join(names, ", "))
	}
	w.WriteHeader(resp.StatusCode)

	var copyErr error
	if flusher, canFlush := w.(http.Flusher); canFlush {
		copyErr = copyFlushing(w, flusher, resp.Body)
	} else {
		_, copyErr = io.Copy(w, resp.Body)
	}
	if copyErr != nil {
		// The status is sent: dropping the connection is the only way left
		// to tell the client its body is incomplete.
		panic(http.ErrAbortHandler)
	}
	if len(resp.Trailer) > 0 {
		// Chunked from here on: a response with no body would otherwise be
		// sent with a zero length, and its trailers dropped.
		http.NewResponseController(w).Flush()
	}
	for k, vals := range resp.Trailer {
		if len(resp.Trailer) != announced {
			k = http.TrailerPrefix + k
		}
		for _, v := range vals {
			dstHeaders.Add(k, v)
		}
	}
}

func (p *localTailscaleProxy) handleProtocolUpgrade(w http.ResponseWriter, resp *http.Response, ordinary string) {
	upstreamRW, ok := resp.Body.(io.ReadWriteCloser)
	if !ok {
		http.Error(w, "Protocol upgrade unsupported", http.StatusBadGateway)
		return
	}
	hijacker, ok := w.(http.Hijacker)
	if !ok {
		_ = upstreamRW.Close()
		http.Error(w, "Proxy hijacking unavailable", http.StatusInternalServerError)
		return
	}
	clientConn, clientBuf, err := hijacker.Hijack()
	if err != nil {
		_ = upstreamRW.Close()
		return
	}
	defer p.track(traffic{ordinary, func() {
		_ = clientConn.Close()
		_ = upstreamRW.Close()
	}})()

	// Forward 101 status line and headers verbatim to the client.
	respCopy := *resp
	respCopy.Body = nil
	if err := respCopy.Write(clientConn); err != nil {
		_ = upstreamRW.Close()
		_ = clientConn.Close()
		return
	}

	tunnelRW(clientConn, clientBuf, upstreamRW)
}

func tunnelBidirectional(clientConn net.Conn, clientBuf *bufio.ReadWriter, upstream net.Conn) {
	defer clientConn.Close()
	defer upstream.Close()

	var wg sync.WaitGroup
	wg.Add(2)

	go func() {
		defer wg.Done()
		var reader io.Reader = clientConn
		if clientBuf != nil && clientBuf.Reader.Buffered() > 0 {
			reader = io.MultiReader(clientBuf.Reader, clientConn)
		}
		_, _ = io.Copy(upstream, reader)
		if cw, ok := upstream.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
	}()

	go func() {
		defer wg.Done()
		_, _ = io.Copy(clientConn, upstream)
		if cw, ok := clientConn.(interface{ CloseWrite() error }); ok {
			_ = cw.CloseWrite()
		}
	}()

	wg.Wait()
}

// tunnelRW ends both sides as soon as either stops: an upgraded upstream
// cannot be half-closed, so a client gone without a close frame would leave
// the other copy blocked until the server timed out.
func tunnelRW(clientConn net.Conn, clientBuf *bufio.ReadWriter, upstream io.ReadWriteCloser) {
	var closeOnce sync.Once
	closeBoth := func() {
		closeOnce.Do(func() {
			_ = clientConn.Close()
			_ = upstream.Close()
		})
	}
	defer closeBoth()

	var wg sync.WaitGroup
	wg.Add(2)

	go func() {
		defer wg.Done()
		defer closeBoth()
		var reader io.Reader = clientConn
		if clientBuf != nil && clientBuf.Reader.Buffered() > 0 {
			reader = io.MultiReader(clientBuf.Reader, clientConn)
		}
		_, _ = io.Copy(upstream, reader)
	}()

	go func() {
		defer wg.Done()
		defer closeBoth()
		_, _ = io.Copy(clientConn, upstream)
	}()

	wg.Wait()
}

// copyFlushing returns nil once src ends cleanly, or the first read or write
// error.
func copyFlushing(dst io.Writer, flusher http.Flusher, src io.Reader) error {
	buf := make([]byte, 32*1024)
	for {
		n, err := src.Read(buf)
		if n > 0 {
			if _, writeErr := dst.Write(buf[:n]); writeErr != nil {
				return writeErr
			}
			flusher.Flush()
		}
		if err == io.EOF {
			return nil
		}
		if err != nil {
			return err
		}
	}
}

func isWebSocketUpgrade(h http.Header) bool {
	if !strings.EqualFold(h.Get("Upgrade"), "websocket") {
		return false
	}
	for _, v := range h.Values("Connection") {
		for _, token := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(token), "upgrade") {
				return true
			}
		}
	}
	return false
}

func stripHopByHopHeaders(h http.Header, preserveUpgrade bool) {
	// Remove headers listed in Connection first.
	for _, connVal := range h.Values("Connection") {
		for _, token := range strings.Split(connVal, ",") {
			name := strings.TrimSpace(token)
			if name == "" {
				continue
			}
			if preserveUpgrade && strings.EqualFold(name, "upgrade") {
				continue
			}
			h.Del(name)
		}
	}
	for k := range h {
		if isHopByHopHeader(k, preserveUpgrade) {
			h.Del(k)
		}
	}
}

func isHopByHopHeader(name string, preserveUpgrade bool) bool {
	switch strings.ToLower(name) {
	case "proxy-authorization", "proxy-authenticate", "proxy-connection",
		"keep-alive", "te", "trailers", "transfer-encoding":
		return true
	case "connection", "upgrade":
		return !preserveUpgrade
	default:
		return false
	}
}

func randomHex(numBytes int) (string, error) {
	buf := make([]byte, numBytes)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return hex.EncodeToString(buf), nil
}
