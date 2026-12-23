#!/bin/bash
# Stops the host and removes the app and its LaunchAgent. Keeps the pairing
# files (~/Library/Application Support/CWBRemoteHost) unless --forget.
set -uo pipefail
label="com.cwb.remote.machost"
launchctl bootout "gui/$(id -u)/$label" 2>/dev/null || true
rm -f "$HOME/Library/LaunchAgents/$label.plist"
rm -rf "$HOME/Applications/CWB Remote Host.app"
if [ "${1:-}" = "--forget" ]; then rm -rf "$HOME/Library/Application Support/CWBRemoteHost"; fi
echo "RESULT uninstalled"
