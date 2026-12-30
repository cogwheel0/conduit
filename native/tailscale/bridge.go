package main

/*
#include <stdint.h>
#include <stdlib.h>

typedef void (*conduit_ts_event_cb)(int64_t handle, const char* json_utf8);

static inline void invoke_conduit_ts_event_cb(
    conduit_ts_event_cb cb,
    int64_t handle,
    const char* json_utf8
) {
  if (cb != NULL) {
    cb(handle, json_utf8);
  }
}
*/
import "C"

import (
	"encoding/json"
	"sync"
	"sync/atomic"
	"unsafe"
)

const bridgeVersion = "1.0.0"

type nodeEntry struct {
	node *conduitNode
	gate *callbackGate
}

var (
	nextHandle atomic.Int64
	nodesMu    sync.RWMutex
	nodes      = map[int64]nodeEntry{}
)

func setErrorOut(errOut **C.char, msg string) {
	if errOut != nil {
		*errOut = C.CString(msg)
	}
}

//export conduit_ts_version
func conduit_ts_version() *C.char {
	return C.CString(bridgeVersion)
}

//export conduit_ts_free_string
func conduit_ts_free_string(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

//export conduit_ts_start
func conduit_ts_start(
	configJSON *C.char,
	callback C.conduit_ts_event_cb,
	errorOut **C.char,
) C.int64_t {
	var cfg startConfig
	if configJSON != nil {
		raw := C.GoString(configJSON)
		if err := json.Unmarshal([]byte(raw), &cfg); err != nil {
			setErrorOut(errorOut, "invalid config json: "+err.Error())
			return 0
		}
	}

	handle := nextHandle.Add(1)
	var invoke func(string)
	if callback != nil {
		invoke = func(payload string) {
			// Ownership of cPayload transfers to the callback receiver, which
			// must release it with conduit_ts_free_string (required for
			// Dart's async NativeCallable.listener).
			cPayload := C.CString(payload)
			C.invoke_conduit_ts_event_cb(callback, C.int64_t(handle), cPayload)
		}
	}
	gate := newCallbackGate(invoke)

	node, err := startConduitNode(cfg, gate.emit)
	if err != nil {
		gate.shut()
		setErrorOut(errorOut, err.Error())
		return 0
	}

	nodesMu.Lock()
	nodes[handle] = nodeEntry{node: node, gate: gate}
	nodesMu.Unlock()

	return C.int64_t(handle)
}

//export conduit_ts_status
func conduit_ts_status(handle C.int64_t) *C.char {
	nodesMu.RLock()
	node := nodes[int64(handle)].node
	nodesMu.RUnlock()
	if node == nil {
		return C.CString(`{"type":"status","state":"stopped","backendState":"Stopped","selfIps":[],"proxyPort":0,"peers":[]}`)
	}
	return C.CString(node.statusJSON())
}

// conduit_ts_check_route asks whether the tailnet reaches addr (host:port).
// It returns at once, 0 when there is no such node; the answer is an event
// of type "route" with this id.
//
//export conduit_ts_check_route
func conduit_ts_check_route(handle C.int64_t, id C.int64_t, addr *C.char) C.int32_t {
	nodesMu.RLock()
	node := nodes[int64(handle)].node
	nodesMu.RUnlock()
	if node == nil || addr == nil {
		return 0
	}
	go node.checkRoute(int64(id), C.GoString(addr))
	return 1
}

// conduit_ts_rebind makes the node's connections anew, as the app comes back
// after a while away ([conduitNode.rebind]). It returns at once, 0 when it does
// nothing; what came of it is an event of type "rebound".
//
//export conduit_ts_rebind
func conduit_ts_rebind(handle C.int64_t) C.int32_t {
	nodesMu.RLock()
	node := nodes[int64(handle)].node
	nodesMu.RUnlock()
	if node == nil || !node.rebind("front") {
		return 0
	}
	return 1
}

// conduit_ts_set_tailnet_only names the hosts the proxy reaches over the
// tailnet or not at all, whoever asks: a JSON object, true for a host whose
// server is saved, which ends what runs to it over the device's own network;
// null is every host, as before the first call.
//
//export conduit_ts_set_tailnet_only
func conduit_ts_set_tailnet_only(handle C.int64_t, hostsJSON *C.char) {
	nodesMu.RLock()
	node := nodes[int64(handle)].node
	nodesMu.RUnlock()
	if node == nil {
		return
	}
	var hosts map[string]bool
	if hostsJSON != nil {
		if err := json.Unmarshal([]byte(C.GoString(hostsJSON)), &hosts); err != nil {
			hosts = nil
		}
	}
	node.proxy.setTailnetOnly(hosts)
}

//export conduit_ts_logout
func conduit_ts_logout(handle C.int64_t, errorOut **C.char) C.int32_t {
	nodesMu.Lock()
	entry, ok := nodes[int64(handle)]
	delete(nodes, int64(handle))
	nodesMu.Unlock()

	if !ok {
		return 0
	}
	err := entry.node.logout()
	entry.gate.shut()
	if err != nil {
		setErrorOut(errorOut, err.Error())
		return 1
	}
	return 0
}

//export conduit_ts_stop
func conduit_ts_stop(handle C.int64_t) {
	nodesMu.Lock()
	entry, ok := nodes[int64(handle)]
	delete(nodes, int64(handle))
	nodesMu.Unlock()

	if ok {
		entry.node.close()
		entry.gate.shut()
	}
}

func main() {}
