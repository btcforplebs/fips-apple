#!/bin/bash
# Mac build, dev-signed (TestFlight builds: scripts/testflight.sh).
#   scripts/build.sh     # lib (macOS arm64) if missing + app + tunnel, signed
# Profiles: build/profiles/{app,tunnel}.provisionprofile, portal Mac dev
# profiles for com.havenapp.fipsnode(.tunnel) on your team (the iOS IDs:
# ASC app "FIPS beta" is a universal purchase) that list
# this Mac (see README). One build at a time: the Mac is shared.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to your Apple team ID}
GROUP=$DEVELOPMENT_TEAM.com.havenapp.fipsnode.mac.shared
CERT=${CERT:?set CERT to your Apple Development signing identity}
[ -d ../rust/build/macos/FipsNode.xcframework ] || ../rust/build_macos.sh
# The sibling packages: live checkouts by default; FIPS_PKGS=<dir> builds
# against detached worktrees there (when a sibling's tree is mid-edit).
export FIPS_PKGS="${FIPS_PKGS:-../..}"
xcodegen generate -q
xcodebuild -project FipsNodeMac.xcodeproj -scheme FipsNodeMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/dd ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build -quiet \
  > build/xcodebuild.log 2>&1 || { tail -30 build/xcodebuild.log; exit 1; }
P=build/dd/Build/Products/Release
sign() { # bundle profile extra-entitlements-json
  local b=$1 prof=$2 ent; ent=$(mktemp)
  cp "$prof" "$b/Contents/embedded.provisionprofile"
  security cms -D -i "$prof" | plutil -extract Entitlements xml1 -o "$ent" -
  plutil -replace com\\.apple\\.developer\\.networking\\.networkextension -json '["packet-tunnel-provider"]' "$ent"
  plutil -replace keychain-access-groups -json "[\"$GROUP\"]" "$ent"
  for k in $3; do plutil -replace "${k//./\\.}" -bool YES "$ent"; done
  codesign --force --timestamp=none --generate-entitlement-der --entitlements "$ent" --sign "$CERT" "$b"
}
sign "$P/FipsNodeMac.app/Contents/PlugIns/FipsNodeMacTunnel.appex" build/profiles/tunnel.provisionprofile \
  "com.apple.security.app-sandbox com.apple.security.network.client com.apple.security.network.server"
# The app is sandboxed too (the Mac App Store requires it); -snapshot
# PNGs land in the app's container unless the path is inside it.
sign "$P/FipsNodeMac.app" build/profiles/app.provisionprofile \
  "com.apple.security.app-sandbox com.apple.security.network.client"
codesign --verify --deep --strict "$P/FipsNodeMac.app" && echo "SIGNED-OK $P/FipsNodeMac.app"
