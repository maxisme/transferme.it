#!/usr/bin/env bash
set -euo pipefail

BASE="${BASE:-http://localhost:8787}"
WS_BASE="${WS_BASE:-ws://localhost:8787}"
cd "$(dirname "$0")/.."
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

echo "1. readyz"
READY=""
for i in $(seq 1 10); do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$BASE/readyz" || true)
  if [ "$code" = "200" ]; then
    READY=1
    break
  fi
  sleep 1
done
[ -n "$READY" ] || { echo "FAIL: readyz never returned 200"; exit 1; }

echo "2. register recipient"
RPUB=$(openssl rand -base64 32)
RESP=$(curl -s -X POST "$BASE/v1/devices" -H "Content-Type: application/json" \
  -d "{\"seal_pubkey\":\"$RPUB\",\"platform\":\"macos\",\"app_version\":\"1.0\"}")
RTOK=$(echo "$RESP" | jq -r .auth_token)
RID=$(echo "$RESP" | jq -r .device_id)
[ -n "$RTOK" ] && [ "$RTOK" != "null" ] || { echo "FAIL: register recipient: $RESP"; exit 1; }

echo "3. register sender"
SPUB=$(openssl rand -base64 32)
RESP=$(curl -s -X POST "$BASE/v1/devices" -H "Content-Type: application/json" \
  -d "{\"seal_pubkey\":\"$SPUB\",\"platform\":\"macos\",\"app_version\":\"1.0\"}")
STOK=$(echo "$RESP" | jq -r .auth_token)
[ -n "$STOK" ] && [ "$STOK" != "null" ] || { echo "FAIL: register sender: $RESP"; exit 1; }

echo "4. recipient issues rotating code"
RESP=$(curl -s -X POST "$BASE/v1/codes" -H "Authorization: Bearer $RTOK" \
  -H "Content-Type: application/json" -d '{"kind":"rotating"}')
CODE=$(echo "$RESP" | jq -r .code)
echo "$CODE" | grep -Eq '^[a-z]+-[a-z]+-[a-z]+$' || { echo "FAIL: code shape: $RESP"; exit 1; }

echo "5. start wsprobe"
WSOUT="$TMP/wsprobe.out"
WS_URL="$WS_BASE/v1/ws" TOKEN="$RTOK" node scripts/wsprobe.mjs >"$WSOUT" 2>"$TMP/wsprobe.err" &
WSPID=$!
for i in $(seq 1 40); do
  grep -q '^connected' "$WSOUT" 2>/dev/null && break
  sleep 0.5
done
grep -q '^connected' "$WSOUT" || { echo "FAIL: wsprobe did not connect"; cat "$TMP/wsprobe.err" 2>/dev/null || true; exit 1; }

echo "6. create test file"
FILE="$TMP/payload.bin"
head -c 1048576 /dev/urandom >"$FILE"
SIZE=$(wc -c <"$FILE" | tr -d ' ')
SHA=$(openssl dgst -sha256 -binary "$FILE" | base64)

echo "7. sender creates transfer"
RESP=$(curl -s -X POST "$BASE/v1/transfers" -H "Authorization: Bearer $STOK" \
  -H "Content-Type: application/json" \
  -d "{\"recipient_code\":\"$CODE\",\"ciphertext_size\":$SIZE,\"ciphertext_sha256\":\"$SHA\"}")
TRANSFER_ID=$(echo "$RESP" | jq -r .transfer_id)
UPLOAD_URL=$(echo "$RESP" | jq -r .upload.url)
SAS_SENDER=$(echo "$RESP" | jq -r .sas)
[ -n "$TRANSFER_ID" ] && [ "$TRANSFER_ID" != "null" ] || { echo "FAIL: create transfer: $RESP"; exit 1; }

HEADER_ARGS=()
for key in $(echo "$RESP" | jq -r '.upload.headers | keys[]'); do
  val=$(echo "$RESP" | jq -r --arg k "$key" '.upload.headers[$k]')
  HEADER_ARGS+=(-H "$key: $val")
done

echo "8. tamper check"
TAMPER="$TMP/tamper.bin"
head -c 16 /dev/urandom >"$TAMPER"
TCODE=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$UPLOAD_URL" ${HEADER_ARGS[@]+"${HEADER_ARGS[@]}"} -T "$TAMPER")
if [[ "$TCODE" =~ ^2 ]]; then
  echo "WARN checksum not enforced by storage"
else
  echo "  tamper rejected with $TCODE (expected)"
fi

echo "9. upload real file"
UCODE=$(curl -s -o /dev/null -w '%{http_code}' -X PUT "$UPLOAD_URL" ${HEADER_ARGS[@]+"${HEADER_ARGS[@]}"} -T "$FILE")
[ "$UCODE" = "200" ] || { echo "FAIL: upload got $UCODE"; exit 1; }

echo "10. sender completes"
SEALED_HEADER=$(head -c 64 /dev/urandom | base64)
RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID/complete" -H "Authorization: Bearer $STOK" \
  -H "Content-Type: application/json" -d "{\"sealed_header\":\"$SEALED_HEADER\"}")
STATUS=$(echo "$RESP" | jq -r .status)
[ "$STATUS" = "ready" ] || { echo "FAIL: complete: $RESP"; exit 1; }

echo "11. wait for wsprobe transfer.offered"
FOUND=""
for i in $(seq 1 20); do
  if grep -q "transfer.offered" "$WSOUT" 2>/dev/null; then
    FOUND=1
    break
  fi
  sleep 0.5
done
[ -n "$FOUND" ] || { echo "FAIL: wsprobe never saw transfer.offered"; cat "$WSOUT" "$TMP/wsprobe.err" 2>/dev/null || true; exit 1; }

echo "12. recipient inbox"
RESP=$(curl -s "$BASE/v1/transfers/inbox" -H "Authorization: Bearer $RTOK")
echo "$RESP" | jq -e --arg id "$TRANSFER_ID" '.transfers[] | select(.transfer_id == $id)' >/dev/null \
  || { echo "FAIL: inbox missing transfer: $RESP"; exit 1; }
SAS_INBOX=$(echo "$RESP" | jq -r --arg id "$TRANSFER_ID" '.transfers[] | select(.transfer_id == $id) | .sas')
[ "$SAS_INBOX" = "$SAS_SENDER" ] || { echo "FAIL: inbox sas mismatch: $SAS_INBOX != $SAS_SENDER"; exit 1; }

echo "13. accept"
RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID/accept" -H "Authorization: Bearer $RTOK")
DOWNLOAD_URL=$(echo "$RESP" | jq -r .download.url)
GOT_HEADER=$(echo "$RESP" | jq -r .sealed_header)
SAS_RECIPIENT=$(echo "$RESP" | jq -r .sas)
[ "$GOT_HEADER" = "$SEALED_HEADER" ] || { echo "FAIL: sealed_header mismatch"; exit 1; }
[ "$SAS_RECIPIENT" = "$SAS_SENDER" ] || { echo "FAIL: sas mismatch: $SAS_RECIPIENT != $SAS_SENDER"; exit 1; }

DOWNLOADED="$TMP/downloaded.bin"
curl -s -o "$DOWNLOADED" "$DOWNLOAD_URL"
cmp "$FILE" "$DOWNLOADED" || { echo "FAIL: downloaded file mismatch"; exit 1; }

echo "14. ack"
RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID/ack" -H "Authorization: Bearer $RTOK")
STATUS=$(echo "$RESP" | jq -r .status)
[ "$STATUS" = "completed" ] || { echo "FAIL: ack: $RESP"; exit 1; }

echo "15. object should be gone"
GCODE=$(curl -s -o /dev/null -w '%{http_code}' "$DOWNLOAD_URL")
[ "$GCODE" = "404" ] || { echo "FAIL: expected 404 after ack, got $GCODE"; exit 1; }

echo "16. second transfer + decline"
SIZE2=1024
FILE2="$TMP/payload2.bin"
head -c "$SIZE2" /dev/urandom >"$FILE2"
SHA2=$(openssl dgst -sha256 -binary "$FILE2" | base64)
RESP=$(curl -s -X POST "$BASE/v1/transfers" -H "Authorization: Bearer $STOK" \
  -H "Content-Type: application/json" \
  -d "{\"recipient_code\":\"$CODE\",\"ciphertext_size\":$SIZE2,\"ciphertext_sha256\":\"$SHA2\"}")
TRANSFER_ID2=$(echo "$RESP" | jq -r .transfer_id)
[ -n "$TRANSFER_ID2" ] && [ "$TRANSFER_ID2" != "null" ] || { echo "FAIL: second create: $RESP"; exit 1; }

RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID2/decline" -H "Authorization: Bearer $RTOK")
STATUS=$(echo "$RESP" | jq -r .status)
[ "$STATUS" = "declined" ] || { echo "FAIL: decline: $RESP"; exit 1; }

echo "17. third transfer + cancel"
RESP=$(curl -s -X POST "$BASE/v1/transfers" -H "Authorization: Bearer $STOK" \
  -H "Content-Type: application/json" \
  -d "{\"recipient_code\":\"$CODE\",\"ciphertext_size\":$SIZE2,\"ciphertext_sha256\":\"$SHA2\"}")
TRANSFER_ID3=$(echo "$RESP" | jq -r .transfer_id)
[ -n "$TRANSFER_ID3" ] && [ "$TRANSFER_ID3" != "null" ] || { echo "FAIL: third create: $RESP"; exit 1; }

CCODE=$(curl -s -o /dev/null -w '%{http_code}' -X POST "$BASE/v1/transfers/$TRANSFER_ID3/cancel" -H "Authorization: Bearer $RTOK")
[ "$CCODE" = "403" ] || { echo "FAIL: recipient cancel got $CCODE, expected 403"; exit 1; }

RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID3/cancel" -H "Authorization: Bearer $STOK")
STATUS=$(echo "$RESP" | jq -r .status)
[ "$STATUS" = "cancelled" ] || { echo "FAIL: cancel: $RESP"; exit 1; }

RESP=$(curl -s -X POST "$BASE/v1/transfers/$TRANSFER_ID3/cancel" -H "Authorization: Bearer $STOK")
STATUS=$(echo "$RESP" | jq -r .status)
[ "$STATUS" = "cancelled" ] || { echo "FAIL: repeat cancel is not a no-op: $RESP"; exit 1; }

echo "18. pair is free after cancel"
RESP=$(curl -s -X POST "$BASE/v1/transfers" -H "Authorization: Bearer $STOK" \
  -H "Content-Type: application/json" \
  -d "{\"recipient_code\":\"$CODE\",\"ciphertext_size\":$SIZE2,\"ciphertext_sha256\":\"$SHA2\"}")
TRANSFER_ID4=$(echo "$RESP" | jq -r .transfer_id)
[ -n "$TRANSFER_ID4" ] && [ "$TRANSFER_ID4" != "null" ] || { echo "FAIL: create after cancel: $RESP"; exit 1; }
curl -s -o /dev/null -X POST "$BASE/v1/transfers/$TRANSFER_ID4/cancel" -H "Authorization: Bearer $STOK"

kill "$WSPID" 2>/dev/null || true
wait "$WSPID" 2>/dev/null || true

echo "SMOKE OK"
