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
