package main

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"sync/atomic"
	"time"

	"tailscale.com/net/netx"
	"tailscale.com/net/tsaddr"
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
	// over the tailnet. It answers for the first address of a name.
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
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	var routed []netip.AddrPort
	if viaTailnet {
		routed = append(routed, dst)
	}
	_, err = netip.ParseAddr(host)
	if literal := err == nil; literal || viaTailnet && tsaddr.IsTailscaleIP(dst.Addr()) {
		// An address, or a device's name, which has one.
		if len(routed) == 0 {
			return nil, errNoTailnetRoute
		}
		return routed, nil
	}
	// Another address of the name may have a route, or answer when the first
	// doesn't. With a first one at hand, they are not waited for long.
	if viaTailnet {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 2*time.Second)
		defer cancel()
	}
	ips, err := d.lookup(ctx, "ip", host)
	if err != nil {
		if viaTailnet {
			return routed, nil
		}
		return nil, noRouteIfNotFound(err)
	}
	var unplanned error
	for _, ip := range ips {
		other := netip.AddrPortFrom(ip.Unmap(), dst.Port())
		if other == dst {
			continue
		}
		_, viaTailnet, err := d.plan(ctx, "tcp", other.String())
		if err != nil {
			unplanned = err
		} else if viaTailnet {
			routed = append(routed, other)
		}
	}
	if len(routed) > 0 {
		return routed, nil
	}
	if unplanned != nil {
		return nil, unplanned
	}
	return nil, errNoTailnetRoute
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
