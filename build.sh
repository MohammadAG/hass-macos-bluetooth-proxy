#!/bin/bash
# Builds build/MacBluetoothProxy.app. Signs with the first code-signing identity in the keychain
# (so the Bluetooth permission survives rebuilds), or ad hoc if there is none.
# Override with SIGN_IDENTITY="..." ./build.sh
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release
APP=build/MacBluetoothProxy.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp .build/release/MacBluetoothProxy "$APP/Contents/MacOS/"
cp Support/Info.plist "$APP/Contents/Info.plist"

IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk 'NR==1 && /[0-9A-F]{40}/ {print $2}')}"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Built $APP"
