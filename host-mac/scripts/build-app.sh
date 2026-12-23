#!/bin/bash
# Builds "CWB Remote Host.app" (unsigned) into host-mac/dist/. Runs over ssh:
# no keychain needed. Sign and install with sign-and-install.sh.
set -euo pipefail
here="$(cd "$(dirname "$0")/.." && pwd)"
cd "$here"
swift build -c release --product cwb-mac-host
bin="$(swift build -c release --show-bin-path)/cwb-mac-host"
app="$here/dist/CWB Remote Host.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin" "$app/Contents/MacOS/cwb-mac-host"
version="1.0.$(date -u +%Y%m%d%H%M)"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleIdentifier</key><string>com.cwb.remote.machost</string>
	<key>CFBundleName</key><string>CWB Remote Host</string>
	<key>CFBundleDisplayName</key><string>CWB Remote Host</string>
	<key>CFBundleExecutable</key><string>cwb-mac-host</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>${version}</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>NSHumanReadableCopyright</key><string></string>
	<key>NSLocalNetworkUsageDescription</key><string>CWB Remote Host accepts connections from your iPhone and iPad so you can control this Mac.</string>
</dict>
</plist>
PLIST
echo "RESULT build-app ok: $app ($version)"
