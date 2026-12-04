#!/usr/bin/env bash
#
# check-app-resources.sh <Temple.app> — does the bundle carry the terminal
# engine's runtime resources?
#
# build-app.sh only warns when the engine's resources are missing, so a build
# without them still signs and notarizes. Two of them matter to every tab:
#   - Contents/Resources/ghostty: shell integration and themes
#     (GHOSTTY_RESOURCES_DIR points here).
#   - Contents/Resources/terminfo: the xterm-ghostty entry. Ghostty sets
#     TERMINFO to the folder beside its resources directory and keeps
#     TERM=xterm-ghostty, so without it `infocmp xterm-ghostty` fails in a tab
#     on any Mac with no ~/.terminfo copy (shipped that way through v0.15.0).
set -euo pipefail

APP="${1:?usage: $0 <path/to/Temple.app>}"
RES="$APP/Contents/Resources"

fail() { echo "error: $APP: $*" >&2; exit 1; }

[[ -d "$RES/ghostty/shell-integration" ]] || fail "no Contents/Resources/ghostty/shell-integration"
[[ -f "$RES/terminfo/78/xterm-ghostty" ]] || fail "no xterm-ghostty entry in Contents/Resources/terminfo"
# Read it the way a program in a tab would: TERMINFO set, no other source.
TERMINFO="$RES/terminfo" TERMINFO_DIRS="" HOME=/nonexistent infocmp -x xterm-ghostty >/dev/null 2>&1 \
  || fail "Contents/Resources/terminfo is there but infocmp cannot read xterm-ghostty from it"
echo "    resources: shell integration, xterm-ghostty terminfo"
