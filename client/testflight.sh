#!/bin/bash
# Archives the iOS client for App Store Connect and exports an .ipa; with
# --upload it uploads the build for internal TestFlight testing instead.
#
# Needs (all outside Git):
#   client/Local.xcconfig with DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER
#     (see Local.xcconfig.example);
#   an App Store Connect API key: ASC_KEY_ID in the environment,
#     ~/.appstoreconnect/issuer_id and ~/.appstoreconnect/private_keys/AuthKey_<id>.p8;
#   an Apple Distribution certificate for the team in the login keychain;
#   for --upload: the app record in App Store Connect (web UI only).
#
# Signing is automatic: -allowProvisioningUpdates lets Xcode register the
# bundle ID and create the App Store profile with the API key on first run.
# Output goes to client/.dd/testflight; delete client/.dd when done.
set -euo pipefail
cd "$(dirname "$0")"

upload=0
case "${1:-}" in
  --upload) upload=1 ;;
  "") ;;
  *) echo "usage: $0 [--upload]"; exit 64 ;;
esac

: "${ASC_KEY_ID:?set ASC_KEY_ID to the App Store Connect API key ID}"
key="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
[ -f "$key" ] || { echo "no key file for ASC_KEY_ID"; exit 1; }
issuer=$(cat "$HOME/.appstoreconnect/issuer_id")
[ -f Local.xcconfig ] || { echo "client/Local.xcconfig is missing (see Local.xcconfig.example)"; exit 1; }
grep -q '^DEVELOPMENT_TEAM' Local.xcconfig && grep -q '^PRODUCT_BUNDLE_IDENTIFIER' Local.xcconfig ||
  { echo "Local.xcconfig needs DEVELOPMENT_TEAM and PRODUCT_BUNDLE_IDENTIFIER"; exit 1; }

# This Mac is shared: one xcodebuild at a time, and keep 10 GiB free.
if pgrep -x xcodebuild >/dev/null; then echo "another xcodebuild is running; try later"; exit 3; fi
avail=$(df -g / | awk 'NR==2 {print $4}')
[ "$avail" -ge 10 ] || { echo "only ${avail} GiB free; need 10"; exit 3; }

auth=(-allowProvisioningUpdates -authenticationKeyPath "$key"
      -authenticationKeyID "$ASC_KEY_ID" -authenticationKeyIssuerID "$issuer")
out=./.dd/testflight
rm -rf "$out"
mkdir -p "$out"

# A command-line xcconfig overrides every target, so a PRODUCT_BUNDLE_IDENTIFIER
# there would give the extensions the app's own ID. Pass it on as CWB_APP_ID
# instead: the app uses it as is, the extensions add ".share" and ".widgets",
# and all three name the App Group "group.<it>".
sed 's/^PRODUCT_BUNDLE_IDENTIFIER/CWB_APP_ID/' Local.xcconfig > "$out/Ship.xcconfig"

echo "== archive (Release; automatic signing, the export re-signs for App Store)"
xcodebuild archive -project MacRemote.xcodeproj -scheme MacRemote -configuration Release \
  -destination generic/platform=iOS -derivedDataPath ./.dd -archivePath "$out/MacRemote.xcarchive" \
  -xcconfig "$out/Ship.xcconfig" "${auth[@]}" -quiet

opts="$out/ExportOptions.plist"
cp ExportOptions-AppStore.plist "$opts"
if [ "$upload" = 1 ]; then
  /usr/libexec/PlistBuddy -c "Set :destination upload" "$opts"
  echo "== export and UPLOAD to App Store Connect (internal TestFlight only)"
else
  echo "== export (.ipa only, nothing uploaded)"
fi
xcodebuild -exportArchive -archivePath "$out/MacRemote.xcarchive" -exportPath "$out/export" \
  -exportOptionsPlist "$opts" "${auth[@]}"
echo "done: $out (delete client/.dd when finished)"
