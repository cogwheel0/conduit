package main

// Android 11 and later refuse apps the netlink socket Go lists network
// interfaces with, and tsnet does not start without that list. This registers
// Tailscale's fallback, which tsnet leaves out unless a program imports it.
import _ "tailscale.com/feature/androidbin"
