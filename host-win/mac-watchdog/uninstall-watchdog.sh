#!/bin/bash
# Stops and removes the CWB Remote watchdog. Safe to run again.
# Keeps ~/.cwb-remote/sync.json and the log unless --all is given.
set -eu
LABEL=com.cwbremote.watchdog
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
rm -f "$PLIST"
rm -rf "$HOME/.cwb-remote/watchdog"
if [ "${1:-}" = "--all" ]; then
    rm -f "$HOME/.cwb-remote/sync.json" "$HOME/.cwb-remote/watchdog-state.json" \
          "$HOME/.cwb-remote/watchdog.log" "$HOME/.cwb-remote/watchdog.1.log" "$HOME/.cwb-remote/watchdog.stdout.log"
fi
echo "uninstall-watchdog: $LABEL removed"
