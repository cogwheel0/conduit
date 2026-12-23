package main

import (
	"context"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"tailscale.com/client/local"
	"tailscale.com/tsnet"
)

// newFakeLocalClient points a LocalAPI client at h instead of a tsnet node.
func newFakeLocalClient(t *testing.T, h http.Handler) *local.Client {
	t.Helper()
	srv := httptest.NewServer(h)
	t.Cleanup(srv.Close)
	addr := srv.Listener.Addr().String()
	return &local.Client{
		Dial: func(ctx context.Context, _, _ string) (net.Conn, error) {
			return (&net.Dialer{}).DialContext(ctx, "tcp", addr)
		},
		OmitAuth: true,
	}
}

// newProxyDialing is a proxy that knows of no server set to Always: every
// request goes through dial.
func newProxyDialing(dial dialContextFunc) (*localTailscaleProxy, error) {
	proxy, err := newLocalTailscaleProxy(dial, func(context.Context, string, string) (net.Conn, error) {
		return nil, errNoTailnetRoute
	})
	if err == nil {
		proxy.setTailnetOnly(map[string]bool{})
	}
	return proxy, err
}

func newTestProxy(t *testing.T) *localTailscaleProxy {
	t.Helper()
	proxy, err := newProxyDialing(func(context.Context, string, string) (net.Conn, error) {
		return nil, net.ErrClosed
	})
	if err != nil {
		t.Fatalf("newLocalTailscaleProxy: %v", err)
	}
	t.Cleanup(func() { _ = proxy.Close() })
	return proxy
}

type statusRecorder struct {
	mu     sync.Mutex
	states []string
}

func (r *statusRecorder) emit(payload string) {
	var ev statusEvent
	if err := json.Unmarshal([]byte(payload), &ev); err != nil || ev.Type != "status" {
		return
	}
	r.mu.Lock()
	r.states = append(r.states, ev.State)
	r.mu.Unlock()
}

func (r *statusRecorder) snapshot() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.states...)
}

// recv fails the test instead of hanging when ch never delivers.
func recv[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(10 * time.Second):
		t.Fatal("timed out")
		panic("unreachable")
	}
}

func TestStaleStatusReadNeverLandsAfterANewerOne(t *testing.T) {
	// Each status request waits for the reply the test hands it.
	arrived := make(chan chan string)
	mux := http.NewServeMux()
	mux.HandleFunc("/localapi/v0/status", func(w http.ResponseWriter, r *http.Request) {
		reply := make(chan string)
		select {
		case arrived <- reply:
		case <-r.Context().Done():
			return
		}
		select {
		case body := <-reply:
			_, _ = io.WriteString(w, body)
		case <-r.Context().Done():
		}
	})
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	rec := &statusRecorder{}
	n := &conduitNode{
		local:      newFakeLocalClient(t, mux),
		proxy:      newTestProxy(t),
		emit:       rec.emit,
		ctx:        ctx,
		cancel:     cancel,
		lastStatus: statusEvent{Type: "status", State: "starting"},
	}

	olderDone := make(chan struct{})
	go func() {
		defer close(olderDone)
		n.refreshAndEmit()
	}()
	replyOlder := recv(t, arrived)

	newerDone := make(chan struct{})
	go func() {
		defer close(newerDone)
		n.refreshAndEmit()
	}()
	replyNewer := recv(t, arrived)

	replyNewer <- `{"BackendState":"NeedsLogin","AuthURL":"https://login.example.test/a"}`
	recv(t, newerDone)
	replyOlder <- `{"BackendState":"Running"}`
	recv(t, olderDone)

	if got := rec.snapshot(); len(got) != 1 || got[0] != "needs_login" {
		t.Fatalf("emitted states = %v, want [needs_login]", got)
	}
	n.mu.RLock()
	state := n.lastStatus.State
	n.mu.RUnlock()
	if state != "needs_login" {
		t.Fatalf("lastStatus.State = %q, want needs_login", state)
	}
}

// heldStatusTransport answers each status request with the body the test
// sends on reply, ignoring cancellation so a read can succeed after close.
type heldStatusTransport struct {
	arrived chan struct{}
	reply   chan string
}

func (h *heldStatusTransport) RoundTrip(*http.Request) (*http.Response, error) {
	h.arrived <- struct{}{}
	return &http.Response{
		StatusCode: http.StatusOK,
		Body:       io.NopCloser(strings.NewReader(<-h.reply)),
	}, nil
}

func TestStatusReadThatSucceedsAfterCloseKeepsTheNodeStopped(t *testing.T) {
	held := &heldStatusTransport{arrived: make(chan struct{}), reply: make(chan string)}
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	watchDone := make(chan struct{})
	close(watchDone)
	rec := &statusRecorder{}
	n := &conduitNode{
		server:     &tsnet.Server{},
		local:      &local.Client{Transport: held, OmitAuth: true},
		proxy:      newTestProxy(t),
		emit:       rec.emit,
		ctx:        ctx,
		cancel:     cancel,
		watchDone:  watchDone,
		lastStatus: statusEvent{Type: "status", State: "connecting"},
	}

	readDone := make(chan statusEvent)
	go func() {
		ev, _ := n.refreshStatus()
		readDone <- ev
	}()
	recv(t, held.arrived)
	n.close()
	held.reply <- `{"BackendState":"Running"}`

	if ev := recv(t, readDone); ev.State != "stopped" || ev.ProxyPort != 0 || ev.ProxyPassword != "" {
		t.Fatalf("read after close returned state %q, proxy port %d; want stopped with no proxy", ev.State, ev.ProxyPort)
	}
	n.mu.RLock()
	state := n.lastStatus.State
	n.mu.RUnlock()
	if state != "stopped" {
		t.Fatalf("lastStatus.State = %q, want stopped", state)
	}
	if got := rec.snapshot(); len(got) != 1 || got[0] != "stopped" {
		t.Fatalf("emitted states = %v, want [stopped]", got)
	}
}

func TestCloseReturnsOnlyAfterTheStatusWatcherExits(t *testing.T) {
	watching := make(chan struct{}, 1)
	stop := make(chan struct{})
	mux := http.NewServeMux()
	mux.HandleFunc("/localapi/v0/status", func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, `{"BackendState":"Running"}`)
	})
	mux.HandleFunc("/localapi/v0/watch-ipn-bus", func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
		w.(http.Flusher).Flush()
		select {
		case watching <- struct{}{}:
		default:
		}
		select {
		case <-r.Context().Done():
		case <-stop:
		}
	})
	lc := newFakeLocalClient(t, mux)
	t.Cleanup(func() { close(stop) })
	rec := &statusRecorder{}
	n := runConduitNode(&tsnet.Server{}, newMemoryStateStore(nil, nil), newTestProxy(t), nil, lc, rec.emit, "")

	// The watcher is blocked reading the bus.
	recv(t, watching)

	closed := make(chan struct{})
	go func() {
		n.close()
		close(closed)
	}()
	recv(t, closed)

	select {
	case <-n.watchDone:
	default:
		t.Fatal("close returned while the status watcher was still running")
	}
	got := rec.snapshot()
	if len(got) == 0 || got[len(got)-1] != "stopped" {
		t.Fatalf("emitted states = %v, want stopped last", got)
	}
}
