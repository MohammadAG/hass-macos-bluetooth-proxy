#!/bin/bash
# Installs the app to ~/Applications and runs it at login through a LaunchAgent.
set -euo pipefail
cd "$(dirname "$0")"

LABEL=local.macbluetoothproxy
APP="$HOME/Applications/MacBluetoothProxy.app"
AGENT="$HOME/Library/LaunchAgents/$LABEL.plist"
LOG="$HOME/Library/Logs/MacBluetoothProxy.log"

./build.sh
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$APP"
cp -R build/MacBluetoothProxy.app "$APP"
sed -e "s|__APP__|$APP|" -e "s|__LOG__|$LOG|" "Support/$LABEL.plist" > "$AGENT"
launchctl bootstrap "gui/$(id -u)" "$AGENT"
echo "Installed. Log: $LOG"
echo "Config: $HOME/Library/Application Support/MacBluetoothProxy/config.json"
