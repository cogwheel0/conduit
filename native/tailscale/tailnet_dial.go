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
	// over the tailnet. It answers for the first address of a name; one that
	// was looked up leaves them all in its context ([notingLookup]).
	plan    func(ctx context.Context, network, addr string) (netip.AddrPort, bool, error)
	connect func(ctx context.Context, dst netip.AddrPort) (net.Conn, error)
}

// newTailnetDialer needs a started server.
func newTailnetDialer(srv *tsnet.Server) *tailnetDialer {
	dialer := srv.Sys().Dialer.Get()
	// tsnet sets the same lookup. It is asked only for names the tailnet does
	// not know itself, so a device's stays with it.
	dialer.SetUserDialResolver(notingLookup(srv.LookupIP))
	// In its place, so that a dial which may go either way is watched as well.
	// Nothing dials before the node has signed in.
	notAllowed := &notAllowedDials{}
	notAllowed.listenTo(srv.Sys().Engine.Get())
	dialer.NetstackDialTCP = notAllowed.watch(dialer.NetstackDialTCP)
	return &tailnetDialer{
		plan: dialer.UserDialPlan,
		// The node's own network stack: it has no way to the device's.
		connect: dialer.NetstackDialTCP,
	}
}

type lookedUpKey struct{}

// notingLookup is lookup as the node's dialer takes it, which keeps the
// addresses it found in the *[]netip.AddrPort the context has, if any.
func notingLookup(lookup func(ctx context.Context, network, host string) ([]netip.Addr, error)) func(ctx context.Context, network, host string, port uint16) ([]netip.AddrPort, error) {
	return func(ctx context.Context, network, host string, port uint16) ([]netip.AddrPort, error) {
		ips, err := lookup(ctx, network, host)
		if err != nil {
			return nil, err
		}
		found := make([]netip.AddrPort, 0, len(ips))
		for _, ip := range ips {
			found = append(found, netip.AddrPortFrom(ip.Unmap(), port))
		}
		if noted, ok := ctx.Value(lookedUpKey{}).(*[]netip.AddrPort); ok {
			*noted = found
		}
		return found, nil
	}
}

// routes returns the addresses of addr (host:port) the tailnet reaches, or
// errNoTailnetRoute when it reaches none.
func (d *tailnetDialer) routes(ctx context.Context, addr string) ([]netip.AddrPort, error) {
	if !d.running.Load() {
		return nil, errNodeNotRunning
	}
	var found []netip.AddrPort
	dst, viaTailnet, err := d.plan(context.WithValue(ctx, lookedUpKey{}, &found), "tcp", addr)
	if err != nil {
		return nil, noRouteIfNotFound(err)
	}
	var routed []netip.AddrPort
	if viaTailnet {
		routed = append(routed, dst)
	}
	// Another address of a name that was looked up may have a route, or
	// answer when the first doesn't.
	var unplanned error
	for _, other := range found {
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
