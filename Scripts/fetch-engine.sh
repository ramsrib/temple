#!/usr/bin/env bash
#
# fetch-engine.sh — install the Ghostty engine the release workflow built,
# instead of building it here.
#
#   Scripts/fetch-engine.sh                 newest engine from a run on main
#                                           that matches this checkout's stamp
#   Scripts/fetch-engine.sh --from FILE     install a ghostty-engine.tar.gz
#                                           already on disk
#
# Why: building the engine takes ten minutes or more of every core, and every
# run of the workflow (a plain build-only run included) already uploads the one
# it built. Through Ghostty v1.3.1 this was also the only way to get one: zig
# 0.15 couldn't link against any macOS 26+ SDK. Since v1.4.0 (zig 0.17) a Mac
# with Xcode's Metal toolchain builds it too (Scripts/build-ghostty.sh); this
# stays the fast path. The artifact is named for its stamp (ADR-026): this
# finds the one whose stamp is this checkout's, and checks the stamp inside it
# again before anything in Vendor/ is replaced.
#
# Installs Vendor/GhosttyKit.xcframework and Vendor/ghostty/zig-out/share/
# {ghostty,terminfo}: what `swift build`, the tests and build-app.sh use.
# Needs `gh`, signed in to an account that can read the repository (on a Mac
# with several, GH_TOKEN=$(gh auth token --user ramsrib)).
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENDOR="$ROOT/Vendor"
REPO="${TEMPLE_REPO:-ramsrib/temple}"
TARGET="${GHOSTTY_XCFRAMEWORK_TARGET:-native}"

log() { printf '\033[1;34m[fetch-engine]\033[0m %s\n' "$*"; }
die() { echo "error: $*" >&2; exit 1; }

from=""
case "${1:-}" in
    "") ;;
    --from) from="${2:?--from needs a file}"; [[ -f "$from" ]] || die "no such file: $from" ;;
    -h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown argument: $1 (see --help)" ;;
esac

expected="$("$ROOT/Scripts/ghostty-stamp.sh" expected)"
digest="$(printf '%s\n' "$expected" | shasum -a 256 | cut -c1-16)"
[[ "$digest" =~ ^[0-9a-f]{16}$ ]] || die "could not compute the stamp digest"

work="$(mktemp -d "${TMPDIR:-/tmp}/temple-engine.XXXXXX")"
trap 'rm -rf "$work"' EXIT

if [[ -z "$from" ]]; then
    command -v gh >/dev/null || die "gh is not installed (brew install gh), or pass --from FILE"
    # arm64 whatever this shell's `uname -m` says (Rosetta): Temple ships, and
    # the stamp check requires, an arm64 slice.
    name="ghostty-engine-$digest-$TARGET-arm64"
    log "looking for $name in $REPO"
    # Newest unexpired artifact by that name from a run on main: a branch's
    # run could have built it with a different build-ghostty.sh.
    artifact="$(gh api "repos/$REPO/actions/artifacts?name=$name&per_page=50" \
        --jq '[.artifacts[] | select(.expired | not) | select(.workflow_run.head_branch == "main")]
              | sort_by(.created_at) | last | select(. != null) | "\(.id) \(.created_at)"')" \
        || die "could not list $REPO's artifacts (is gh signed in to an account that can read it?)"
    if [[ -z "$artifact" ]]; then
        echo "error: no engine for this checkout's stamp on $REPO:" >&2
        printf '%s\n' "$expected" | sed 's/^/         /' >&2
        echo "       Run the workflow once (build only: gh workflow run release -R $REPO)," >&2
        echo "       wait for it (gh run watch -R $REPO), then run this again." >&2
        exit 1
    fi
    id="${artifact%% *}"
    log "downloading artifact $id (built ${artifact#* })"
    gh api "repos/$REPO/actions/artifacts/$id/zip" > "$work/engine.zip" \
        || die "could not download artifact $id"
    unzip -q "$work/engine.zip" -d "$work/zip" || die "artifact $id is not a zip"
    from="$work/zip/ghostty-engine.tar.gz"
    [[ -f "$from" ]] || die "artifact $id holds no ghostty-engine.tar.gz"
fi

mkdir -p "$work/x"
tar -xzf "$from" -C "$work/x" || die "could not unpack $from"
for path in GhosttyKit.xcframework ghostty/zig-out/share/ghostty ghostty/zig-out/share/terminfo; do
    [[ -e "$work/x/$path" ]] || die "$from has no $path"
done

# The same comparison ghostty-stamp.sh check makes, before Vendor/ changes.
stamp_file="$work/x/GhosttyKit.xcframework/.temple-build-stamp"
[[ -f "$stamp_file" ]] || die "the engine in $from carries no build stamp"
have="$(grep -v '^target ' "$stamp_file" || true)"
if [[ "$have" != "$expected" ]]; then
    echo "error: the engine in $from was built from a different Ghostty tag, Zig or patch set:" >&2
    printf '%s\n' "$have" | sed 's/^/         /' >&2
    echo "       this checkout:" >&2
    printf '%s\n' "$expected" | sed 's/^/         /' >&2
    exit 1
fi

log "installing into $VENDOR"
# The resources first and the xcframework, which carries the stamp, last: an
# install that fails half way leaves no stamp that vouches for it.
mkdir -p "$VENDOR/ghostty/zig-out/share"
rm -rf "$VENDOR/GhosttyKit.xcframework"
for dir in ghostty terminfo; do
    rm -rf "$VENDOR/ghostty/zig-out/share/$dir"
    mv "$work/x/ghostty/zig-out/share/$dir" "$VENDOR/ghostty/zig-out/share/$dir"
done
mv "$work/x/GhosttyKit.xcframework" "$VENDOR/GhosttyKit.xcframework"
"$ROOT/Scripts/ghostty-stamp.sh" check
log "done: $(grep '^target ' "$VENDOR/GhosttyKit.xcframework/.temple-build-stamp" || echo 'target unknown')"
