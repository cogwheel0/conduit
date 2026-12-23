package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	"tailscale.com/net/netx"
	"tailscale.com/tsnet"
)

var (
	errNoTailnetRoute = errors.New("no tailnet route to this address")
	errNodeNotRunning = errors.New("the node is not running")
)

// tailnetDialer reaches an address over the tailnet or not at all.
// tsnet.Server.Dial hands an address without a tailnet route to the device's
// own network, which a server set to Always use Tailscale must never see.
type tailnetDialer struct {
	// running says whether the routes are known: before, no address has one.
	running atomic.Bool
	// plan resolves addr as the node does and says whether it is reached
	// over the tailnet. It answers for one address of a name.
	plan    func(ctx context.Context, network, addr string) (netip.AddrPort, bool, error)
	lookup  func(ctx context.Context, network, host string) ([]netip.Addr, error)
	connect func(ctx context.Context, dst netip.AddrPort) (net.Conn, error)
}

// newTailnetDialer needs a started server.
func newTailnetDialer(srv *tsnet.Server) *tailnetDialer {
	dialer := srv.Sys().Dialer.Get()
	return &tailnetDialer{
		plan:   dialer.UserDialPlan,
		lookup: srv.LookupIP,
		// The node's own network stack: it has no way to the device's.
		connect: dialer.NetstackDialTCP,
	}
}

// routes returns the addresses of addr (host:port) the tailnet reaches, or
// errNoTailnetRoute when it reaches none.
func (d *tailnetDialer) routes(ctx context.Context, addr string) ([]netip.AddrPort, error) {
	if !d.running.Load() {
		return nil, errNodeNotRunning
	}
	dst, viaTailnet, err := d.plan(ctx, "tcp", addr)
	if err != nil {
		return nil, noRouteIfNotFound(err)
	}
	if viaTailnet {
		return []netip.AddrPort{dst}, nil
	}
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	if _, err := netip.ParseAddr(host); err == nil {
		return nil, errNoTailnetRoute
	}
	// Another address of the name may have a route.
	ips, err := d.lookup(ctx, "ip", host)
	if err != nil {
		return nil, noRouteIfNotFound(err)
	}
	var routed []netip.AddrPort
	for _, ip := range ips {
		dst := netip.AddrPortFrom(ip, dst.Port())
		if _, viaTailnet, err := d.plan(ctx, "tcp", dst.String()); err == nil && viaTailnet {
			routed = append(routed, dst)
		}
	}
	if len(routed) == 0 {
		return nil, errNoTailnetRoute
	}
	return routed, nil
}

// dial connects to an address routes checked, never to the name again: it
// could resolve to another one meanwhile.
func (d *tailnetDialer) dial(ctx context.Context, _, addr string) (net.Conn, error) {
	routed, err := d.routes(ctx, addr)
	if err != nil {
		return nil, err
	}
	return netx.RaceDial(ctx, routed, func(ctx context.Context, _, address string) (net.Conn, error) {
		dst, err := netip.ParseAddrPort(address)
		if err != nil {
			return nil, err
		}
		return d.connect(ctx, dst)
	}, 300*time.Millisecond)
}

// noRouteIfNotFound: a name nobody knows has no address to route.
func noRouteIfNotFound(err error) error {
	var dnsErr *net.DNSError
	if errors.As(err, &dnsErr) && dnsErr.IsNotFound {
		return errNoTailnetRoute
	}
	return err
}
