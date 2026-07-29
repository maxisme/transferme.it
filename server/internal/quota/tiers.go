// Package quota maps a device's credit balance to its transfer limits.
package quota

import "time"

const gib = 1 << 30

type Limits struct {
	MaxFileBytes  int64
	DailyBytes    int64
	CodeTTL       time.Duration
	PermanentCode bool
	CustomCode    bool
}

func ForBalance(cents int64) Limits {
	switch {
	case cents < 500:
		return Limits{
			MaxFileBytes:  2 * gib,
			DailyBytes:    10 * gib,
			CodeTTL:       10 * time.Minute,
			PermanentCode: false,
			CustomCode:    false,
		}
	case cents < 2000:
		return Limits{
			MaxFileBytes:  5 * gib,
			DailyBytes:    50 * gib,
			CodeTTL:       30 * time.Minute,
			PermanentCode: true,
			CustomCode:    false,
		}
	default:
		return Limits{
			MaxFileBytes:  20 * gib,
			DailyBytes:    250 * gib,
			CodeTTL:       60 * time.Minute,
			PermanentCode: true,
			CustomCode:    true,
		}
	}
}
