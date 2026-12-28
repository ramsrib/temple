#!/usr/bin/env python3
"""The Board's demo (`make demo-board`): made-up sessions old and new, tabs,
cards not started yet, one card waiting and one done, and stand-in agents
(Scripts/demo-agent.py), so every card can be opened, started and moved.

    Scripts/demo-board.py seed      # the stores and the stand-ins, from nothing
    Scripts/demo-board.py arrange   # after the import: tabs, columns, cards
    Scripts/demo-board.py wake      # with the app running: a few agents working

It keeps to its own folder, database and settings, apart from `make demo`'s.
`make demo-board` keeps what you did on the Board between runs;
`make demo-board-clean` starts it over.
"""
import json
import os
import shutil
import sqlite3
import subprocess
import sys
import time
import uuid
from datetime import datetime, timedelta, timezone

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEMO = os.environ.get("TEMPLE_DEMO_BOARD_DIR", "/private/tmp/temple-demo-board")
PROJECTS = f"{DEMO}/projects"
SUITE = "com.sriramb.temple.demo.board.settings"
now = datetime.now(timezone.utc)

HOUR, DAY = 1 / 24, 1
# (project, agent, what was asked, days ago, the last answer, open tab, colour)
SESSIONS = [
    ("acme-api", "claude", "rate limit login attempts", 0.2 * HOUR, "The limiter counts by account and by IP address. Ten failures in five minutes lock the account for fifteen.\n\nThe tests pass. Next I want to check how this behaves behind the load balancer.", True, "red"),
    ("acme-api", "claude", "the /orders endpoint returns 500 when the cart is empty", 3 * HOUR, "Found it: `total()` divides by the item count. I return an empty total instead and added a test for the empty cart.", True, None),
    ("storefront", "claude", "checkout button does nothing on mobile safari", 5 * HOUR, "Safari drops the tap because the button sits under the cookie banner's invisible overlay. Lowering the overlay's z-index fixes it.", True, None),
    ("pipeline", "claude", "backfill takes six hours, make it parallel", 1 * DAY, "It now runs one worker per partition and finishes in 48 minutes. I need your call on the worker count: 8 is safe, 16 is faster but close to the connection limit.", True, "purple"),
    ("infra", "claude", "terraform wants to recreate the load balancer", 1.4 * DAY, "The provider upgrade renamed an argument. Moving the state entry avoids the rebuild, and the plan is now empty.", True, None),
    ("acme-api", "codex", "audit the auth middleware for timing leaks", 2 * DAY, "Two comparisons were not constant time. Both now use `hmac.compare_digest`.", True, None),
    ("storefront", "claude", "lighthouse score dropped to 61, find the regression", 3 * DAY, "The hero image lost its width and height in the redesign, so the page shifts while loading.", False, None),
    ("notes-app", "claude", "offline sync conflicts are duplicating notes", 4 * DAY, "Two devices create the same note under different ids. Deriving the id from the note itself stops the duplicates.", False, None),
    ("pipeline", "claude", "set up alerting for the ingestion lag", 5 * DAY, "The alert fires when the lag stays above ten minutes. It needs the on-call channel's address from you.", False, "blue"),
    ("acme-api", "claude", "benefits of moving to http 3", 9 * DAY, "For your traffic, the gain is mostly on mobile: faster reconnects when the network changes. I would wait for the load balancer's support to leave beta.", True, None),
    ("acme-api", "claude", "rotate the signing keys", 11 * DAY, "The plan is written. Both keys stay valid for a week, then the old one is removed.", True, "blue"),
    ("infra", "claude", "move the CI cache to the shared bucket", 14 * DAY, "The cache moved. Builds are about two minutes faster.", True, None),
    ("notes-app", "claude", "add full text search over the local database", 18 * DAY, "Search works on titles and bodies. Ranking still needs a decision: by date or by relevance.", True, None),
    ("storefront", "codex", "convert the legacy sass to css modules", 23 * DAY, "Half of the files are converted. The checkout pages are left.", True, None),
    ("pipeline", "claude", "why does the nightly job drop rows", 26 * DAY, "Rows with a missing currency were skipped without a log line. They are now kept and flagged.", True, None),
]
BRANCHES = {
    "rate limit login attempts": "login-rate-limit", "backfill takes six hours, make it parallel": "parallel-backfill",
    "checkout button does nothing on mobile safari": "fix-safari-checkout", "rotate the signing keys": "key-rotation",
    "add full text search over the local database": "search",
}
# DEMO_SESSIONS=100: as many as a person who keeps every tab open has, most of them quiet.
MANY = int(os.environ.get("DEMO_SESSIONS", "0"))
ASKS = ["Both ways work. Should I keep the old endpoint for a release, or remove it now?",
        "The change is ready on a branch. Do you want me to open the pull request?",
        "I found two causes. The first is fixed; the second needs a schema change. Want me to go ahead?",
        "The numbers are in the table above. Which of the three should I build first?",
        "It passes here but not in CI. I need your call on whether to pin the version."]
ENDS = ["Fixed, with a test for the case that failed. All tests pass.",
        "The page now loads in 0.8 seconds instead of 3.1. The change is merged.",
        "Written up in docs/notes.md, with the two options I ruled out and why.",
        "Nothing is wrong with the code: the old value was cached. Clearing it is enough.",
        "Renamed everywhere, and the old name still works for one release."]
if MANY:
    names = ["acme-api"] * 9 + ["storefront"] * 4 + ["pipeline"] * 2 + ["infra", "notes-app", "billing", "mobile-app", "docs-site"]
    things = ["login page", "invoice export", "search index", "image uploads", "webhook retries", "settings screen", "email templates",
              "cache keys", "release script", "error messages", "date parsing", "onboarding"]
    verbs = ["fix the flaky test for the", "speed up the", "review the", "clean up the", "plan the next version of the", "find the bug in the",
             "write docs for the", "simplify the", "add logging to the"]
    ages = [0.3, 0.8, 1.6, 2.4, 3.5, 4.2, 5, 5.8, 6.5, 8, 9.5, 12, 13, 16, 20, 25]
    for i in range(MANY - len(SESSIONS)):
        SESSIONS.append((names[i % len(names)], "codex" if i % 6 == 5 else "claude", f"{verbs[i % len(verbs)]} {things[(i // len(verbs)) % len(things)]}",
                         ages[(i * 7) % len(ages)] + i / 500, (ASKS if i % 5 in (1, 3) else ENDS)[(i // 5) % 5], i % 6 != 0, "yellow" if i % 29 == 7 else None))
DONE = "the /orders endpoint returns 500 when the cart is empty"
WAITING = "terraform wants to recreate the load balancer"
PLANNED = [
    ("acme-api", "claude", "Add an audit log for permission changes"),
    ("storefront", "codex", "Try the new image format on the product pages and compare load times"),
    ("infra", "claude", "Write the restore drill for the database"),
]
# Started once the app is up, so the Board has an agent at work and one asking.
LIVE = [
    ("acme-api", "load test the login endpoint with a slow ramp"),
    ("pipeline", "add the refunds table and ask before you run the migration"),
]


def write(path, lines, when):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as fh:
        fh.write("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(path, (when.timestamp(), when.timestamp()))


def seed():
    shutil.rmtree(DEMO, ignore_errors=True)
    os.makedirs(f"{DEMO}/bin")
    os.makedirs(f"{DEMO}/antigravity-store")
    history = []
    for project, agent, title, days, answer, _, _ in SESSIONS:
        cwd, sid, when = f"{PROJECTS}/{project}", str(uuid.uuid4()), now - timedelta(days=days)
        os.makedirs(cwd, exist_ok=True)
        stamp = when.isoformat().replace("+00:00", "Z")
        if agent == "claude":
            write(f"{DEMO}/claude-store/{cwd.replace('/', '-')}/{sid}.jsonl", [
                {"type": role, "sessionId": sid, "cwd": cwd, "timestamp": stamp, "gitBranch": BRANCHES.get(title, "main"),
                 "message": {"role": role, "content": text if role == "user" else [{"type": "text", "text": text}]}} for role, text in (("user", title), ("assistant", answer))], when)
        else:
            write(f"{DEMO}/codex-store/sessions/{when:%Y/%m/%d}/rollout-{when:%Y-%m-%dT%H-%M-%S}-{sid}.jsonl", [
                {"timestamp": stamp, "type": "session_meta", "payload": {
                    "session_id": sid, "id": sid, "cwd": cwd, "originator": "codex-tui", "timestamp": stamp}},
                *({"timestamp": stamp, "type": "response_item", "payload": {"type": "message", "role": role, "content": [
                    {"type": kind, "text": text}]}} for role, kind, text in (
                        ("user", "input_text", title), ("assistant", "output_text", answer)))], when)
            history.append({"session_id": sid, "ts": int(when.timestamp()), "text": title})
    with open(f"{DEMO}/codex-store/history.jsonl", "w") as fh:
        fh.write("".join(json.dumps(h) + "\n" for h in sorted(history, key=lambda h: h["ts"])))
    for name in ("claude", "codex"):
        shutil.copy(f"{ROOT}/Scripts/demo-agent.py", f"{DEMO}/bin/{name}")
        os.chmod(f"{DEMO}/bin/{name}", 0o755)
        subprocess.run(["defaults", "write", SUITE, f"temple.settings.{name}Path", f"{DEMO}/bin/{name}"], check=True)
    print(f"seeded {len(SESSIONS)} sessions in {DEMO}")


def arrange():
    db = sqlite3.connect(f"{DEMO}/state/temple.sqlite")
    with db:
        ids = {}
        for project, _, title, *_ in SESSIONS:
            row = db.execute("SELECT id FROM session_state WHERE host = '' AND title = ? AND directory = ?",
                             (title, f"{PROJECTS}/{project}")).fetchone()
            if row is None:
                sys.exit(f"not imported: {title}")
            ids[title] = row[0]
        for position, (project, agent, title, _, _, tab, color) in enumerate(SESSIONS):
            db.execute("UPDATE session_state SET color = ? WHERE host = '' AND id = ?", (color, ids[title]))
            if tab and title != DONE:
                db.execute("""INSERT INTO open_tabs (project_path, host, session_id, position, agent, title, active)
                              VALUES (?, '', ?, ?, ?, '', 0)""", (f"{PROJECTS}/{project}", ids[title], position, agent))
        db.execute("UPDATE session_state SET archived = 1, archived_at = ? WHERE host = '' AND id = ?",
                   ((now - timedelta(hours=2)).strftime("%Y-%m-%d %H:%M:%S.000"), ids[DONE]))
        board = {
            "placements": [{"session_id": ids[WAITING], "host": "", "column": "blocked"}],
            "planned": [{"id": str(uuid.uuid4()), "text": text, "host": "", "directory": f"{PROJECTS}/{project}",
                         "agent": agent, "column": "later",
                         "created_at": (now - timedelta(hours=i)).strftime("%Y-%m-%dT%H:%M:%SZ")}
                        for i, (project, agent, text) in enumerate(PLANNED)],
        }
        for key, value in (("board", json.dumps(board)), ("board_tab", "active")):
            db.execute("INSERT OR REPLACE INTO ui_state (key, value) VALUES (?, ?)", (key, value))
    db.close()


def wake():
    """Through the app's own command line: one agent working, one asking."""
    env = {**os.environ, "TEMPLE_STATE_DIR": f"{DEMO}/state"}

    def temple(*args):
        return subprocess.run([f"{ROOT}/.build/debug/temple", "sessions", *args], env=env, capture_output=True, text=True)

    deadline = time.time() + 30
    while temple("ls").returncode != 0:
        if time.time() > deadline:
            sys.exit("the demo app did not answer: " + temple("ls").stderr)
        time.sleep(0.5)
    for project, prompt in LIVE:
        done = temple("new", f"{PROJECTS}/{project}", "--cli", "claude", "--background", "--prompt", prompt)
        if done.returncode:
            sys.exit((done.stderr or done.stdout).strip())


if __name__ == "__main__":
    steps = {"seed": seed, "arrange": arrange, "wake": wake}
    if len(sys.argv) != 2 or sys.argv[1] not in steps:
        sys.exit(__doc__)
    steps[sys.argv[1]]()
