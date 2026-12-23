package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"strings"
	"testing"
	"time"
)

func TestLocalTailscaleProxyAuthRequired(t *testing.T) {
	proxy, err := newProxyDialing(func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, addr)
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	resp, err := http.Get(fmt.Sprintf("http://127.0.0.1:%d/test", proxy.port))
	if err != nil {
		t.Fatalf("http.Get: %v", err)
	}
	defer resp.Body.Close()

	if resp.StatusCode != http.StatusProxyAuthRequired {
		t.Fatalf("status = %d, want %d", resp.StatusCode, http.StatusProxyAuthRequired)
	}
}

func TestLocalTailscaleProxyHTTPForwardAndStripsProxyAuth(t *testing.T) {
	receivedProxyAuth := make(chan string, 1)
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		keepFirst(receivedProxyAuth, r.Header.Get("Proxy-Authorization"))
		w.Header().Set("X-Backend", "tailnet")
		w.Header().Set("Connection", "X-Temporary")
		w.Header().Set("X-Temporary", "this hop only")
		if r.URL.Path == "/upload" {
			_, _ = io.ReadAll(r.Body)
			_, _ = w.Write([]byte("sum:" + r.Trailer.Get("X-Upload-Sum")))
			return
		}
		if r.URL.Path == "/empty" {
			// No body, and a trailer it never announced.
			w.Header().Set(http.TrailerPrefix+"X-Late", "unannounced")
			return
		}
		w.Header().Set("Trailer", "X-Checksum")
		_, _ = w.Write([]byte("ok:" + r.URL.Path))
		w.Header().Set("X-Checksum", "c0ffee")
		w.Header().Set(http.TrailerPrefix+"X-Late", "unannounced")
	}))
	defer upstream.Close()

	upstreamURL, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatalf("parse upstream: %v", err)
	}

	dialedAddr := make(chan string, 1)
	proxy, err := newProxyDialing(func(ctx context.Context, network, addr string) (net.Conn, error) {
		keepFirst(dialedAddr, addr)
		return (&net.Dialer{}).DialContext(ctx, network, upstreamURL.Host)
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	proxyURL, _ := url.Parse(fmt.Sprintf("http://%s:%s@127.0.0.1:%d", proxy.username, proxy.password, proxy.port))
	client := &http.Client{
		Transport: &http.Transport{
			Proxy: http.ProxyURL(proxyURL),
		},
	}

	resp, err := client.Get("http://homelab.tail1234.ts.net:8080/api/health")
	if err != nil {
		t.Fatalf("client.Get: %v", err)
	}
	defer resp.Body.Close()

	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("status = %d, body = %q", resp.StatusCode, string(body))
	}
	if string(body) != "ok:/api/health" {
		t.Fatalf("body = %q, want %q", string(body), "ok:/api/health")
	}
	// Both were sent before the response was written.
	if got := <-dialedAddr; got != "homelab.tail1234.ts.net:8080" {
		t.Fatalf("dialedAddr = %q, want %q", got, "homelab.tail1234.ts.net:8080")
	}
	if got := <-receivedProxyAuth; got != "" {
		t.Fatalf("Proxy-Authorization leaked upstream: %q", got)
	}
	if got := resp.Header.Get("X-Temporary"); got != "" {
		t.Fatalf("a header named by Connection was forwarded: %q", got)
	}
	if got := resp.Header.Get("X-Backend"); got != "tailnet" {
		t.Fatalf("X-Backend = %q, want tailnet", got)
	}
	// Read to its end above, the body has its trailers.
	if got := resp.Trailer.Get("X-Checksum"); got != "c0ffee" {
		t.Fatalf("trailer X-Checksum = %q, want c0ffee", got)
	}
	if got := resp.Trailer.Get("X-Late"); got != "unannounced" {
		t.Fatalf("trailer X-Late = %q, want unannounced", got)
	}

	empty, err := client.Get("http://homelab.tail1234.ts.net:8080/empty")
	if err != nil {
		t.Fatalf("client.Get empty: %v", err)
	}
	defer empty.Body.Close()
	_, _ = io.ReadAll(empty.Body)
	if got := empty.Trailer.Get("X-Late"); got != "unannounced" {
		t.Fatalf("empty body: trailer X-Late = %q, want unannounced", got)
	}

	// An upload's trailers reach the server too.
	upload, err := http.NewRequest(
		http.MethodPost,
		"http://homelab.tail1234.ts.net:8080/upload",
		io.NopCloser(strings.NewReader("payload")),
	)
	if err != nil {
		t.Fatalf("NewRequest upload: %v", err)
	}
	upload.ContentLength = -1
	upload.Trailer = http.Header{"X-Upload-Sum": {"abc123"}}
	uploaded, err := client.Do(upload)
	if err != nil {
		t.Fatalf("client.Do upload: %v", err)
	}
	defer uploaded.Body.Close()
	if got, _ := io.ReadAll(uploaded.Body); string(got) != "sum:abc123" {
		t.Fatalf("upload: server saw %q, want sum:abc123", string(got))
	}
}

func TestLocalTailscaleProxyUpgradeEndsWhenTheClientDrops(t *testing.T) {
	upstreamDone := make(chan struct{})
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = rw.WriteString("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
		_ = rw.Flush()
		// Never writes again: only the proxy closing this side ends the read.
		_, _ = io.Copy(io.Discard, conn)
		close(upstreamDone)
	}))
	defer upstream.Close()
	upstreamURL, _ := url.Parse(upstream.URL)

	proxy, err := newProxyDialing(func(ctx context.Context, network, addr string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, upstreamURL.Host)
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	creds := base64.StdEncoding.EncodeToString([]byte(proxy.username + ":" + proxy.password))
	req := "GET http://chat.tail1234.ts.net/ws HTTP/1.1\r\nHost: chat.tail1234.ts.net\r\n" +
		"Upgrade: websocket\r\nConnection: Upgrade\r\nProxy-Authorization: Basic " + creds + "\r\n\r\n"
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write upgrade: %v", err)
	}
	status, err := bufio.NewReader(conn).ReadString('\n')
	if err != nil || !strings.Contains(status, "101") {
		t.Fatalf("upgrade response = %q, %v", status, err)
	}

	// Gone without a close frame.
	_ = conn.Close()

	select {
	case <-upstreamDone:
	case <-time.After(5 * time.Second):
		t.Fatal("the upstream connection stayed open after the client dropped")
	}
}

func TestLocalTailscaleProxyConnectTunnel(t *testing.T) {
	echoLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen echo: %v", err)
	}
	defer echoLn.Close()

	go func() {
		conn, err := echoLn.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = io.Copy(conn, conn)
	}()

	dialedTarget := make(chan string, 1)
	proxy, err := newProxyDialing(func(ctx context.Context, network, addr string) (net.Conn, error) {
		keepFirst(dialedTarget, addr)
		return (&net.Dialer{}).DialContext(ctx, network, echoLn.Addr().String())
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer conn.Close()

	creds := base64.StdEncoding.EncodeToString([]byte(proxy.username + ":" + proxy.password))
	req := fmt.Sprintf("CONNECT chat.tail1234.ts.net:443 HTTP/1.1\r\nHost: chat.tail1234.ts.net:443\r\nProxy-Authorization: Basic %s\r\n\r\n", creds)
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write CONNECT: %v", err)
	}

	reader := bufio.NewReader(conn)
	statusLine, err := reader.ReadString('\n')
	if err != nil {
		t.Fatalf("read status: %v", err)
	}
	if !strings.Contains(statusLine, "200") {
		t.Fatalf("unexpected CONNECT response: %q", statusLine)
	}
	// Consume blank line
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			t.Fatalf("read headers: %v", err)
		}
		if line == "\r\n" {
			break
		}
	}

	if _, err := conn.Write([]byte("ping\n")); err != nil {
		t.Fatalf("write tunnel payload: %v", err)
	}
	echoed, err := reader.ReadString('\n')
	if err != nil {
		t.Fatalf("read tunnel payload: %v", err)
	}
	if echoed != "ping\n" {
		t.Fatalf("echoed = %q, want %q", echoed, "ping\n")
	}
	// Sent before the tunnel was established.
	if got := <-dialedTarget; got != "chat.tail1234.ts.net:443" {
		t.Fatalf("dialedTarget = %q, want %q", got, "chat.tail1234.ts.net:443")
	}
}

func TestLocalTailscaleProxyCloseEndsOpenTunnels(t *testing.T) {
	upstreamLn, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen upstream: %v", err)
	}
	defer upstreamLn.Close()
	upstreamEnded := make(chan struct{})
	go func() {
		conn, err := upstreamLn.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		// Never writes or closes: only the proxy ending the tunnel stops this.
		_, _ = io.Copy(io.Discard, conn)
		close(upstreamEnded)
	}()

	proxy, err := newProxyDialing(func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, upstreamLn.Addr().String())
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer conn.Close()
	creds := base64.StdEncoding.EncodeToString([]byte(proxy.username + ":" + proxy.password))
	req := fmt.Sprintf("CONNECT chat.tail1234.ts.net:443 HTTP/1.1\r\nHost: chat.tail1234.ts.net:443\r\nProxy-Authorization: Basic %s\r\n\r\n", creds)
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write CONNECT: %v", err)
	}
	reader := bufio.NewReader(conn)
	if status, err := reader.ReadString('\n'); err != nil || !strings.Contains(status, "200") {
		t.Fatalf("CONNECT response = %q, %v", status, err)
	}

	// The client keeps its side open; closing the proxy must still end both.
	_ = proxy.Close()

	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	for {
		if _, err := reader.ReadByte(); err != nil {
			var netErr net.Error
			if errors.As(err, &netErr) && netErr.Timeout() {
				t.Fatal("the client side of the tunnel stayed open after Close")
			}
			break
		}
	}
	select {
	case <-upstreamEnded:
	case <-time.After(5 * time.Second):
		t.Fatal("the upstream side of the tunnel stayed open after Close")
	}
}

func TestLocalTailscaleProxyAbortsAResponseWhoseUpstreamBodyBreaks(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conn, rw, err := w.(http.Hijacker).Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		// One chunk, then gone without the terminating chunk.
		_, _ = rw.WriteString("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n")
		_ = rw.Flush()
	}))
	defer upstream.Close()
	upstreamURL, _ := url.Parse(upstream.URL)

	proxy, err := newProxyDialing(func(ctx context.Context, network, _ string) (net.Conn, error) {
		return (&net.Dialer{}).DialContext(ctx, network, upstreamURL.Host)
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	defer proxy.Close()

	proxyURL, _ := url.Parse(fmt.Sprintf("http://%s:%s@127.0.0.1:%d", proxy.username, proxy.password, proxy.port))
	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)}}
	resp, err := client.Get("http://homelab.tail1234.ts.net/stream")
	if err != nil {
		t.Fatalf("client.Get: %v", err)
	}
	defer resp.Body.Close()

	body, err := io.ReadAll(resp.Body)
	if err == nil {
		t.Fatalf("a broken upstream body reached the client as complete: %q", body)
	}
	if string(body) != "hello" {
		t.Fatalf("body before the failure = %q, want %q", body, "hello")
	}
}

// keepFirst records the first value without ever blocking the sender.
func keepFirst(ch chan<- string, v string) {
	select {
	case ch <- v:
	default:
	}
}

// Naming a host ends what is under way to it over the ordinary network: a
// tunnel, a socket, a response still arriving, a connection still being made.
func TestProxyEndsOrdinaryTrafficToAHostSetToAlways(t *testing.T) {
	const wait = 3 * time.Second
	dialling := make(chan struct{})
	dialEnded := make(chan struct{})
	// Port 443 echoes, 80 answers as a web server, 81 never connects.
	dial := func(ctx context.Context, _, addr string) (net.Conn, error) {
		if strings.HasSuffix(addr, ":81") {
			close(dialling)
			<-ctx.Done()
			close(dialEnded)
			return nil, ctx.Err()
		}
		near, far := net.Pipe()
		go func() {
			defer far.Close()
			if strings.HasSuffix(addr, ":80") {
				request, err := http.ReadRequest(bufio.NewReader(far))
				if err != nil {
					return
				}
				if isWebSocketUpgrade(request.Header) {
					_, _ = io.WriteString(far, "HTTP/1.1 101 Switching Protocols\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n")
				} else {
					_, _ = io.WriteString(far, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nbegun")
				}
			}
			_, _ = io.Copy(far, far)
		}()
		return near, nil
	}
	proxy, err := newLocalTailscaleProxy(dial, dial)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	proxy.setTailnetOnly(map[string]bool{})

	send := func(username, format string) net.Conn {
		t.Helper()
		conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = conn.Close() })
		_ = conn.SetDeadline(time.Now().Add(wait))
		creds := base64.StdEncoding.EncodeToString([]byte(username + ":" + proxy.password))
		_, _ = fmt.Fprintf(conn, format, creds)
		return conn
	}
	open := func(username, format string) net.Conn {
		t.Helper()
		conn := send(username, format)
		reader := bufio.NewReader(conn)
		for {
			line, err := reader.ReadString('\n')
			if err != nil {
				t.Fatal(err)
			}
			if line == "\r\n" {
				return conn
			}
		}
	}
	connect := func(host string) string {
		return "CONNECT " + host + " HTTP/1.1\r\nHost: " + host + "\r\nProxy-Authorization: Basic %s\r\n\r\n"
	}
	get := func(url, headers string) string {
		return "GET " + url + " HTTP/1.1\r\nHost: chat.example\r\n" + headers + "Proxy-Authorization: Basic %s\r\n\r\n"
	}

	ended := map[string]net.Conn{
		"tunnel":   open(proxy.username, connect("Chat.example:443")),
		"socket":   open(proxy.username, get("http://chat.example/ws", "Connection: Upgrade\r\nUpgrade: websocket\r\n")),
		"response": open(proxy.username, get("http://chat.example/file", "")),
	}
	kept := map[string]net.Conn{
		"a tunnel on the tailnet": open(proxy.tailnetUsername, connect("chat.example:443")),
		"another host's tunnel":   open(proxy.username, connect("other.example:443")),
	}
	stillOpen := func(name string, conn net.Conn) {
		t.Helper()
		_ = conn.SetDeadline(time.Now().Add(wait))
		got := make([]byte, 4)
		_, _ = io.WriteString(conn, "ping")
		if _, err := io.ReadFull(conn, got); err != nil || string(got) != "ping" {
			t.Errorf("%s: ended (%q, %v)", name, got, err)
		}
	}
	send(proxy.username, get("http://chat.example:81/", ""))
	<-dialling

	// The servers are being read again: nothing is ended for that.
	proxy.setTailnetOnly(nil)
	stillOpen("tunnel, the servers unread", ended["tunnel"])
	// Nor while a server there is being signed in to, and not saved.
	proxy.setTailnetOnly(map[string]bool{"chat.example": false})
	stillOpen("tunnel, a sign-in under way", ended["tunnel"])

	proxy.setTailnetOnly(map[string]bool{"chat.example": true})
	select {
	case <-dialEnded:
	case <-time.After(wait):
		t.Error("a connection still being made went on")
	}
	for name, conn := range ended {
		_ = conn.SetDeadline(time.Now().Add(wait))
		if _, err := io.Copy(io.Discard, conn); errors.Is(err, os.ErrDeadlineExceeded) {
			t.Errorf("%s: stayed open (%v)", name, err)
		}
	}
	for name, conn := range kept {
		stillOpen(name, conn)
	}
}

// stalledClient is a client that stopped reading: a write waits until its
// deadline is set.
type stalledClient struct {
	header   http.Header
	writing  chan struct{}
	deadline chan struct{}
}

func (c *stalledClient) Header() http.Header { return c.header }
func (c *stalledClient) WriteHeader(int)     {}
func (c *stalledClient) Write([]byte) (int, error) {
	close(c.writing)
	<-c.deadline
	return 0, os.ErrDeadlineExceeded
}
func (c *stalledClient) SetWriteDeadline(time.Time) error {
	close(c.deadline)
	return nil
}

func TestProxyLetsGoOfAStalledDownloadAndIdleConnections(t *testing.T) {
	closed := make(chan string, 2)
	dial := func(_ context.Context, _, addr string) (net.Conn, error) {
		near, far := net.Pipe()
		go func() {
			if _, err := http.ReadRequest(bufio.NewReader(far)); err == nil {
				_, _ = io.WriteString(far, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nwhole")
			}
			_, _ = io.Copy(io.Discard, far)
			closed <- addr
		}()
		return near, nil
	}
	proxy, err := newLocalTailscaleProxy(dial, dial)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()
	proxy.setTailnetOnly(map[string]bool{})

	proxy.handleHTTP(httptest.NewRecorder(), httptest.NewRequest("GET", "http://chat.example/idle", nil), false)

	client := &stalledClient{http.Header{}, make(chan struct{}), make(chan struct{})}
	over := make(chan struct{})
	go func() {
		defer close(over)
		defer func() { _ = recover() }()
		proxy.handleHTTP(client, httptest.NewRequest("GET", "http://chat.example:81/file", nil), false)
	}()
	<-client.writing

	proxy.setTailnetOnly(map[string]bool{"chat.example": true})
	limit := time.After(3 * time.Second)
	select {
	case <-over:
	case <-limit:
		t.Fatal("the stalled download stayed open")
	}
	for range 2 {
		select {
		case <-closed:
		case <-limit:
			t.Fatal("a connection stayed open")
		}
	}
}
