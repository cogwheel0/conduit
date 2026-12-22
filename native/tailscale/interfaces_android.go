package main

import "C"

import (
	"errors"
	"sync/atomic"

	"tailscale.com/net/netmon"
)

// Android 11 and later refuse apps the netlink socket Go lists network
// interfaces with, so the app hands the list over.
var androidInterfaces atomic.Pointer[[]netmon.Interface]

func init() {
	netmon.RegisterInterfaceGetter(func() ([]netmon.Interface, error) {
		if list := androidInterfaces.Load(); list != nil {
			return *list, nil
		}
		return nil, errors.New("no network list from Android")
	})
}

// conduit_ts_set_networks takes the phone's networks, before a node starts
// and on each change, and has the running nodes look at them.
//
//export conduit_ts_set_networks
func conduit_ts_set_networks(networksJSON *C.char) {
	defaultInterface, interfaces, err := parseNetworks(C.GoString(networksJSON))
	if err != nil {
		return
	}
	androidInterfaces.Store(&interfaces)
	// Without its name, netmon takes no change for one that needs new sockets.
	netmon.UpdateLastKnownDefaultRouteInterface(defaultInterface)

	nodesMu.RLock()
	defer nodesMu.RUnlock()
	for _, entry := range nodes {
		entry.node.server.Sys().NetMon.Get().InjectEvent()
	}
}
