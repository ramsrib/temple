#!/usr/bin/env bash
#
# readme-images.sh — retake the README screenshot (assets/screenshot.png) and
# redraw the GitHub social card from it (assets/social-card.png).
#
#   make readme-images
#
# Demo data only: a fresh fixture in /private/tmp/temple-demo and the SwiftPM
# binary, whose window frame lands in its own `temple-app` defaults domain,
# never the owner's. Home screen in front of a Claude Code, a Codex and an
# Antigravity tab (demo-data.py --readme), dark, 1440×900 window. Run it with the
# screen unlocked: a locked session skips usage reads, so the shot would
# have no usage meter, and the script refuses.
#
# The fixture is reset by removing /private/tmp/temple-demo and the demo's
# settings suite, never with demo-clean.py: that one also deletes sessions
# started in demo projects from the agents' real stores, which a screenshot
# has no business doing. Run
# `make demo-clean` yourself for that. A demo still running on the fixture
# (make demo, the bundled demo, another checkout's) stops the script.
#
# Two launches. The demo prunes three transcripts on purpose, and the first
# launch archives them and shows "3 sessions archived" until the run ends; the
# second launch, on the same fixture, has nothing left to archive, so that
# notice is not in the shot.
#
# The window is placed where the pointer isn't, so no row is drawn hovered;
# don't move the pointer over it while it is up. The card is drawn from
# scratch by Scripts/social-card.swift, which refuses a card GitHub's social
# preview upload would refuse (1 MB or more). Both images are written only
# once both are good.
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
# Only what this script sets: an inherited panel or appearance would be shot.
unset TEMPLE_SNAPSHOT_PRESENT TEMPLE_SNAPSHOT_APPEARANCE TEMPLE_SNAPSHOT_DIR

pid=""
stop() {   # quit the app this script launched, and reap it quietly
    [ -n "$pid" ] || return 0
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=""
}
trap 'stop; rmdir "$WORK" 2>/dev/null || true' EXIT   # a failed run keeps its logs
fail() { echo "readme-images: $*" >&2; exit 1; }

# A locked screen skips the usage reads (UsageMeterModel), so the sidebar's
# usage meter would be missing from the shot.
screen_locked() {
    swift - <<'SWIFT'
import CoreGraphics
let session = CGSessionCopyCurrentDictionary() as? [String: Any] ?? [:]
print((session["CGSSessionScreenIsLocked"] as? Bool ?? false) ? "yes" : "no")
SWIFT
}
[ "$(screen_locked)" = no ] || fail "the screen is locked: unlock it and rerun (a locked session has no usage meter)"

make build

# Any process with the demo database open is a demo using this fixture.
# Checked after the build, right before the reset, so a demo started while
# building is still caught.
if [ -e "$DEMO/state/temple.sqlite" ] && holders=$(lsof -t "$DEMO/state/temple.sqlite" 2>/dev/null); then
    fail "a demo is running on $DEMO (pid $(echo $holders)): quit it first, this resets its fixture"
fi
# The fixture and the demo's settings (a host or agent path set in an earlier
# demo would be in the shot), as demo-clean.py's own reset does.
rm -rf "$DEMO"
defaults delete com.sriramb.temple.demo.settings >/dev/null 2>&1 || true
./Scripts/demo-data.py --readme            # acme-api gets one session of each agent
.build/debug/templectl --import-all
./Scripts/demo-data.py --prune
./Scripts/demo-data.py --open-tabs         # a tab of each, none active: Home in front
pruned=$(wc -l <"$DEMO/pruned.txt" | tr -d ' ')

# Place the window on the main screen away from the pointer; print the frame
# and the screen's pixels per point.
read -r scale frame < <(WIN_W=$WIN_W WIN_H=$WIN_H swift - <<'SWIFT'
import AppKit
let w = Double(ProcessInfo.processInfo.environment["WIN_W"]!)!
let h = Double(ProcessInfo.processInfo.environment["WIN_H"]!)!
let main = NSScreen.screens[0], screen = main.visibleFrame, full = main.frame
guard screen.width >= w, screen.height >= h else {
    FileHandle.standardError.write("readme-images: the main screen's usable area (\(Int(screen.width))×\(Int(screen.height))) is smaller than \(Int(w))×\(Int(h))\n".data(using: .utf8)!)
    exit(1)
}
let p = NSEvent.mouseLocation
let mx = min(20, (screen.width - w) / 2), my = min(20, (screen.height - h) / 2)
// Each corner, inset where there is room, then flush to the edge.
let xs = [screen.minX + mx, screen.maxX - w - mx, screen.minX, screen.maxX - w]
let ys = [screen.minY + my, screen.maxY - h - my, screen.minY, screen.maxY - h]
let spots = xs.flatMap { x in ys.map { y in NSRect(x: x, y: y, width: w, height: h) } }
let pick = spots.first { !$0.insetBy(dx: -4, dy: -4).contains(p) }
    ?? spots.first { !$0.contains(p) } ?? spots[0]
if pick.contains(p) {
    FileHandle.standardError.write("readme-images: warning: the window covers the pointer in every corner it fits; if a row shows hovered, move the pointer off the main screen and rerun\n".data(using: .utf8)!)
}
print(Int(main.backingScaleFactor), Int(pick.minX), Int(pick.minY), Int(w), Int(h),
      Int(full.minX), Int(full.minY), Int(full.width), Int(full.height), "")
SWIFT
)
[ -n "${frame:-}" ] || fail "couldn't place the window"
defaults write temple-app "NSWindow Frame main-AppWindow-1" "$frame "

count_archived() {
    sqlite3 -batch -noheader -init /dev/null "$DEMO/state/temple.sqlite" \
        "select count(*) from session_state where archive_reason is not null" 2>/dev/null || echo 0
}

# Launch 1: let the archive sweep take the pruned sessions.
"$APP" >"$WORK/launch-1.log" 2>&1 &
pid=$!
n=0
for _ in $(seq 1 60); do
    n=$(count_archived)
    [ "$n" -ge "$pruned" ] && break
    kill -0 "$pid" 2>/dev/null || fail "the app quit on its own (log: $WORK/launch-1.log)"
    sleep 1
done
[ "$n" -ge "$pruned" ] || fail "the pruned sessions were never archived (log: $WORK/launch-1.log)"
sleep 1
stop

# Launch 2: the shot.
[ "$(screen_locked)" = no ] || fail "the screen locked during the run: unlock it and rerun"
TEMPLE_SNAPSHOT_DIR="$WORK/shots" TEMPLE_SNAPSHOT_APPEARANCE=dark \
    "$APP" >"$WORK/launch-2.log" 2>&1 &
pid=$!
sleep 8   # window up, rows loaded and settled
kill -0 "$pid" 2>/dev/null || fail "the app quit on its own (log: $WORK/launch-2.log)"
kill -USR1 "$pid"
shot="$WORK/shots/snapshot-01.png"
for _ in $(seq 1 20); do [ -s "$shot" ] && break; sleep 0.5; done
[ -s "$shot" ] || fail "no snapshot (log: $WORK/launch-2.log)"
# The hook writes the file in place: wait for its size to settle before quitting.
last=-1
while [ "$(stat -f %z "$shot")" != "$last" ]; do last=$(stat -f %z "$shot"); sleep 0.5; done
stop
[ "$(screen_locked)" = no ] || fail "the screen locked during the shot: unlock it and rerun"

want="$((WIN_W * scale))x$((WIN_H * scale))"
size=$(sips -g pixelWidth -g pixelHeight "$shot" | awk '/pixel/ {print $2}' | paste -sd x -)
[ "$size" = "$want" ] || fail "snapshot is $size, expected $want"

swift Scripts/social-card.swift "$shot" "$WORK/social-card.png"
mv "$shot" assets/screenshot.png
mv "$WORK/social-card.png" assets/social-card.png
rm -rf "$WORK"

echo
echo "Look at both before committing: assets/screenshot.png, assets/social-card.png"
echo "Then upload the card in GitHub → Settings → General → Social preview."
