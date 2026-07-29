package api

import (
	"sync"

	"golang.org/x/time/rate"
)

// keyed hands out an independent token-bucket limiter per key (e.g. IP or
// device id). It's crude but simple: if the map ever grows past 4096
// entries it's dropped and rebuilt from scratch.
type keyed struct {
	mu    sync.Mutex
	m     map[string]*rate.Limiter
	limit rate.Limit
	burst int
}

func newKeyed(perMin int) *keyed {
	return &keyed{
		m:     make(map[string]*rate.Limiter),
		limit: rate.Limit(float64(perMin) / 60),
		burst: perMin,
	}
}

func (k *keyed) allow(key string) bool {
	k.mu.Lock()
	defer k.mu.Unlock()

	if len(k.m) > 4096 {
		k.m = make(map[string]*rate.Limiter)
	}

	lim, ok := k.m[key]
	if !ok {
		lim = rate.NewLimiter(k.limit, k.burst)
		k.m[key] = lim
	}
	return lim.Allow()
}
