package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestLocalTailscaleProxyAuthRequired(t *testing.T) {
	proxy, err := newLocalTailscaleProxy(func(ctx context.Context, network, addr string) (net.Conn, error) {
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
	var receivedProxyAuth string
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		receivedProxyAuth = r.Header.Get("Proxy-Authorization")
		w.Header().Set("X-Backend", "tailnet")
		_, _ = w.Write([]byte("ok:" + r.URL.Path))
	}))
	defer upstream.Close()

	upstreamURL, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatalf("parse upstream: %v", err)
	}

	var dialedAddr string
	proxy, err := newLocalTailscaleProxy(func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialedAddr = addr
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
	if dialedAddr != "homelab.tail1234.ts.net:8080" {
		t.Fatalf("dialedAddr = %q, want %q", dialedAddr, "homelab.tail1234.ts.net:8080")
	}
	if receivedProxyAuth != "" {
		t.Fatalf("Proxy-Authorization leaked upstream: %q", receivedProxyAuth)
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

	var dialedTarget string
	proxy, err := newLocalTailscaleProxy(func(ctx context.Context, network, addr string) (net.Conn, error) {
		dialedTarget = addr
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
	if dialedTarget != "chat.tail1234.ts.net:443" {
		t.Fatalf("dialedTarget = %q, want %q", dialedTarget, "chat.tail1234.ts.net:443")
	}
}
