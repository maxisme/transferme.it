// Package realtime fans out transfer state-change notifications to
// connected devices over WebSocket. Delivery is best-effort: dropped
// events are fine because clients reconcile via the inbox endpoint.
package realtime

import (
	"sync"

	"github.com/google/uuid"
)

type Event struct {
	Type       string `json:"type"`
	TransferID string `json:"transfer_id"`
}

const shardCount = 32

type shard struct {
	mu   sync.Mutex
	subs map[uuid.UUID]map[chan []byte]struct{}
}

// shards spread lock contention across devices.
type Hub struct {
	shards [shardCount]*shard
}

func NewHub() *Hub {
	h := &Hub{}
	for i := range h.shards {
		h.shards[i] = &shard{subs: make(map[uuid.UUID]map[chan []byte]struct{})}
	}
	return h
}

func (h *Hub) shardFor(device uuid.UUID) *shard {
	return h.shards[device[0]%shardCount]
}

// Callers must call the returned cancel func to unregister, or the
// subscription leaks.
func (h *Hub) Subscribe(device uuid.UUID) (chan []byte, func()) {
	s := h.shardFor(device)
	ch := make(chan []byte, 16)

	s.mu.Lock()
	if s.subs[device] == nil {
		s.subs[device] = make(map[chan []byte]struct{})
	}
	s.subs[device][ch] = struct{}{}
	s.mu.Unlock()

	cancel := func() {
		s.mu.Lock()
		delete(s.subs[device], ch)
		if len(s.subs[device]) == 0 {
			delete(s.subs, device)
		}
		s.mu.Unlock()
	}
	return ch, cancel
}

// Publish never blocks: a subscriber with a full buffer just misses the
// event (safe, see package doc).
func (h *Hub) Publish(device uuid.UUID, payload []byte) {
	s := h.shardFor(device)
	s.mu.Lock()
	defer s.mu.Unlock()
	for ch := range s.subs[device] {
		select {
		case ch <- payload:
		default:
		}
	}
}
