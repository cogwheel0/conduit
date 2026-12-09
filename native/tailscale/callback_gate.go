package main

import "sync"

// callbackGate stands between a node's goroutines and the host's event
// callback. The host frees that callback as soon as conduit_ts_stop or
// conduit_ts_logout returns (calling it afterwards is undefined behaviour in
// Dart's NativeCallable), so shut waits out an event in progress and every
// later one is dropped.
type callbackGate struct {
	mu     sync.RWMutex
	closed bool
	invoke func(payload string)
}

func newCallbackGate(invoke func(payload string)) *callbackGate {
	return &callbackGate{invoke: invoke}
}

func (g *callbackGate) emit(payload string) {
	g.mu.RLock()
	defer g.mu.RUnlock()
	if g.closed || g.invoke == nil {
		return
	}
	g.invoke(payload)
}

func (g *callbackGate) shut() {
	g.mu.Lock()
	g.closed = true
	g.mu.Unlock()
}
