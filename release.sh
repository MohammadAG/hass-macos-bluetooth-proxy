#!/bin/bash
# Builds a universal, Developer ID signed, notarized MacBluetoothProxy.app and zips it.
#
# Needs a "Developer ID Application" certificate in the keychain, and notarization credentials
# saved once with:
#   xcrun notarytool store-credentials MacBluetoothProxy
# (use NOTARY_PROFILE=... for a different profile name).
set -euo pipefail
cd "$(dirname "$0")"

PROFILE="${NOTARY_PROFILE:-MacBluetoothProxy}"
APP=build/MacBluetoothProxy.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Support/Info.plist)
ZIP="build/MacBluetoothProxy-$VERSION.zip"

UNIVERSAL=1 ./build.sh
codesign --verify --strict --verbose=2 "$APP"
if ! codesign -dv "$APP" 2>&1 | grep -q "flags=.*runtime"; then
    echo "Not signed with a Developer ID certificate and the hardened runtime; cannot notarize." >&2
    exit 1
fi

rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$APP"
# Zip again so the download carries the stapled ticket.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
spctl --assess --type execute --verbose=2 "$APP"
echo "Release: $ZIP"
