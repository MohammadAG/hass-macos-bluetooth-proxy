#!/bin/bash
# Builds build/MacBluetoothProxy.app and signs it, so the Bluetooth permission survives rebuilds.
# Signing identity: SIGN_IDENTITY if set, else a Developer ID Application certificate, else the
# first code-signing identity in the keychain, else ad hoc.
# UNIVERSAL=1 builds for both Apple silicon and Intel.
set -euo pipefail
cd "$(dirname "$0")"

ARCHS=()
if [ "${UNIVERSAL:-0}" = 1 ]; then ARCHS=(--arch arm64 --arch x86_64); fi
swift build -c release ${ARCHS[@]+"${ARCHS[@]}"}
BINARY="$(swift build -c release ${ARCHS[@]+"${ARCHS[@]}"} --show-bin-path)/MacBluetoothProxy"

APP=build/MacBluetoothProxy.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BINARY" "$APP/Contents/MacOS/"
cp Support/Info.plist "$APP/Contents/Info.plist"

identities=$(security find-identity -v -p codesigning)
IDENTITY="${SIGN_IDENTITY:-$(awk '/Developer ID Application/ {print $2; exit}' <<<"$identities")}"
IDENTITY="${IDENTITY:-$(awk '/[0-9A-F]{40}/ {print $2; exit}' <<<"$identities")}"

if grep -q "$IDENTITY.*Developer ID Application" <<<"$identities" && [ -n "$IDENTITY" ]; then
    # Hardened runtime and a secure timestamp are what notarization asks for.
    codesign --force --options runtime --timestamp \
        --entitlements Support/MacBluetoothProxy.entitlements --sign "$IDENTITY" "$APP"
else
    codesign --force --sign "${IDENTITY:--}" "$APP"
fi
echo "Built $APP"
