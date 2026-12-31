package main

import (
	"context"
	"net"
	"syscall"
	"testing"
	"testing/synctest"
	"time"
)

func TestANodeThatIsNotRunningIsLeftAlone(t *testing.T) {
	node := &conduitNode{tailnet: &tailnetDialer{}}
	if node.rebind("front") {
		t.Error("one still starting")
	}
	node.tailnet.running.Store(true)
	node.closed = true
	if node.rebind("front") {
		t.Error("one that was stopped")
	}
}

func TestWhichDialsAreUnanswered(t *testing.T) {
	const address = "ferry.example:80"
	silent := func(ctx context.Context, _, _ string) (net.Conn, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	refused := func(context.Context, string, string) (net.Conn, error) {
		return nil, syscall.ECONNREFUSED
	}
	// The lookup of a name hangs on the same connections.
	unknown := func(string) bool { time.Sleep(time.Second); return false }
	for _, c := range []struct {
		name      string
		dial      dialContextFunc
		elsewhere func(string) bool
		idle      bool
		// lasts is each of three dials, one after the other.
		lasts time.Duration
		want  int
	}{
		{name: "one asks, and not again within the minute", dial: silent, lasts: 15 * time.Second, want: 1},
		{name: "after a minute it may again", dial: silent, lasts: time.Minute, want: 3},
		{name: "answered or given up before the limit", dial: silent, lasts: 9 * time.Second, want: 0},
		{name: "a refusal is an answer", dial: refused, lasts: time.Minute, want: 0},
		{name: "elsewhere", dial: silent, elsewhere: func(addr string) bool { return addr == address }, lasts: time.Minute, want: 0},
		{name: "not known to be elsewhere", dial: silent, elsewhere: unknown, lasts: 15 * time.Second, want: 1},
		{name: "one that did nothing takes no turn", dial: silent, idle: true, lasts: 15 * time.Second, want: 3},
	} {
		t.Run(c.name, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				told := 0
				dials := &unansweredDials{
					limit: unansweredLimit, pause: unansweredPause,
					tell: func() bool {
						told++
						return !c.idle
					},
				}
				dial := dials.watch(c.dial, c.elsewhere)
				for range 3 {
					ctx, cancel := context.WithTimeout(t.Context(), c.lasts)
					_, _ = dial(ctx, "tcp", address)
					cancel()
				}
				synctest.Wait()
				if told != c.want {
					t.Errorf("told %d times, want %d", told, c.want)
				}
			})
		})
	}
}
