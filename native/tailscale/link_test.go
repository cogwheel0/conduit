package main

import (
	"os"
	"os/exec"
	"regexp"
	"slices"
	"strings"
	"testing"
)

// Android refuses apps the socket net.Interfaces needs, and without this
// package tsnet has no other way to list interfaces and cannot start.
func TestAndroidLibraryLinksInterfaceFallback(t *testing.T) {
	script, err := os.ReadFile("build.sh")
	if err != nil {
		t.Fatal(err)
	}
	tags := regexp.MustCompile(`TS_BUILD_TAGS="([^"]+)"`).FindSubmatch(script)
	if tags == nil {
		t.Fatal("build.sh sets no TS_BUILD_TAGS")
	}

	cmd := exec.Command("go", "list", "-deps", "-tags", string(tags[1]), ".")
	cmd.Env = append(os.Environ(), "GOOS=android", "GOARCH=arm64", "CGO_ENABLED=1")
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("go list: %v", err)
	}
	if !slices.Contains(strings.Fields(string(out)), "tailscale.com/feature/androidbin") {
		t.Fatal("libconduit_tailscale.so does not link tailscale.com/feature/androidbin")
	}
}
