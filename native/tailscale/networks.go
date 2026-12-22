package main

import (
	"encoding/json"
	"net"

	"tailscale.com/net/netmon"
)

// parseNetworks reads the JSON TailscaleNetworksPlugin.kt sends: the default
// network's interface, empty when there is none, and all interfaces.
func parseNetworks(raw string) (defaultInterface string, interfaces []netmon.Interface, err error) {
	var networks struct {
		DefaultInterface string
		Interfaces       []struct {
			Name         string
			Index, MTU   int
			Up, Loopback bool
			Addresses    []string
		}
	}
	if err := json.Unmarshal([]byte(raw), &networks); err != nil {
		return "", nil, err
	}
	interfaces = []netmon.Interface{}
	for _, from := range networks.Interfaces {
		// Never nil: netmon would ask Go for the addresses, which Android refuses.
		addrs := []net.Addr{}
		for _, address := range from.Addresses {
			if ip, network, err := net.ParseCIDR(address); err == nil {
				addrs = append(addrs, &net.IPNet{IP: ip, Mask: network.Mask})
			}
		}
		var flags net.Flags
		if from.Up {
			flags |= net.FlagUp | net.FlagRunning
		}
		if from.Loopback {
			flags |= net.FlagLoopback
		}
		interfaces = append(interfaces, netmon.Interface{
			Interface: &net.Interface{Index: from.Index, MTU: from.MTU, Name: from.Name, Flags: flags},
			AltAddrs:  addrs,
		})
	}
	return networks.DefaultInterface, interfaces, nil
}
