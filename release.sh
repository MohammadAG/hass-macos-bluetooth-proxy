#!/bin/bash
# Builds a universal, Developer ID signed, notarized MacBluetoothProxy.app and packs it into a
# signed, notarized disk image (the app next to a shortcut to /Applications).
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
ZIP=build/notarize.zip
DMG="build/MacBluetoothProxy-$VERSION.dmg"

UNIVERSAL=1 ./build.sh
codesign --verify --strict --verbose=2 "$APP"
SIGNATURE=$(codesign -dv --verbose=2 "$APP" 2>&1)
if ! grep -q "flags=.*runtime" <<<"$SIGNATURE"; then
    echo "Not signed with a Developer ID certificate and the hardened runtime; cannot notarize." >&2
    exit 1
fi
IDENTITY=$(sed -n 's/^Authority=\(Developer ID Application.*\)/\1/p' <<<"$SIGNATURE")

# The app first, so the copy inside the disk image carries its own stapled ticket.
rm -f "$ZIP"
ditto -c -k --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait
rm -f "$ZIP"
xcrun stapler staple "$APP"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/MacBluetoothProxy.app"
ln -s /Applications "$STAGE/Applications"
rm -f "$DMG"
hdiutil create -volname "Mac Bluetooth Proxy" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"

spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
echo "Release: $DMG"
