#!/usr/bin/env bash
#
# readme-images.sh — retake the README screenshot (assets/screenshot.png) and
# redraw the GitHub social card from it (assets/social-card.png).
#
#   make readme-images
#
# Demo data only: a fresh `make demo` fixture in /private/tmp/temple-demo and
# the SwiftPM binary, whose window frame lands in its own `temple-app`
# defaults domain, never the owner's. Home screen, dark, 1440×900 window.
#
# Two launches. The demo prunes three transcripts on purpose, and the first
# launch archives them and shows "3 sessions archived" until the run ends; the
# second launch, on the same fixture, has nothing left to archive, so that
# notice is not in the shot.
#
# The window is placed where the pointer isn't, so no row is drawn hovered.
# The card is drawn from scratch by Scripts/social-card.swift, which refuses a
# card GitHub's social preview upload would refuse (1 MB or more).
#
# Uploading the card as the repo's social preview is still a manual step:
# GitHub → Settings → General → Social preview.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
DEMO=/private/tmp/temple-demo
APP="$ROOT/.build/debug/temple-app"
WORK="$(mktemp -d /private/tmp/temple-readme-images.XXXXXX)"
WIN_W=1440 WIN_H=900

export TEMPLE_CLAUDE_ROOT=$DEMO/claude-store
export TEMPLE_CODEX_ROOT=$DEMO/codex-store
export TEMPLE_ANTIGRAVITY_ROOT=$DEMO/antigravity-store
export TEMPLE_STATE_DIR=$DEMO/state
export TEMPLE_DEFAULTS_SUITE=com.sriramb.temple.demo.settings

if pgrep -f "^$APP\$" >/dev/null; then
    echo "a demo is already running ($APP): quit it first, this reseeds its fixture" >&2
    exit 1
fi

make build
./Scripts/demo-clean.py
./Scripts/demo-data.py
.build/debug/templectl --import-all
./Scripts/demo-data.py --prune

# Place the window on the main screen away from the pointer.
frame=$(WIN_W=$WIN_W WIN_H=$WIN_H swift - <<'SWIFT'
import AppKit
let w = Double(ProcessInfo.processInfo.environment["WIN_W"]!)!
let h = Double(ProcessInfo.processInfo.environment["WIN_H"]!)!
let screen = NSScreen.screens[0].visibleFrame, full = NSScreen.screens[0].frame
let p = NSEvent.mouseLocation, m = 20.0
let candidates = [
    NSRect(x: screen.minX + m, y: screen.minY + m, width: w, height: h),
    NSRect(x: screen.maxX - w - m, y: screen.minY + m, width: w, height: h),
    NSRect(x: screen.minX + m, y: screen.maxY - h - m, width: w, height: h),
    NSRect(x: screen.maxX - w - m, y: screen.maxY - h - m, width: w, height: h),
]
let fits = candidates.filter { screen.contains($0) }
guard let pick = fits.first(where: { !$0.insetBy(dx: -4, dy: -4).contains(p) }) ?? fits.first else {
    FileHandle.standardError.write("the main screen is smaller than \(Int(w))×\(Int(h))\n".data(using: .utf8)!)
    exit(1)
}
if pick.contains(p) {
    FileHandle.standardError.write("warning: the pointer is over every spot the window fits; move it to a screen edge if a row shows hovered\n".data(using: .utf8)!)
}
print("\(Int(pick.minX)) \(Int(pick.minY)) \(Int(w)) \(Int(h)) \(Int(full.minX)) \(Int(full.minY)) \(Int(full.width)) \(Int(full.height)) ")
SWIFT
)
defaults write temple-app "NSWindow Frame main-AppWindow-1" "$frame"

stop() { kill "$1"; wait "$1" 2>/dev/null || true; }  # wait reaps it quietly

# Launch 1: let the archive sweep take the pruned sessions.
"$APP" >"$WORK/launch-1.log" 2>&1 &
pid=$!
pruned=$(wc -l <"$DEMO/pruned.txt" | tr -d ' ')
for _ in $(seq 1 60); do
    n=$(sqlite3 "$DEMO/state/temple.sqlite" \
        "select count(*) from session_state where archive_reason is not null" 2>/dev/null || echo 0)
    [ "$n" -ge "$pruned" ] && break
    sleep 1
done
[ "$n" -ge "$pruned" ] || { kill "$pid"; echo "the pruned sessions were never archived (log: $WORK/launch-1.log)" >&2; exit 1; }
sleep 1
stop "$pid"

# Launch 2: the shot.
TEMPLE_SNAPSHOT_DIR="$WORK/shots" TEMPLE_SNAPSHOT_APPEARANCE=dark \
    "$APP" >"$WORK/launch-2.log" 2>&1 &
pid=$!
sleep 8   # window up, rows loaded and settled
kill -USR1 "$pid"
for _ in $(seq 1 20); do [ -f "$WORK/shots/snapshot-01.png" ] && break; sleep 0.5; done
stop "$pid"
[ -f "$WORK/shots/snapshot-01.png" ] || { echo "no snapshot (log: $WORK/launch-2.log)" >&2; exit 1; }

size=$(sips -g pixelWidth -g pixelHeight "$WORK/shots/snapshot-01.png" | awk '/pixel/ {print $2}' | paste -sd x -)
[ "$size" = "$((WIN_W * 2))x$((WIN_H * 2))" ] || { echo "snapshot is $size, expected $((WIN_W * 2))x$((WIN_H * 2))" >&2; exit 1; }

cp "$WORK/shots/snapshot-01.png" assets/screenshot.png
swift Scripts/social-card.swift assets/screenshot.png assets/social-card.png
rm -rf "$WORK"

echo
echo "Look at both before committing: assets/screenshot.png, assets/social-card.png"
echo "Then upload the card in GitHub → Settings → General → Social preview."
