#!/bin/bash
# Installs (or updates) the CWB Remote watchdog as a launchd agent for this
# user. Safe to run again. bash 3.2 (macOS) compatible; no GNU tools.
#
#   bash install-watchdog.sh            install from the folder this script is in
#
# Files: ~/.cwb-remote/watchdog/cwbr_watchdog.py (the agent),
#        ~/Library/LaunchAgents/com.cwbremote.watchdog.plist,
#        ~/.cwb-remote/watchdog.log (its log), ~/.cwb-remote/sync.json (from the PC).
set -eu
SRC="$(cd "$(dirname "$0")" && pwd)"
LABEL=com.cwbremote.watchdog
BASE="$HOME/.cwb-remote"
DEST="$BASE/watchdog"
AGENTS="$HOME/Library/LaunchAgents"
PLIST="$AGENTS/$LABEL.plist"

umask 077
mkdir -p "$DEST" "$AGENTS"
chmod 700 "$BASE"
cp -f "$SRC/cwbr_watchdog.py" "$DEST/cwbr_watchdog.py.new"
mv -f "$DEST/cwbr_watchdog.py.new" "$DEST/cwbr_watchdog.py"
chmod 700 "$DEST/cwbr_watchdog.py"
cp -f "$SRC/uninstall-watchdog.sh" "$DEST/uninstall-watchdog.sh"

# A path with characters sed treats specially would break the template.
case "$DEST$BASE" in *'|'*|*'&'*) echo "install-watchdog: unsupported home folder path" >&2; exit 2;; esac
sed -e "s|__SCRIPT__|$DEST/cwbr_watchdog.py|" -e "s|__LOGDIR__|$BASE|" "$SRC/$LABEL.plist" > "$PLIST.new"
umask 022
mv -f "$PLIST.new" "$PLIST"
chmod 644 "$PLIST"

if /usr/bin/python3 "$DEST/cwbr_watchdog.py" --selftest-sign >/dev/null 2>&1; then :; else
    echo "install-watchdog: the agent's self-test failed" >&2; exit 1
fi

UIDN="$(id -u)"
# bootout fails when it isn't loaded yet: that is fine.
launchctl bootout "gui/$UIDN/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$UIDN" "$PLIST"
launchctl enable "gui/$UIDN/$LABEL" >/dev/null 2>&1 || true
echo "install-watchdog: $LABEL installed and started"
