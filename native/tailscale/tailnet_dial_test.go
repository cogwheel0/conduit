package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"strings"
	"testing"
)

// A node whose tailnet holds 100.64.0.0/10 and a subnet router's 10.77.0.0/24.
func newTestTailnetDialer(connected *[]string) *tailnetDialer {
	names := map[string][]string{
		"nas":              {"100.64.0.7"},
		"files.internal":   {"10.77.0.5"},
		"both.example":     {"203.0.113.9", "10.77.0.6"},
		"public.example":   {"203.0.113.9", "2001:db8::9"},
		"localhost":        {"::1", "127.0.0.1"},
		"twin.internal":    {"10.77.0.5", "10.77.0.7"},
		"alias.internal":   {"100.64.0.7", "10.77.0.7"},
		"mixed.internal":   {"10.77.0.5", "203.0.113.9", "10.77.0.7"},
		"elsewhere.ts.net": {"203.0.113.10"},
	}
	routed := func(ip netip.Addr) bool {
		return netip.MustParsePrefix("100.64.0.0/10").Contains(ip) ||
			netip.MustParsePrefix("10.77.0.0/24").Contains(ip)
	}
	lookup := func(_ context.Context, _, host string) ([]netip.Addr, error) {
		if host == "slow.example" {
			return nil, &net.DNSError{Err: "server misbehaving", Name: host, IsTemporary: true}
		}
		known, ok := names[host]
		if !ok {
			return nil, &net.DNSError{Err: "no such host", Name: host, IsNotFound: true}
		}
		ips := []netip.Addr{}
		for _, ip := range known {
			ips = append(ips, netip.MustParseAddr(ip))
		}
		return ips, nil
	}
	d := &tailnetDialer{
		lookup: lookup,
		plan: func(ctx context.Context, network, addr string) (netip.AddrPort, bool, error) {
			host, port, _ := net.SplitHostPort(addr)
			ip, err := netip.ParseAddr(host)
			if err != nil {
				ips, err := lookup(ctx, network, host)
				if err != nil {
					return netip.AddrPort{}, false, err
				}
				ip = ips[0]
			}
			return netip.MustParseAddrPort(net.JoinHostPort(ip.String(), port)), routed(ip), nil
		},
		connect: func(_ context.Context, dst netip.AddrPort) (net.Conn, error) {
			*connected = append(*connected, dst.String())
			client, server := net.Pipe()
			_ = server.Close()
			return client, nil
		},
	}
	d.running.Store(true)
	return d
}

func TestTailnetDialerReachesOnlyWhatTheTailnetRoutes(t *testing.T) {
	const noRoute = "no route"
	for addr, want := range map[string]string{
		"nas:443":              "100.64.0.7:443",
		"100.64.0.7:80":        "100.64.0.7:80",
		"10.77.0.5:8080":       "10.77.0.5:8080",
		"files.internal:80":    "10.77.0.5:80",
		"both.example:443":     "10.77.0.6:443",
		"public.example:443":   noRoute,
		"203.0.113.9:443":      noRoute,
		"[2001:db8::9]:443":    noRoute,
		"localhost:3000":       noRoute,
		"127.0.0.1:3000":       noRoute,
		"elsewhere.ts.net:443": noRoute,
		"unknown.example:443":  noRoute,
		"slow.example:443":     "error",
	} {
		connected := []string{}
		_, err := newTestTailnetDialer(&connected).dial(context.Background(), "tcp", addr)
		got := strings.Join(connected, " ")
		if errors.Is(err, errNoTailnetRoute) {
			got += noRoute
		} else if err != nil {
			got += "error"
		}
		if got != want {
			t.Errorf("%s: got %q, want %q (err %v)", addr, got, want, err)
		}
	}
}

// As tsnet's own dialer does, a name with several addresses is reached at one
// that answers.
func TestTailnetDialerTriesEveryRoutedAddress(t *testing.T) {
	for addr, want := range map[string]string{
		"twin.internal:443":  "10.77.0.7:443",
		"alias.internal:443": "10.77.0.7:443",
		"mixed.internal:443": "10.77.0.7:443",
	} {
		connected := []string{}
		d := newTestTailnetDialer(&connected)
		connect := d.connect
		d.connect = func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
			if dst.Addr() != netip.MustParseAddr("10.77.0.7") {
				return nil, errors.New("connection refused")
			}
			return connect(ctx, dst)
		}
		if _, err := d.dial(context.Background(), "tcp", addr); err != nil {
			t.Errorf("%s: %v", addr, err)
		}
		if got := strings.Join(connected, " "); got != want {
			t.Errorf("%s: got %q, want %q", addr, got, want)
		}
	}
}

// A device's short name may also be another machine's in a search domain,
// which the lookup answers with. Only the device is meant, up or not.
func TestTailnetDialerReachesNoOtherMachineOfTheName(t *testing.T) {
	connected := []string{}
	d := newTestTailnetDialer(&connected)
	d.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return []netip.Addr{netip.MustParseAddr("10.77.0.7")}, nil
	}
	connect := d.connect
	d.connect = func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		if dst.Addr() == netip.MustParseAddr("100.64.0.7") {
			return nil, errors.New("the device is off")
		}
		return connect(ctx, dst)
	}
	if _, err := d.dial(context.Background(), "tcp", "nas:80"); err == nil || len(connected) > 0 {
		t.Fatalf("err %v, connected %v; want an error and nothing", err, connected)
	}
}

// The other addresses are a bonus: a routed first one is enough.
func TestTailnetDialerNeedsNoSecondLookup(t *testing.T) {
	connected := []string{}
	d := newTestTailnetDialer(&connected)
	d.lookup = func(context.Context, string, string) ([]netip.Addr, error) {
		return nil, errors.New("server misbehaving")
	}
	if _, err := d.dial(context.Background(), "tcp", "files.internal:443"); err != nil || len(connected) != 1 {
		t.Errorf("err %v, connected %v", err, connected)
	}
}

// Only an answer about every address says there is no route.
func TestTailnetDialerCannotTellWhenAnAddressIsNotAnswered(t *testing.T) {
	connected := []string{}
	d := newTestTailnetDialer(&connected)
	plan := d.plan
	d.plan = func(ctx context.Context, network, addr string) (netip.AddrPort, bool, error) {
		if addr == "10.77.0.6:443" {
			return netip.AddrPort{}, false, context.DeadlineExceeded
		}
		return plan(ctx, network, addr)
	}
	if _, err := d.routes(context.Background(), "both.example:443"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("err = %v, want the deadline", err)
	}
}

func TestTailnetDialerKnowsNoRouteBeforeTheNodeRuns(t *testing.T) {
	connected := []string{}
	d := newTestTailnetDialer(&connected)
	d.running.Store(false)
	if _, err := d.dial(context.Background(), "tcp", "nas:443"); !errors.Is(err, errNodeNotRunning) || len(connected) > 0 {
		t.Fatalf("err = %v, connected %v; want errNodeNotRunning and nothing", err, connected)
	}
}

// Which way a request leaves the proxy, by the credentials it carries and the
// hosts named: plain and tunnelled, and after another request has left a
// connection to the same host in the pool.
func TestProxyKeepsAlwaysRequestsOnTheTailnet(t *testing.T) {
	server := func(name string) *httptest.Server {
		s := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			_, _ = io.WriteString(w, name)
		}))
		t.Cleanup(s.Close)
		return s
	}
	to := func(s *httptest.Server) dialContextFunc {
		return func(ctx context.Context, network, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, network, s.Listener.Addr().String())
		}
	}
	proxy, err := newLocalTailscaleProxy(to(server("ordinary")), to(server("tailnet")))
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	plain := func(username, host string) string {
		t.Helper()
		client := &http.Client{Transport: &http.Transport{
			DisableKeepAlives: true,
			Proxy: http.ProxyURL(&url.URL{
				Scheme: "http",
				User:   url.UserPassword(username, proxy.password),
				Host:   fmt.Sprintf("127.0.0.1:%d", proxy.port),
			}),
		}}
		resp, err := client.Get("http://" + host + "/")
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, _ := io.ReadAll(resp.Body)
		return string(body)
	}
	tunnelled := func(username, host string) string {
		t.Helper()
		conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
		if err != nil {
			t.Fatal(err)
		}
		defer conn.Close()
		connect := &http.Request{Method: http.MethodConnect, URL: &url.URL{Opaque: host + ":80"}, Host: host + ":80", Header: http.Header{}}
		auth := &http.Request{Header: http.Header{}}
		auth.SetBasicAuth(username, proxy.password)
		connect.Header.Set("Proxy-Authorization", auth.Header.Get("Authorization"))
		if err := connect.Write(conn); err != nil {
			t.Fatal(err)
		}
		_, _ = io.WriteString(conn, "GET / HTTP/1.0\r\n\r\n")
		all, _ := io.ReadAll(conn)
		return string(all[strings.LastIndex(string(all), "\n")+1:])
	}

	for _, step := range []struct {
		name     string
		hosts    map[string]bool
		username string
		host     string
		want     string
	}{
		{"any host, before the servers are known", nil, proxy.username, "other.example", "tailnet"},
		{"another host", map[string]bool{"always.example": true}, proxy.username, "other.example", "ordinary"},
		{"another host, asked for by a server set to Always", map[string]bool{}, proxy.tailnetUsername, "other.example", "tailnet"},
		{"the host of a server set to Always", map[string]bool{"always.example": true}, proxy.username, "Always.example.", "tailnet"},
		{"the host of one being signed in to", map[string]bool{"always.example": false}, proxy.username, "always.example", "tailnet"},
		{"the same host once it is no longer", map[string]bool{}, proxy.username, "always.example", "ordinary"},
	} {
		proxy.setTailnetOnly(step.hosts)
		if got := plain(step.username, step.host); got != step.want {
			t.Errorf("%s, plain: went over %q, want %q", step.name, got, step.want)
		}
		if got := tunnelled(step.username, step.host); got != step.want {
			t.Errorf("%s, tunnelled: went over %q, want %q", step.name, got, step.want)
		}
	}
}
