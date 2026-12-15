#!/bin/bash
# Device build, dev-signed (no App Store Connect record, no TestFlight).
#   scripts/build.sh            # lib (device slice) + app + tunnel, signed
#   scripts/build.sh --sim      # simulator build only (ad-hoc signed)
# Profiles: build/profiles/{app,tunnel}.mobileprovision (portal dev profiles
# for com.havenapp.fipsnode + .tunnel on your team; see README).
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to your Apple team ID}
GROUP=$DEVELOPMENT_TEAM.com.havenapp.fipsnode.shared
if [ "${1:-}" = "--sim" ]; then
  ../rust/build_ios.sh all
  xcodegen generate -q
  xcodebuild -project FipsNode.xcodeproj -scheme FipsNode -destination 'generic/platform=iOS Simulator' \
    -derivedDataPath build/dd-sim build -quiet
  echo "build/dd-sim/Build/Products/Debug-iphonesimulator/FipsNode.app"; exit 0
fi
CERT=${CERT:?set CERT to your Apple Development signing identity}
[ -d ../rust/build/ios/FipsNode.xcframework ] || ../rust/build_ios.sh all
xcodegen generate -q
xcodebuild -project FipsNode.xcodeproj -scheme FipsNode -configuration Release \
  -destination generic/platform=iOS -derivedDataPath build/dd CODE_SIGNING_ALLOWED=NO build -quiet
P=build/dd/Build/Products/Release-iphoneos
sign() { # bundle profile
  local b=$1 prof=$2 ent; ent=$(mktemp)
  cp "$prof" "$b/embedded.mobileprovision"
  security cms -D -i "$prof" | plutil -extract Entitlements xml1 -o "$ent" -
  plutil -replace com\\.apple\\.developer\\.networking\\.networkextension -json '["packet-tunnel-provider"]' "$ent"
  plutil -replace keychain-access-groups -json "[\"$GROUP\"]" "$ent"
  codesign --force --generate-entitlement-der --entitlements "$ent" --sign "$CERT" "$b"
}
sign "$P/FipsNode.app/PlugIns/FipsNodeTunnel.appex" build/profiles/tunnel.mobileprovision
sign "$P/FipsNode.app" build/profiles/app.mobileprovision
codesign --verify --deep --strict "$P/FipsNode.app" && echo "SIGNED-OK $P/FipsNode.app"
