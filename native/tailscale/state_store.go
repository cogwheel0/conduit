package main

import (
	"encoding/base64"
	"encoding/json"
	"sync"

	"tailscale.com/ipn"
)

// memoryStateStore persists tsnet node identity and preferences in memory while
// notifying the Dart host of every mutation so Conduit can save them in
// platform secure storage (Keychain / Android Keystore).
type memoryStateStore struct {
	mu      sync.RWMutex
	data    map[ipn.StateKey][]byte
	onWrite func(key string, valueBase64 string)
}

func newMemoryStateStore(
	initial map[string]string,
	onWrite func(key string, valueBase64 string),
) *memoryStateStore {
	data := make(map[ipn.StateKey][]byte, len(initial))
	for key, encoded := range initial {
		// An empty value is a deletion the host has kept as a write.
		if decoded, err := base64.StdEncoding.DecodeString(encoded); err == nil && len(decoded) > 0 {
			data[ipn.StateKey(key)] = decoded
		}
	}
	return &memoryStateStore{
		data:    data,
		onWrite: onWrite,
	}
}

func (s *memoryStateStore) ReadState(id ipn.StateKey) ([]byte, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()

	raw, ok := s.data[id]
	if !ok {
		return nil, ipn.ErrStateNotExist
	}
	out := make([]byte, len(raw))
	copy(out, raw)
	return out, nil
}

// WriteState deletes id when bs is nil, as ipn.StateStore requires, and also
// when bs is empty: the host keeps values as base64 strings, so a deletion
// reaches it as an empty value and the two cannot be told apart.
func (s *memoryStateStore) WriteState(id ipn.StateKey, bs []byte) error {
	if len(bs) == 0 {
		s.mu.Lock()
		_, existed := s.data[id]
		delete(s.data, id)
		cb := s.onWrite
		s.mu.Unlock()

		if existed && cb != nil {
			cb(string(id), "")
		}
		return nil
	}

	cp := make([]byte, len(bs))
	copy(cp, bs)

	s.mu.Lock()
	s.data[id] = cp
	cb := s.onWrite
	s.mu.Unlock()

	if cb != nil {
		cb(string(id), base64.StdEncoding.EncodeToString(cp))
	}
	return nil
}

func (s *memoryStateStore) Clear() {
	s.mu.Lock()
	clear(s.data)
	s.mu.Unlock()
}

type stateWriteEvent struct {
	Type        string `json:"type"`
	Key         string `json:"key"`
	ValueBase64 string `json:"valueBase64"`
}

func marshalStateWriteEvent(key, valueBase64 string) string {
	b, _ := json.Marshal(stateWriteEvent{
		Type:        "state_write",
		Key:         key,
		ValueBase64: valueBase64,
	})
	return string(b)
}
