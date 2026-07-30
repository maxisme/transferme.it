#!/usr/bin/env bash
set -euo pipefail

KEYCHAIN_PROFILE="${KEYCHAIN_PROFILE:-transfermeit-notary}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Transfer Me It.app"
ZIP="$ROOT/build/TransferMeIt.zip"

if [ ! -d "$APP" ]; then
  echo "no app at $APP — run bundle.sh first" >&2
  exit 1
fi

# ditto rather than zip: it preserves the symlinks and metadata that a
# signature covers, which Finder/zip can silently mangle.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

xcrun notarytool submit "$ZIP" --keychain-profile "$KEYCHAIN_PROFILE" --wait

# The ticket staples to the .app, never to a zip, so the shipping archive has
# to be rebuilt from the stapled bundle.
xcrun stapler staple "$APP"
rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

syspolicy_check distribution "$APP"
echo "notarized $ZIP"
