package main

import (
	"testing"

	"tailscale.com/ipn"
)

func TestMemoryStateStoreReadWriteAndInitialLoad(t *testing.T) {
	var writes []string
	store := newMemoryStateStore(
		map[string]string{
			"existing": "aGVsbG8=", // "hello"
		},
		func(key, valueBase64 string) {
			writes = append(writes, key+"="+valueBase64)
		},
	)

	got, err := store.ReadState(ipn.StateKey("existing"))
	if err != nil {
		t.Fatalf("ReadState(existing) unexpected error: %v", err)
	}
	if string(got) != "hello" {
		t.Fatalf("ReadState(existing) = %q, want %q", string(got), "hello")
	}

	if _, err := store.ReadState(ipn.StateKey("missing")); err != ipn.ErrStateNotExist {
		t.Fatalf("ReadState(missing) = %v, want ErrStateNotExist", err)
	}

	if err := store.WriteState(ipn.StateKey("node"), []byte("secret")); err != nil {
		t.Fatalf("WriteState unexpected error: %v", err)
	}
	if len(writes) != 1 || writes[0] != "node=c2VjcmV0" {
		t.Fatalf("unexpected write callbacks: %v", writes)
	}

	got, err = store.ReadState(ipn.StateKey("node"))
	if err != nil || string(got) != "secret" {
		t.Fatalf("ReadState(node) = %q, %v; want secret, nil", string(got), err)
	}

	store.Clear()
	if _, err := store.ReadState(ipn.StateKey("node")); err != ipn.ErrStateNotExist {
		t.Fatalf("ReadState after Clear = %v, want ErrStateNotExist", err)
	}
}

func TestMemoryStateStoreDeletesOnNilOrEmptyWrite(t *testing.T) {
	var writes []string
	store := newMemoryStateStore(
		map[string]string{
			"profile": "cHJlZnM=", // "prefs"
			"machine": "a2V5",     // "key"
			"cleared": "",         // a deletion the host stored as a write
		},
		func(key, valueBase64 string) {
			writes = append(writes, key+"="+valueBase64)
		},
	)

	if _, err := store.ReadState(ipn.StateKey("cleared")); err != ipn.ErrStateNotExist {
		t.Fatalf("ReadState(cleared) = %v, want ErrStateNotExist", err)
	}

	if err := store.WriteState(ipn.StateKey("profile"), nil); err != nil {
		t.Fatalf("WriteState(profile, nil) unexpected error: %v", err)
	}
	if err := store.WriteState(ipn.StateKey("machine"), []byte{}); err != nil {
		t.Fatalf("WriteState(machine, empty) unexpected error: %v", err)
	}
	// Deleting what is not there reports nothing.
	if err := store.WriteState(ipn.StateKey("missing"), nil); err != nil {
		t.Fatalf("WriteState(missing, nil) unexpected error: %v", err)
	}

	for _, key := range []string{"profile", "machine"} {
		if _, err := store.ReadState(ipn.StateKey(key)); err != ipn.ErrStateNotExist {
			t.Fatalf("ReadState(%s) after delete = %v, want ErrStateNotExist", key, err)
		}
	}
	if len(writes) != 2 || writes[0] != "profile=" || writes[1] != "machine=" {
		t.Fatalf("deletions reported as %v, want [profile= machine=]", writes)
	}
}
