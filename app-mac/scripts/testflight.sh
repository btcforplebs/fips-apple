#!/bin/bash
# Mac App Store build for TestFlight: archive + export a signed .pkg.
#   scripts/testflight.sh            # -> build/export/FipsNodeMac.pkg
# Bump CURRENT_PROJECT_VERSION first. Uploading is a separate, deliberate step (altool, see README).
# ASC app "FIPS beta" is a universal purchase: the Mac app uses
# the iOS bundle IDs (com.havenapp.fipsnode + .tunnel), sandboxed.
# Archive: automatic (dev) signing with the ASC API key. Then re-signed by
# hand with the local Apple Distribution cert and the MAC_APP_STORE profiles
# "FIPS beta Mac AppStore" (+ " tunnel") in
# build/profiles/{app,tunnel}-appstore.provisionprofile (not committed; the
# API key has no cloud-signing access, so an automatic export fails), and
# packaged with the 3rd Party Mac Developer Installer cert.
set -euo pipefail
cd "$(dirname "$0")/.."
export DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM:?set DEVELOPMENT_TEAM to your Apple team ID}
TEAM=$DEVELOPMENT_TEAM
K=${ASC_KEY_ID:?set ASC_KEY_ID}
ISS=${ASC_ISSUER:?set ASC_ISSUER}
AUTH=(-allowProvisioningUpdates -authenticationKeyPath "$HOME/.appstoreconnect/private_keys/AuthKey_$K.p8"
      -authenticationKeyID "$K" -authenticationKeyIssuerID "$ISS")
[ -d ../rust/build/macos/FipsNode.xcframework ] || ../rust/build_macos.sh
export FIPS_PKGS="${FIPS_PKGS:-../..}"
xcodegen generate -q
mkdir -p build
xcodebuild archive -project FipsNodeMac.xcodeproj -scheme FipsNodeMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/dd -archivePath build/FipsNodeMac.xcarchive \
  ARCHS=arm64 DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" PROVISIONING_PROFILE_SPECIFIER= \
  "${AUTH[@]}" > build/archive.log 2>&1 || { tail -40 build/archive.log; exit 1; }
# Export by hand: xcodebuild -exportArchive left the SwiftPM resource bundle
# with its archive (development) signature, and App Store processing failed
# it (ITMS-90284). Sign inside-out, no --deep: nested bundles/frameworks/
# dylibs (no entitlements), then the appex, then the app.
DIST=${DIST:?set DIST to your Apple Distribution signing identity}
INST=${INSTALLER_IDENTITY:?set INSTALLER_IDENTITY to your 3rd Party Mac Developer Installer identity}
rm -rf build/sign build/export && mkdir -p build/sign build/export
ditto build/FipsNodeMac.xcarchive/Products/Applications/FipsNodeMac.app build/sign/FipsNodeMac.app
A=build/sign/FipsNodeMac.app X=$A/Contents/PlugIns/FipsNodeMacTunnel.appex
[ -z "$(find "$A" -name '*.debug.dylib')" ] || { echo "debug dylib in the app"; exit 1; }
cp build/profiles/app-appstore.provisionprofile "$A/Contents/embedded.provisionprofile"
cp build/profiles/tunnel-appstore.provisionprofile "$X/Contents/embedded.provisionprofile"
ent() { # source-entitlements bundle-id -> expanded plist path
  local o=build/sign/$2.entitlements
  sed "s/\$(AppIdentifierPrefix)/$TEAM./" "$1" > "$o"
  plutil -replace com\\.apple\\.application-identifier -string "$TEAM.$2" "$o"
  plutil -replace com\\.apple\\.developer\\.team-identifier -string "$TEAM" "$o"
  echo "$o"
}
find "$A" -depth \( -name '*.bundle' -o -name '*.framework' -o -name '*.dylib' \) -print0 |
  while IFS= read -r -d '' b; do codesign --force --timestamp=none --sign "$DIST" "$b"; done
codesign --force --timestamp=none --generate-entitlement-der --sign "$DIST" \
  --entitlements "$(ent Tunnel/FipsNodeMacTunnel.entitlements com.havenapp.fipsnode.tunnel)" "$X"
codesign --force --timestamp=none --generate-entitlement-der --sign "$DIST" \
  --entitlements "$(ent App/FipsNodeMac.entitlements com.havenapp.fipsnode)" "$A"
codesign --verify --strict --deep "$A"
productbuild --component "$A" /Applications --sign "$INST" build/export/FipsNodeMac.pkg >/dev/null
ls build/export/*.pkg
