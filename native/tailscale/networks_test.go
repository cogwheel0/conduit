package main

import "testing"

func TestParseNetworks(t *testing.T) {
	name, list, err := parseNetworks(`{"defaultInterface":"wlan0","interfaces":[
		{"name":"lo","index":1,"mtu":65536,"up":true,"loopback":true,"addresses":["127.0.0.1/8"]},
		{"name":"wlan0","index":21,"mtu":1500,"up":true,"addresses":["192.168.77.5/24","2001:db8::5/64","not an address"]},
		{"name":"dummy0","index":2,"mtu":1500,"addresses":[]}]}`)
	if err != nil {
		t.Fatal(err)
	}
	if name != "wlan0" || len(list) != 3 {
		t.Fatalf("got default %q and %d interfaces", name, len(list))
	}
	if lo := list[0]; !lo.IsLoopback() || !lo.IsUp() {
		t.Errorf("lo is %v; want up and loopback", lo.Flags)
	}
	wlan := list[1]
	if wlan.Index != 21 || wlan.MTU != 1500 || !wlan.IsUp() || wlan.IsLoopback() {
		t.Errorf("wlan0 is %+v", wlan.Interface)
	}
	addrs, err := wlan.Addrs()
	if err != nil || len(addrs) != 2 || addrs[0].String() != "192.168.77.5/24" || addrs[1].String() != "2001:db8::5/64" {
		t.Errorf("wlan0 has %v, %v; its own addresses keep their network size", addrs, err)
	}
	if dummy := list[2]; dummy.IsUp() || dummy.AltAddrs == nil {
		t.Error("an interface without addresses must say so, or Go asks Android for them and is refused")
	}
}

func TestParseNetworksOffline(t *testing.T) {
	name, list, err := parseNetworks(`{"defaultInterface":"","interfaces":[]}`)
	if name != "" || list == nil || len(list) != 0 || err != nil {
		t.Fatalf("got %q, %v, %v", name, list, err)
	}
	if _, _, err := parseNetworks("{"); err == nil {
		t.Fatal("a broken list was taken")
	}
}
