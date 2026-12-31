package main

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"sync"
	"sync/atomic"
	"time"

	"tailscale.com/net/connreject"
	"tailscale.com/types/ipproto"
	"tailscale.com/wgengine"
)

// errNotAllowed is a dial that the other device turned away: the tailnet's
// access rules don't let this one in there, or it lets nobody in.
var errNotAllowed = errors.New("this device is not allowed to connect there")

const (
	// notReachedHeader is on the proxy's own answer to a request that did not
	// get to its server, and on no other: a server's own is dropped. It says
	// whether the request ended with errNotAllowed.
	notReachedHeader     = "Conduit-Tailscale-Not-Reached"
	notReachedNotAllowed = "not-allowed"
	notReachedFailed     = "failed"

	// notAllowedStatus is the proxy's answer to a CONNECT that did. The app's
	// HTTP client tells no more of one than this line.
	notAllowedStatus = "HTTP/1.1 502 Tailscale Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"

	// othersMayAnswerFor is how long a name's other addresses still have once
	// one was turned away. They are often the same device's, which says nothing
	// of an IPv6 one.
	othersMayAnswerFor = 3 * time.Second
)

// notAllowedDials ends the dials to an address that its device turned away. The
// device says so at once, but the library only notes it, and the dial would wait
// for an answer until it runs out of time. Told for IPv4 addresses only.
type notAllowedDials struct {
	mu      sync.Mutex
	next    uint64
	waiting map[netip.AddrPort]map[uint64]func()
}

type connectFunc = func(ctx context.Context, dst netip.AddrPort) (net.Conn, error)

// watch is connect, ended with errNotAllowed when heard says so of its address.
func (d *notAllowedDials) watch(connect connectFunc) connectFunc {
	return func(ctx context.Context, dst netip.AddrPort) (net.Conn, error) {
		ctx, end := context.WithCancelCause(ctx)
		defer end(nil)
		defer d.wait(dst, func() { end(errNotAllowed) })()
		conn, err := connect(ctx, dst)
		if err != nil && errors.Is(context.Cause(ctx), errNotAllowed) {
			if name, ok := ctx.Value(turnedAwayKey{}).(*turnedAway); ok && !name.told.Swap(true) {
				time.AfterFunc(othersMayAnswerFor, name.end)
			}
			return nil, errNotAllowed
		}
		return conn, err
	}
}

type turnedAwayKey struct{}

// turnedAway is the dial of a name, told of its first address turned away.
type turnedAway struct {
	told atomic.Bool
	end  func()
}

// saysNotAllowed is dial, which may try several addresses of a name side by side.
// Where one is turned away and no other answers, that is what it ends with.
func saysNotAllowed(dial dialContextFunc) dialContextFunc {
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		ctx, end := context.WithCancel(ctx)
		defer end()
		name := &turnedAway{end: end}
		conn, err := dial(context.WithValue(ctx, turnedAwayKey{}, name), network, addr)
		if err != nil && name.told.Load() {
			return nil, errNotAllowed
		}
		return conn, err
	}
}

func (d *notAllowedDials) wait(dst netip.AddrPort, end func()) (forget func()) {
	d.mu.Lock()
	defer d.mu.Unlock()
	id := d.next
	d.next++
	if d.waiting == nil {
		d.waiting = map[netip.AddrPort]map[uint64]func(){}
	}
	if d.waiting[dst] == nil {
		d.waiting[dst] = map[uint64]func(){}
	}
	d.waiting[dst][id] = end
	return func() {
		d.mu.Lock()
		defer d.mu.Unlock()
		delete(d.waiting[dst], id)
		if len(d.waiting[dst]) == 0 {
			delete(d.waiting, dst)
		}
	}
}

// heard takes what the library notes of connections that came to nothing. Only
// the device's own final word counts: a timeout is a guess, and a device that
// can't pass a connection on has not turned it away.
func (d *notAllowedDials) heard(event connreject.Event) {
	if event.Direction != connreject.Outgoing ||
		event.Source != connreject.SourceTSMPRecv ||
		event.Proto != ipproto.TCP ||
		event.MaybeBroken ||
		event.Reason != connreject.ReasonACL && event.Reason != connreject.ReasonShields {
		return
	}
	d.mu.Lock()
	defer d.mu.Unlock()
	for _, end := range d.waiting[event.Dst] {
		end()
	}
}

// listenTo has engine tell heard. The library keeps the method off its interface
// (https://pkg.go.dev/tailscale.com/wgengine), so an update could take it away:
// a test says so.
func (d *notAllowedDials) listenTo(engine wgengine.Engine) bool {
	told, ok := engine.(interface {
		SetConnRejectCallback(func(connreject.Event))
	})
	if ok {
		told.SetConnRejectCallback(d.heard)
	}
	return ok
}

// refuseRequest answers a request whose dial failed with err.
func refuseRequest(w http.ResponseWriter, what string, err error) {
	why := notReachedFailed
	if errors.Is(err, errNotAllowed) {
		why = notReachedNotAllowed
	}
	w.Header().Set(notReachedHeader, why)
	http.Error(w, what+err.Error(), http.StatusBadGateway)
}

// refuseConnect answers a CONNECT whose dial failed with err.
func refuseConnect(w http.ResponseWriter, err error) {
	if errors.Is(err, errNotAllowed) {
		if hijacker, ok := w.(http.Hijacker); ok {
			if conn, _, hijackErr := hijacker.Hijack(); hijackErr == nil {
				_, _ = conn.Write([]byte(notAllowedStatus))
				_ = conn.Close()
				return
			}
		}
	}
	refuseRequest(w, "Tailscale dial failed: ", err)
}
