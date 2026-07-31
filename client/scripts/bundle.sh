#!/usr/bin/env bash
set -euo pipefail

SIGN_IDENTITY="${SIGN_IDENTITY:-Apple Development: Max Mitchell (E4KXC49Y29)}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/build/Transfer Me It.app"

swift build --package-path "$ROOT" -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/.build/release/TransferMeIt" "$APP/Contents/MacOS/TransferMeIt"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/Resources/MenuBarIconTemplate.png" "$APP/Contents/Resources/MenuBarIconTemplate.png"
cp -R "$ROOT/Resources/Icons" "$APP/Contents/Resources/Icons"
cp -R "$ROOT/Resources/Fonts" "$APP/Contents/Resources/Fonts"

codesign --force --sign "$SIGN_IDENTITY" \
  --options runtime \
  --timestamp \
  --entitlements "$ROOT/Resources/TransferMeIt.entitlements" \
  "$APP"

codesign --verify --deep --strict --verbose=2 "$APP"
echo "built $APP"
