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

var (
	nextHandle atomic.Int64
	nodesMu    sync.RWMutex
	nodes      = map[int64]*conduitNode{}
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
	emit := func(payload string) {
		if callback == nil {
			return
		}
		// Ownership of cPayload transfers to the callback receiver, which
		// must release it with conduit_ts_free_string (required for
		// Dart's async NativeCallable.listener).
		cPayload := C.CString(payload)
		C.invoke_conduit_ts_event_cb(callback, C.int64_t(handle), cPayload)
	}

	node, err := startConduitNode(cfg, emit)
	if err != nil {
		setErrorOut(errorOut, err.Error())
		return 0
	}

	nodesMu.Lock()
	nodes[handle] = node
	nodesMu.Unlock()

	return C.int64_t(handle)
}

//export conduit_ts_status
func conduit_ts_status(handle C.int64_t) *C.char {
	nodesMu.RLock()
	node := nodes[int64(handle)]
	nodesMu.RUnlock()
	if node == nil {
		return C.CString(`{"type":"status","state":"stopped","backendState":"Stopped","selfIps":[],"proxyPort":0,"peers":[]}`)
	}
	return C.CString(node.statusJSON())
}

//export conduit_ts_logout
func conduit_ts_logout(handle C.int64_t, errorOut **C.char) C.int32_t {
	nodesMu.Lock()
	node := nodes[int64(handle)]
	delete(nodes, int64(handle))
	nodesMu.Unlock()

	if node == nil {
		return 0
	}
	if err := node.logout(); err != nil {
		setErrorOut(errorOut, err.Error())
		return 1
	}
	return 0
}

//export conduit_ts_stop
func conduit_ts_stop(handle C.int64_t) {
	nodesMu.Lock()
	node := nodes[int64(handle)]
	delete(nodes, int64(handle))
	nodesMu.Unlock()

	if node != nil {
		node.close()
	}
}

func main() {}
