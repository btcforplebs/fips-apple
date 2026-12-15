#!/bin/bash
# Puts the FIPS engine fipsnode builds against in engine/src: our fork's
# `combined` branch (btcforplebs/fips) at the commit in engine/PIN. `combined`
# is upstream jmcorgan/fips master with our upstream PR branches merged in;
# it is the only place our engine changes live. Cargo.toml points at
# engine/src by path.
#
#   engine/fetch.sh           # check out engine/PIN
#   engine/fetch.sh --bump    # move engine/PIN to the fork's combined HEAD first
#
# Daily tracking: rebase the PR branches on upstream master and rebuild
# `combined` on the fork (rust/README.md says how), then run --bump,
# `cargo test` and ./build_ios.sh; commit engine/PIN, and the README line
# naming it, only if all of it passes.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
URL="https://github.com/btcforplebs/fips.git"
BRANCH="combined"
SRC="$HERE/src"

if [ ! -d "$SRC/.git" ]; then
    git clone --quiet --no-checkout "$URL" "$SRC"
fi
# An engine/src made by the old upstream-plus-patches script points at
# jmcorgan/fips; repoint it rather than make everyone re-clone.
git -C "$SRC" remote set-url origin "$URL"
git -C "$SRC" fetch --quiet origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"

if [ "${1:-}" = "--bump" ]; then
    git -C "$SRC" rev-parse "origin/$BRANCH" > "$HERE/PIN"
    echo "engine/PIN -> $(cat "$HERE/PIN")"
fi
SHA="$(tr -d '[:space:]' < "$HERE/PIN")"
git -C "$SRC" cat-file -e "${SHA}^{commit}" 2>/dev/null || git -C "$SRC" fetch --quiet origin "$SHA"

git -C "$SRC" am --abort >/dev/null 2>&1 || true
git -C "$SRC" checkout --quiet --force --detach "$SHA"
git -C "$SRC" clean -fdq
echo "engine/src = btcforplebs/fips $BRANCH at $SHA"
