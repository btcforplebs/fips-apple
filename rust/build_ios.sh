#!/bin/bash
# Builds libfipsnode.a for iOS: device (aarch64-apple-ios) and simulator
# (aarch64-apple-ios-sim), and wraps both in FipsNode.xcframework with the
# header, for the app and its packet tunnel extension to link.
#
#   ./build_ios.sh            # both slices + xcframework
#   ./build_ios.sh device     # device slice only
#
# Output: build/ios/<target>/libfipsnode.a, build/ios/FipsNode.xcframework.
# From an Xcode build phase, PLATFORM_NAME picks the one slice it needs.
set -euo pipefail

CRATE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT_DIR="${CRATE_DIR}/build/ios"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
command -v cargo >/dev/null || { echo "error: cargo not found; install Rust (https://rustup.rs)" >&2; exit 1; }

case "${1:-${PLATFORM_NAME:-all}}" in
    device|iphoneos) TARGETS=(aarch64-apple-ios) ;;
    sim|iphonesimulator) TARGETS=(aarch64-apple-ios-sim) ;;
    all) TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim) ;;
    *) echo "usage: $0 [device|sim|all]" >&2; exit 2 ;;
esac

# Xcode's SDK settings point at iOS; host build scripts (ring, secp256k1)
# must not see them, or they link against the wrong SDK. The deployment
# target is kept: without it the C objects are built for the SDK's iOS.
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
cd "$CRATE_DIR"
for T in "${TARGETS[@]}"; do
    rustup target add "$T" >/dev/null
    env -u SDKROOT -u LIBRARY_PATH -u CPATH cargo build --release --lib --target "$T"
    mkdir -p "$OUT_DIR/$T"
    cp "target/$T/release/libfipsnode.a" "$OUT_DIR/$T/libfipsnode.a"
    echo "libfipsnode.a -> $OUT_DIR/$T ($(wc -c < "$OUT_DIR/$T/libfipsnode.a") bytes)"
done

mkdir -p "$OUT_DIR/include"
cp include/fipsnode.h "$OUT_DIR/include/"
cat > "$OUT_DIR/include/module.modulemap" <<'MAP'
module FipsNode {
    header "fipsnode.h"
    export *
}
MAP

if [ ${#TARGETS[@]} -eq 2 ]; then
    rm -rf "$OUT_DIR/FipsNode.xcframework"
    xcodebuild -create-xcframework \
        -library "$OUT_DIR/aarch64-apple-ios/libfipsnode.a" -headers "$OUT_DIR/include" \
        -library "$OUT_DIR/aarch64-apple-ios-sim/libfipsnode.a" -headers "$OUT_DIR/include" \
        -output "$OUT_DIR/FipsNode.xcframework" >/dev/null
    echo "FipsNode.xcframework -> $OUT_DIR/FipsNode.xcframework"
fi
