package main

import (
	"context"
	"net"
	"syscall"
	"testing"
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
	silent := func(ctx context.Context, _, _ string) (net.Conn, error) {
		<-ctx.Done()
		return nil, ctx.Err()
	}
	refused := func(context.Context, string, string) (net.Conn, error) {
		return nil, syscall.ECONNREFUSED
	}
	const limit = 20 * time.Millisecond
	for _, c := range []struct {
		name    string
		dial    dialContextFunc
		tailnet bool
		idle    bool
		pause   time.Duration
		want    int
	}{
		{name: "one asks, and not again within the pause", dial: silent, tailnet: true, pause: time.Minute, want: 1},
		{name: "after the pause it may again", dial: silent, tailnet: true, want: 3},
		{name: "a refusal is an answer", dial: refused, tailnet: true, want: 0},
		{name: "not over the tailnet", dial: silent, want: 0},
		{name: "one that did nothing takes no turn", dial: silent, tailnet: true, idle: true, pause: time.Minute, want: 3},
	} {
		t.Run(c.name, func(t *testing.T) {
			told := make(chan struct{}, 8)
			dials := &unansweredDials{
				limit: limit, pause: c.pause,
				overTailnet: func(string) bool { return c.tailnet },
				tell: func() bool {
					told <- struct{}{}
					return !c.idle
				},
			}
			dial := dials.watch(c.dial)
			for range 3 {
				ctx, cancel := context.WithTimeout(context.Background(), 5*limit)
				_, _ = dial(ctx, "tcp", "100.64.0.7:80")
				cancel()
			}
			if got := len(told); got != c.want {
				t.Errorf("told %d times, want %d", got, c.want)
			}
		})
	}
}
