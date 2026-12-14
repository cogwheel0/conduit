package main

import (
	"sync/atomic"
	"testing"
)

func TestCallbackGateDropsEventsOnceShut(t *testing.T) {
	var calls atomic.Int32
	gate := newCallbackGate(func(string) { calls.Add(1) })

	gate.emit("before")
	gate.shut()
	gate.emit("after")

	if got := calls.Load(); got != 1 {
		t.Fatalf("callback ran %d times, want 1 (none after shut)", got)
	}
}

func TestCallbackGateShutWaitsForAnEventInProgress(t *testing.T) {
	entered := make(chan struct{})
	release := make(chan struct{})
	var finished atomic.Bool
	gate := newCallbackGate(func(string) {
		close(entered)
		<-release
		finished.Store(true)
	})

	go gate.emit("in progress")
	<-entered
	go close(release)
	gate.shut()

	if !finished.Load() {
		t.Fatal("shut returned while the callback was still running")
	}
}
