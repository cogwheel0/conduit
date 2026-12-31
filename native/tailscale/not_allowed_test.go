package main

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"net/url"
	"testing"
	"testing/synctest"
	"time"

	"tailscale.com/ipn/store/mem"
	"tailscale.com/net/connreject"
	"tailscale.com/net/netx"
	"tailscale.com/tsnet"
	"tailscale.com/types/ipproto"
)

func TestWhatEndsADialAsNotAllowed(t *testing.T) {
	ferry := netip.MustParseAddrPort("100.64.0.7:3000")
	word := connreject.Event{
		Direction: connreject.Outgoing, Source: connreject.SourceTSMPRecv,
		Proto: ipproto.TCP, Dst: ferry, Reason: connreject.ReasonACL,
	}
	for _, c := range []struct {
		name   string
		change func(*connreject.Event)
		ends   bool
	}{
		{"the access rules", func(*connreject.Event) {}, true},
		{"it lets nobody in", func(e *connreject.Event) { e.Reason = connreject.ReasonShields }, true},
		{"not its final word", func(e *connreject.Event) { e.MaybeBroken = true }, false},
		{"it can't pass it on", func(e *connreject.Event) { e.Reason = connreject.ReasonHostIPForwarding }, false},
		{"no word of it, only no answer", func(e *connreject.Event) {
			e.Source, e.Reason = connreject.SourcePendOpenTimeout, connreject.ReasonTimeout
		}, false},
		{"another port", func(e *connreject.Event) { e.Dst = netip.MustParseAddrPort("100.64.0.7:8080") }, false},
		{"what this device turned away", func(e *connreject.Event) { e.Direction = connreject.Incoming }, false},
		{"not TCP", func(e *connreject.Event) { e.Proto = ipproto.UDP }, false},
	} {
		t.Run(c.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				dials := &notAllowedDials{}
				dial := dials.watch(func(ctx context.Context, _ netip.AddrPort) (net.Conn, error) {
					<-ctx.Done()
					return nil, ctx.Err()
				})
				go func() {
					time.Sleep(time.Second)
					event := word
					c.change(&event)
					dials.heard(event)
				}()
				ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
				defer cancel()
				start := time.Now()
				_, err := dial(ctx, ferry)
				if got := errors.Is(err, errNotAllowed); got != c.ends {
					t.Errorf("not allowed = %v, want %v (%v)", got, c.ends, err)
				}
				if took := time.Since(start); (took == time.Second) != c.ends {
					t.Errorf("it took %v", took)
				}
				if len(dials.waiting) != 0 {
					t.Error("the dial is still waited for")
				}
			})
		})
	}
}

// The library keeps the method off its interface: an update may take it away.
func TestTheNodeTellsOfDialsTurnedAway(t *testing.T) {
	srv := &tsnet.Server{
		Dir: t.TempDir(), Store: new(mem.Store), Ephemeral: true, ControlURL: "http://127.0.0.1:1",
		Logf: func(string, ...any) {}, UserLogf: func(string, ...any) {},
	}
	defer srv.Close()
	if err := srv.Start(); err != nil {
		t.Fatal(err)
	}
	if !(&notAllowedDials{}).listenTo(srv.Sys().Engine.Get()) {
		t.Error("it doesn't any more")
	}
}

func TestTheProxySaysThatADialWasNotAllowed(t *testing.T) {
	claims := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set(notReachedHeader, notReachedNotAllowed)
	}))
	defer claims.Close()
	dial := func(ctx context.Context, network, addr string) (net.Conn, error) {
		switch addr {
		case "ferry.example:80", "ferry.example:443":
			return nil, fmt.Errorf("dial: %w", errNotAllowed)
		case "claims.example:80":
			return new(net.Dialer).DialContext(ctx, network, claims.Listener.Addr().String())
		}
		return nil, errors.New("refused")
	}
	proxy, err := newLocalTailscaleProxy(dial, dial)
	if err != nil {
		t.Fatal(err)
	}
	defer proxy.Close()

	client := &http.Client{Transport: &http.Transport{Proxy: http.ProxyURL(&url.URL{
		Scheme: "http", Host: fmt.Sprintf("127.0.0.1:%d", proxy.port),
		User: url.UserPassword(proxy.username, proxy.password),
	})}}
	for host, want := range map[string]struct {
		status int
		said   string
	}{
		"ferry.example":  {http.StatusBadGateway, "not-allowed"},
		"quay.example":   {http.StatusBadGateway, "failed"},
		"claims.example": {http.StatusOK, ""},
	} {
		resp, err := client.Get("http://" + host + "/")
		if err != nil {
			t.Fatal(err)
		}
		resp.Body.Close()
		if said := resp.Header.Get(notReachedHeader); resp.StatusCode != want.status || said != want.said {
			t.Errorf("%s: %d, said %q", host, resp.StatusCode, said)
		}
	}
	for host, want := range map[string]string{
		"ferry.example:443": "HTTP/1.1 502 Tailscale Not Allowed\r\n",
		"quay.example:443":  "HTTP/1.1 502 Bad Gateway\r\n",
	} {
		conn, err := net.Dial("tcp", fmt.Sprintf("127.0.0.1:%d", proxy.port))
		if err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(conn, "CONNECT %s HTTP/1.1\r\nHost: %s\r\nProxy-Authorization: %s\r\n\r\n", host, host, proxy.authValue)
		reader := bufio.NewReader(conn)
		if line, err := reader.ReadString('\n'); err != nil || line != want {
			t.Errorf("%s: %q, %v", host, line, err)
		}
		_, _ = io.Copy(io.Discard, reader)
		conn.Close()
	}
}

// A name's addresses are tried side by side, and only one of IPv4 is told of.
func TestAnAddressTurnedAwayAmongOthersOfAName(t *testing.T) {
	v4, v6 := netip.MustParseAddrPort("100.64.0.7:3000"), netip.MustParseAddrPort("[fd7a:115c:a1e0::7]:3000")
	silent := func(ctx context.Context) error {
		<-ctx.Done()
		return ctx.Err()
	}
	for _, c := range []struct {
		name  string
		other func(ctx context.Context) error
		want  error
		took  time.Duration
	}{
		{"the other says nothing", silent, errNotAllowed, time.Second + othersMayAnswerFor},
		{"the other fails first", func(context.Context) error { return errors.New("no route") }, errNotAllowed, time.Second},
		{"the other answers later", func(context.Context) error {
			time.Sleep(2 * time.Second)
			return nil
		}, nil, 2 * time.Second},
	} {
		t.Run(c.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				dials := &notAllowedDials{}
				connect := dials.watch(func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
					if dst == v4 {
						return nil, silent(ctx)
					}
					if err := c.other(ctx); err != nil {
						return nil, err
					}
					conn, _ := net.Pipe()
					return conn, nil
				})
				go func() {
					time.Sleep(time.Second)
					dials.heard(connreject.Event{
						Direction: connreject.Outgoing, Source: connreject.SourceTSMPRecv,
						Proto: ipproto.TCP, Dst: v4, Reason: connreject.ReasonACL,
					})
				}()
				dial := saysNotAllowed(func(ctx context.Context, _, _ string) (net.Conn, error) {
					return netx.RaceDial(ctx, []netip.AddrPort{v6, v4}, func(ctx context.Context, _, addr string) (net.Conn, error) {
						return connect(ctx, netip.MustParseAddrPort(addr))
					}, 0)
				})
				ctx, cancel := context.WithTimeout(t.Context(), time.Minute)
				defer cancel()
				start := time.Now()
				conn, err := dial(ctx, "tcp", "ferry.example:3000")
				if !errors.Is(err, c.want) || (conn != nil) != (c.want == nil) {
					t.Errorf("got %v, want %v", err, c.want)
				}
				if took := time.Since(start); took != c.took {
					t.Errorf("it took %v, want %v", took, c.took)
				}
			})
		})
	}
}
