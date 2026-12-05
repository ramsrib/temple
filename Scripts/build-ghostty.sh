#!/usr/bin/env bash
#
# build-ghostty.sh — produce Vendor/GhosttyKit.xcframework from a clean clone.
#
# Track T (Temple Terminal Engine). This is the single, reproducible entry point
# for building libghostty into the embeddable artifact SwiftPM links against
# (see Package.swift's `GhosttyKit` binaryTarget and docs/BUILDING-GHOSTTY.md).
#
# Pins (bump deliberately — zig/ghostty drift is the #1 build breaker):
#   - Ghostty tag:  v1.4.0
#   - Zig version:  0.17.0   (build.zig.zon `minimum_zig_version` for v1.4.0)
#
# It:
#   1. Ensures Vendor/ghostty is checked out at the pinned tag (clones if absent),
#      then applies Patches/ghostty/*.patch (each once; see step 1b).
#   2. Ensures the pinned zig is available (uses PATH zig if it already matches;
#      otherwise ~/.local/zig-<ver>/zig, downloading it if missing).
#   3. Runs `zig build -Demit-xcframework`, copies the result to
#      Vendor/GhosttyKit.xcframework, and stamps it with what it was built from
#      (Scripts/ghostty-stamp.sh — the app build refuses a stale artifact).
#
# Env overrides:
#   GHOSTTY_XCFRAMEWORK_TARGET=universal|native   (default: universal)
#       'universal' = macOS (x86_64+arm64) + iOS + iOS-sim slices — what Ghostty's
#       own mac app ships; portable but slow (~30–60 min cold).
#       'native'    = single macOS slice for the host arch — much faster
#       (~10–15 min), sufficient for local dev/CI on the same arch.
#
set -euo pipefail

GHOSTTY_TAG="v1.4.0"
ZIG_VERSION="0.17.0"
XCFRAMEWORK_TARGET="${GHOSTTY_XCFRAMEWORK_TARGET:-universal}"

# Repo root = parent of this script's dir.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VENDOR="$ROOT/Vendor"
GHOSTTY_SRC="$VENDOR/ghostty"
OUT_XCFRAMEWORK="$VENDOR/GhosttyKit.xcframework"

log() { printf '\033[1;34m[build-ghostty]\033[0m %s\n' "$*"; }

# ---------------------------------------------------------------------------
# 1. Ghostty source at the pinned tag.
# ---------------------------------------------------------------------------
mkdir -p "$VENDOR"
# fetch-engine.sh installs the engine's resources under zig-out with no source
# beside them. A build replaces them anyway, so clear them for the clone; any
# other non-checkout here is left for a person to look at (the clone fails).
fetched_only() {
    local entry name seen=
    for entry in "$GHOSTTY_SRC"/* "$GHOSTTY_SRC"/.[!.]*; do
        [ -e "$entry" ] || continue
        name="${entry##*/}"
        case "$name" in
            zig-out) seen=1 ;;
            .DS_Store) ;;
            *) return 1 ;;
        esac
    done
    [ -n "$seen" ]
}
if [ -d "$GHOSTTY_SRC" ] && [ ! -d "$GHOSTTY_SRC/.git" ] && fetched_only; then
    log "Removing a fetched engine's resources (no source checkout) before cloning"
    rm -rf "$GHOSTTY_SRC"
fi
if [ ! -d "$GHOSTTY_SRC/.git" ]; then
    log "Cloning ghostty $GHOSTTY_TAG into $GHOSTTY_SRC"
    git clone --depth 1 --branch "$GHOSTTY_TAG" \
        https://github.com/ghostty-org/ghostty "$GHOSTTY_SRC"
else
    current="$(git -C "$GHOSTTY_SRC" describe --tags --always 2>/dev/null || echo unknown)"
    log "ghostty already present at: $current (expected $GHOSTTY_TAG)"
fi
# The stamp written below vouches for the tag, so the checkout must be on it.
head_commit="$(git -C "$GHOSTTY_SRC" rev-parse HEAD)"
tag_commit="$(git -C "$GHOSTTY_SRC" rev-parse "$GHOSTTY_TAG^{commit}" 2>/dev/null || true)"
if [ "$head_commit" != "$tag_commit" ]; then
    echo "ERROR: $GHOSTTY_SRC is at $head_commit, not $GHOSTTY_TAG ($tag_commit)." >&2
    echo "       For a bump: rm -rf Vendor/ghostty Vendor/GhosttyKit.xcframework (docs/BUILDING-GHOSTTY.md)." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# 1b. Temple's patches on top of the tag (Patches/ghostty, ADR-026).
#
# Upstream fixes Temple needs before a release carries them — each one a
# commit from ghostty `main`, verbatim. Applied in name order, each exactly
# once: a patch that already reverses cleanly is in, one that neither applies
# nor reverses is a conflict and stops the build. Drop a patch when the pinned
# tag contains it.
# ---------------------------------------------------------------------------
for patch in "$ROOT"/Patches/ghostty/*.patch; do
    [ -e "$patch" ] || continue
    name="$(basename "$patch")"
    if git -C "$GHOSTTY_SRC" apply --reverse --check "$patch" 2>/dev/null; then
        log "patch already applied: $name"
    elif git -C "$GHOSTTY_SRC" apply --check "$patch" 2>/dev/null; then
        git -C "$GHOSTTY_SRC" apply "$patch"
        log "patch applied: $name"
    else
        printf 'ERROR: %s neither applies to nor is already in %s\n' "$name" "$GHOSTTY_SRC" >&2
        exit 1
    fi
done

# The stamp vouches for "tag + exactly these patches", so the source must be
# that — not a patch since removed from the series, not a local edit, not a
# stray file. Build the expected tree (the tag with the series applied) in a
# throwaway index, then snapshot the working directory on top of it with
# `add -A`: modified, deleted, patch-added and stray files all change the tree,
# so one comparison covers them. Files git ignores (zig-out, .zig-cache — build
# output) are outside it. The real index and working tree are not touched; on a
# mismatch we refuse rather than reset, since whatever is there may be someone's
# work. Called as an `if` condition, so `set -e` is off inside: every step
# propagates its failure, and an empty or unequal tree fails closed.
tree_with_series() {   # tree id of HEAD + Patches/ghostty, via index file $1
    GIT_INDEX_FILE="$1" git -C "$GHOSTTY_SRC" read-tree HEAD || return 1
    for patch in "$ROOT"/Patches/ghostty/*.patch; do
        [ -e "$patch" ] || continue
        GIT_INDEX_FILE="$1" git -C "$GHOSTTY_SRC" apply --cached "$patch" || return 1
    done
    GIT_INDEX_FILE="$1" git -C "$GHOSTTY_SRC" write-tree
}
tree_of_worktree() {   # tree id of the working directory as git sees it, via index file $1
    GIT_INDEX_FILE="$1" git -C "$GHOSTTY_SRC" add -A -- . || return 1
    GIT_INDEX_FILE="$1" git -C "$GHOSTTY_SRC" write-tree
}
source_tree_matches() {
    local idx want have
    idx="$(mktemp)" || return 1
    case "$idx" in /*) ;; *) idx="$PWD/$idx" ;; esac   # git -C resolves a relative one elsewhere
    want="$(tree_with_series "$idx")" || want=""
    have="$(tree_of_worktree "$idx")" || have=""   # starts from the expected index
    rm -f "$idx"
    [ -n "$want" ] && [ -n "$have" ] && [ "$want" = "$have" ]
}
if ! source_tree_matches; then
    echo "ERROR: $GHOSTTY_SRC is not exactly $GHOSTTY_TAG + Patches/ghostty:" >&2
    git -C "$GHOSTTY_SRC" status --short --untracked-files=normal | sed 's/^/       /' >&2
    echo "       (a patch removed from the series leaves its changes behind; so does a" >&2
    echo "       local edit). Move aside anything you want to keep, then:" >&2
    echo "       rm -rf Vendor/ghostty Vendor/GhosttyKit.xcframework && ./Scripts/build-ghostty.sh" >&2
    exit 1
fi
log "source is $GHOSTTY_TAG + $(ls "$ROOT"/Patches/ghostty/*.patch 2>/dev/null | wc -l | tr -d ' ') patch(es), nothing else outside ignored files"

# ---------------------------------------------------------------------------
# 2. Zig toolchain at the pinned version.
# ---------------------------------------------------------------------------
ZIG=""
if command -v zig >/dev/null 2>&1 && [ "$(zig version)" = "$ZIG_VERSION" ]; then
    ZIG="$(command -v zig)"
    log "Using zig from PATH: $ZIG ($ZIG_VERSION)"
else
    ZIG_HOME="$HOME/.local/zig-$ZIG_VERSION"
    ZIG="$ZIG_HOME/zig"
    if [ ! -x "$ZIG" ]; then
        arch="$(uname -m)"   # arm64 -> aarch64
        [ "$arch" = "arm64" ] && arch="aarch64"
        tarball="zig-${arch}-macos-${ZIG_VERSION}.tar.xz"
        url="https://ziglang.org/download/${ZIG_VERSION}/${tarball}"
        log "Downloading zig $ZIG_VERSION from $url"
        mkdir -p "$HOME/.local"
        tmp="$(mktemp -d)"
        curl -fsSL "$url" -o "$tmp/zig.tar.xz"
        tar -xf "$tmp/zig.tar.xz" -C "$tmp"
        mv "$tmp/zig-${arch}-macos-${ZIG_VERSION}" "$ZIG_HOME"
        rm -rf "$tmp"
    fi
    log "Using pinned zig: $ZIG ($("$ZIG" version))"
fi

# ---------------------------------------------------------------------------
# 2b. The Metal shader compiler. Xcode 26+ ships it as a separate component;
# without it the shader step fails with "missing Metal Toolchain".
#
# Through v1.3.1 (zig 0.15.2) this section also picked a macOS 15 SDK and put
# `xcrun` and `libtool` shims on the PATH: zig 0.15 could not link against the
# arm64e-only SDKs of Xcode 26+, and Xcode 26's libtool dropped zig 0.15's
# 2-byte-aligned archive members. Zig 0.17 links against the current SDK and
# writes archives libtool keeps (checked: Xcode 27.2, 2026-12-04), so both are
# gone; symbols_ok below still guards the archive.
# ---------------------------------------------------------------------------
if ! xcrun -sdk macosx metal --version >/dev/null 2>&1; then
    echo "ERROR: the Metal shader compiler is missing. Install Xcode's Metal toolchain:" >&2
    echo "    xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
fi
log "Using macOS SDK: $(xcrun --sdk macosx --show-sdk-path)"

# ---------------------------------------------------------------------------
# 3. Build the xcframework.
# ---------------------------------------------------------------------------
BUILT="$GHOSTTY_SRC/macos/GhosttyKit.xcframework"

run_zig_build() {
    # -Demit-macos-app=false: emitting the xcframework otherwise also builds
    # Ghostty's own macOS app bundle (xcodebuild), which we don't need and which
    # fails to link under Xcode 26; we only want the library artifact.
    "$ZIG" build \
        -Doptimize=ReleaseFast \
        -Dxcframework-target="$XCFRAMEWORK_TARGET" \
        -Demit-xcframework=true \
        -Demit-macos-app=false
}

# Sanity: the combined archive must actually contain the core libghostty
# symbols (see the libtool shim above for how they can silently go missing).
symbols_ok() {
    # NB: `grep -q` here would exit at first match, SIGPIPE-killing nm and (via
    # `set -o pipefail`) failing the check on a *good* archive. `grep -c` reads
    # all input.
    # Every slice's archive: `libghostty-internal.a` in a native slice,
    # `ghostty-internal.a` in the universal macOS one (lipo's output name).
    local slice lib count found=0
    for slice in "$BUILT"/*/; do
        [ -d "$slice" ] || continue
        lib=""
        for candidate in "$slice"libghostty-internal.a "$slice"ghostty-internal.a; do
            [ -f "$candidate" ] && { lib="$candidate"; break; }
        done
        [ -n "$lib" ] || return 1
        count="$(/usr/bin/nm "$lib" 2>/dev/null | grep -c "T _ghostty_app_new" || true)"
        [ "${count:-0}" -gt 0 ] || return 1
        found=$((found + 1))
    done
    [ "$found" -gt 0 ]
}

log "Building GhosttyKit.xcframework (target=$XCFRAMEWORK_TARGET) — this can take 10–60 min"
cd "$GHOSTTY_SRC"
run_zig_build

if [ ! -d "$BUILT" ]; then
    echo "ERROR: expected xcframework not found at $BUILT" >&2
    exit 1
fi

if ! symbols_ok; then
    # A broken archive can be cached from an earlier toolchain (zig's cache
    # key does not cover the system libtool). Clear the cache, rebuild once.
    log "Cached archive is missing core symbols — clearing .zig-cache and rebuilding once"
    rm -rf "$GHOSTTY_SRC/.zig-cache" "$BUILT"
    run_zig_build
    if ! symbols_ok; then
        echo "ERROR: a slice's archive is missing core ghostty symbols (ghostty_app_new)" >&2
        echo "       even after a clean rebuild (section 2b's note on archives)." >&2
        exit 1
    fi
fi
log "Symbol check passed (ghostty_app_new present)"

log "Installing artifact -> $OUT_XCFRAMEWORK"
rm -rf "$OUT_XCFRAMEWORK"
cp -R "$BUILT" "$OUT_XCFRAMEWORK"
# What this artifact was built from; build-app.sh and `make build` refuse a
# mismatch (Scripts/ghostty-stamp.sh, ADR-026).
stamp="$("$SCRIPT_DIR/ghostty-stamp.sh" expected)"
printf '%s\ntarget %s\n' "$stamp" "$XCFRAMEWORK_TARGET" > "$OUT_XCFRAMEWORK/.temple-build-stamp"

log "Done. Slices:"
ls -1 "$OUT_XCFRAMEWORK"
