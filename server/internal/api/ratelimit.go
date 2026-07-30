package api

import (
	"sync"
	"time"

	"golang.org/x/time/rate"
)

// keyed hands out an independent token-bucket limiter per key (e.g. IP or
// device id). Once the map grows past 4096 entries, entries idle for longer
// than a full bucket refill are evicted; anything still active is kept so the
// limiter never hands out a free burst.
const (
	keyedMaxEntries = 4096
	keyedWindow     = time.Minute
)

type keyedEntry struct {
	lim  *rate.Limiter
	seen time.Time
}

type keyed struct {
	mu    sync.Mutex
	m     map[string]*keyedEntry
	limit rate.Limit
	burst int
}

func newKeyed(perMin int) *keyed {
	return &keyed{
		m:     make(map[string]*keyedEntry),
		limit: rate.Limit(float64(perMin) / 60),
		burst: perMin,
	}
}

func (k *keyed) allow(key string) bool {
	k.mu.Lock()
	defer k.mu.Unlock()

	now := time.Now()
	if len(k.m) > keyedMaxEntries {
		for key, e := range k.m {
			if now.Sub(e.seen) > keyedWindow {
				delete(k.m, key)
			}
		}
	}

	e, ok := k.m[key]
	if !ok {
		e = &keyedEntry{lim: rate.NewLimiter(k.limit, k.burst)}
		k.m[key] = e
	}
	e.seen = now
	return e.lim.Allow()
}
