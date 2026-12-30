package main

import (
	"context"
	"encoding/json"
	"net"
	"sync"
	"time"
)

const (
	// unansweredLimit is how long a dial over the tailnet stays unanswered
	// before the node's own connections are made anew. The dial goes on, and
	// can still succeed over them.
	unansweredLimit = 10 * time.Second

	// unansweredPause is how long after that a dial may ask for it again: a
	// server that is off answers no dial.
	unansweredPause = time.Minute
)

// rebind makes the node's connections anew, in the background, and emits a
// "rebound" event once it has. Nothing tells the node that they died in silence,
// as they do while a phone sleeps: it says that it is running, and nothing gets
// through until their time limits end them, after two minutes of being awake.
//
// What runs over the tailnet goes on. It does nothing, and returns false, while
// the node isn't running or is at it already.
func (n *conduitNode) rebind(reason string) bool {
	n.mu.Lock()
	if n.closed || n.rebinding || n.tailnet == nil || !n.tailnet.running.Load() {
		n.mu.Unlock()
		return false
	}
	n.rebinding = true
	n.rebinds.Add(1)
	n.mu.Unlock()

	go func() {
		defer n.rebinds.Done()
		start := time.Now()
		err := n.renewConnections()
		n.mu.Lock()
		n.rebinding = false
		n.mu.Unlock()
		event := map[string]any{
			"type":   "rebound",
			"reason": reason,
			"done":   err == nil,
			"ms":     time.Since(start).Milliseconds(),
		}
		if raw, err := json.Marshal(event); err == nil && n.emit != nil {
			n.emit(string(raw))
		}
	}()
	return true
}

// renewConnections reaches into the node as newTailnetDialer does. The calls are
// typed: a tailscale version without them does not build.
func (n *conduitNode) renewConnections() error {
	sys := n.server.Sys()
	sockets := sys.MagicSock.Get()
	// It may have missed that the network changed, with the socket that tells.
	sys.NetMon.Get().InjectEvent()
	// Rebind pings the relay and gives it three seconds before it makes that
	// connection anew, too long for the request that waits. And not after Rebind:
	// a ping of the connection dropped here would then fail, and take down the
	// new one.
	err := sockets.DebugBreakDERPConns()
	sockets.Rebind()
	sockets.ReSTUN("conduit")

	// A device not heard from for some minutes has forgotten the session, which
	// would only show after fifteen seconds without an answer. Its next packet
	// asks for a new one; until then nothing is sent.
	ctx, cancel := context.WithTimeout(n.ctx, 2*time.Second)
	defer cancel()
	status, statusErr := n.local.Status(ctx)
	if statusErr != nil {
		return statusErr
	}
	engine := sys.Engine.Get()
	for key := range status.Peer {
		engine.MarkDevicePeerForHandshake(key)
	}
	return err
}

// unansweredDials calls tell when a dial over the tailnet has no answer after
// limit, and not again within pause. A refusal is an answer.
type unansweredDials struct {
	limit time.Duration
	pause time.Duration
	// tell returns whether it did anything.
	tell func() bool

	mu   sync.Mutex
	told time.Time
}

// watch is dial, watched. elsewhere says whether an address is known not to be
// on the tailnet, and is asked only of a dial without an answer; nil is a dial
// that goes nowhere else.
func (u *unansweredDials) watch(dial dialContextFunc, elsewhere func(addr string) bool) dialContextFunc {
	return func(ctx context.Context, network, addr string) (net.Conn, error) {
		timer := time.AfterFunc(u.limit, func() {
			if elsewhere == nil || !elsewhere(addr) {
				u.unanswered()
			}
		})
		defer timer.Stop()
		return dial(ctx, network, addr)
	}
}

func (u *unansweredDials) unanswered() {
	u.mu.Lock()
	defer u.mu.Unlock()
	// By the wall clock: the other one stands still while a phone sleeps.
	now := time.Now().Round(0)
	if since := now.Sub(u.told); since >= 0 && since < u.pause {
		return
	}
	if u.tell() {
		u.told = now
	}
}
