#!/bin/bash
# Signs dist/CWB Remote Host.app with this Mac's Apple Development identity,
# copies it to ~/Applications and (re)starts the LaunchAgent so it runs at
# every login. Run it from a logged-in Terminal window: over plain ssh the
# login keychain is locked and codesign fails. Writes RESULT lines to
# ~/Library/Logs/CWBRemoteHost/install.log.
set -uo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
logdir="$HOME/Library/Logs/CWBRemoteHost"
mkdir -p "$logdir"
log="$logdir/install.log"
exec > >(tee -a "$log") 2>&1
echo "== $(date -u +%FT%TZ) sign-and-install"
src="$here/dist/CWB Remote Host.app"
dest="$HOME/Applications/CWB Remote Host.app"
label="com.cwb.remote.machost"
plist="$HOME/Library/LaunchAgents/$label.plist"
[ -d "$src" ] || { echo "RESULT FAILED: build the app first (build-app.sh)"; exit 1; }

identity="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')"
if [ -n "$identity" ]; then
  codesign --force --sign "$identity" --identifier "$label" "$src" || { echo "RESULT FAILED: codesign"; exit 1; }
  echo "signed with the Apple Development identity"
else
  # A stable identity keeps the Screen Recording and Accessibility grants
  # across updates; ad hoc signing loses them on every rebuild.
  codesign --force --sign - --identifier "$label" "$src" || { echo "RESULT FAILED: codesign"; exit 1; }
  echo "WARNING: no Apple Development identity; signed ad hoc (grants reset on each update)"
fi
codesign --verify --strict "$src" || { echo "RESULT FAILED: signature does not verify"; exit 1; }

uid="$(id -u)"
launchctl bootout "gui/$uid/$label" 2>/dev/null || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$dest"
ditto "$src" "$dest"

cat > "$plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$label</string>
	<key>ProgramArguments</key>
	<array><string>$dest/Contents/MacOS/cwb-mac-host</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><true/>
	<key>ThrottleInterval</key><integer>10</integer>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>ProcessType</key><string>Interactive</string>
	<key>StandardOutPath</key><string>$logdir/host.log</string>
	<key>StandardErrorPath</key><string>$logdir/host.log</string>
</dict>
</plist>
PLIST
plutil -lint "$plist" >/dev/null || { echo "RESULT FAILED: LaunchAgent plist"; exit 1; }
launchctl bootstrap "gui/$uid" "$plist" || { echo "RESULT FAILED: launchctl bootstrap"; exit 1; }
sleep 3
if launchctl print "gui/$uid/$label" 2>/dev/null | grep -q "state = running"; then
  echo "RESULT installed and running ($dest)"
else
  echo "RESULT FAILED: installed but not running; see $logdir/host.log"
  exit 1
fi
