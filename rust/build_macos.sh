#!/bin/bash
# Builds libfipsnode.a for the Mac (aarch64-apple-darwin) and wraps it in
# build/macos/FipsNode.xcframework with the same header and module map as
# the iOS build, for app-mac/ (the Mac app and its packet tunnel).
#
#   ./build_macos.sh
#
# Run engine/fetch.sh first (the engine is btcforplebs/fips combined at engine/PIN).
set -euo pipefail

CRATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${CRATE_DIR}/build/macos"
T=aarch64-apple-darwin
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v cargo >/dev/null || { echo "error: cargo not found; install Rust (https://rustup.rs)" >&2; exit 1; }
[ -f "$CRATE_DIR/engine/src/Cargo.toml" ] || "$CRATE_DIR/engine/fetch.sh"

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
# Release has strip = true. With target == host, cargo strips the proc-macro
# dylibs too, and macOS 27 dyld then refuses them ("mis-aligned LINKEDIT
# string pool"). Keep build-time deps unstripped; the lib is still stripped.
export CARGO_PROFILE_RELEASE_BUILD_OVERRIDE_STRIP=false
cd "$CRATE_DIR"
rustup target add "$T" >/dev/null
env -u SDKROOT -u LIBRARY_PATH -u CPATH cargo build --release --lib --target "$T"
mkdir -p "$OUT_DIR/$T" "$OUT_DIR/include"
cp "target/$T/release/libfipsnode.a" "$OUT_DIR/$T/libfipsnode.a"
cp include/fipsnode.h "$OUT_DIR/include/"
cat > "$OUT_DIR/include/module.modulemap" <<'MAP'
module FipsNode {
    header "fipsnode.h"
    export *
}
MAP
rm -rf "$OUT_DIR/FipsNode.xcframework"
xcodebuild -create-xcframework \
    -library "$OUT_DIR/$T/libfipsnode.a" -headers "$OUT_DIR/include" \
    -output "$OUT_DIR/FipsNode.xcframework" >/dev/null
echo "FipsNode.xcframework -> $OUT_DIR/FipsNode.xcframework ($(wc -c < "$OUT_DIR/$T/libfipsnode.a") bytes)"
