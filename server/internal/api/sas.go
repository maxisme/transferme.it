package api

import (
	"crypto/sha256"
	"encoding/binary"
	"strings"

	"github.com/google/uuid"
)

// Caller order matters: pass (sender, recipient) consistently so both
// sides derive the same string.
func SAS(senderPub, recipientPub []byte, transferID uuid.UUID) string {
	h := sha256.New()
	h.Write(senderPub)
	h.Write(recipientPub)
	h.Write(transferID[:])
	sum := h.Sum(nil)

	parts := make([]string, 4)
	for i := 0; i < 4; i++ {
		idx := binary.BigEndian.Uint16(sum[2*i:2*i+2]) % uint16(len(codeWords))
		parts[i] = codeWords[idx]
	}
	return strings.Join(parts, "-")
}
