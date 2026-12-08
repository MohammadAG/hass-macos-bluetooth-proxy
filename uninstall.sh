#!/bin/bash
# Stops the proxy and removes the app and LaunchAgent. The config file is left in place.
set -euo pipefail
LABEL=local.macbluetoothproxy
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$LABEL.plist"
rm -rf "$HOME/Applications/MacBluetoothProxy.app"
echo "Removed."
