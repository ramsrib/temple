#!/usr/bin/env python3
"""Remove what a `make demo` run left behind, in the demo and in the agents'
real stores.

    ./Scripts/demo-clean.py            # what `make demo-clean` runs
    ./Scripts/demo-clean.py --dry-run  # say what would go, change nothing

The demo points Temple at fake stores (TEMPLE_*_ROOT), but a session started
from it runs the real CLI, which writes to its own real store: ~/.claude,
~/.codex, ~/.gemini/antigravity-cli. None of the three can be moved for one
run without losing its login (agy has no setting for it at all;
docs/SESSION-FORMATS.md), so they are cleaned up afterwards instead, each
through what owns it:

- Claude Code: its project folders for the demo's folders (Claude has no
  index beside its files).
- Codex: `codex delete <id>` for every thread whose folder is in the demo,
  found in a copy of Codex's own index (`state_5.sqlite`).
- Antigravity: `agy conversations clean --yes <id>...` for every conversation
  that started in the demo, found in a copy of `conversation_summaries.db`.

The agents' databases are only ever read, and from a copy: they are WAL
databases an agent may be writing to, and Temple never writes to an agent's
store. A missing CLI or store is skipped with a note, never an error.
"""
import glob
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile

DEMO = "/private/tmp/temple-demo"
# A demo folder as an agent may record it: the real path, or through /tmp.
DEMO_PREFIXES = ("/private/tmp/temple-demo/", "/tmp/temple-demo/")
DEMO_DEFAULTS_SUITE = "com.sriramb.temple.demo.settings"
HOME = os.path.expanduser("~")

dry_run = "--dry-run" in sys.argv[1:]


def say(msg):
    print(msg)


def run(argv):
    if dry_run:
        say("  would run: " + " ".join(argv))
        return True
    proc = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if proc.returncode != 0:
        say(f"  {argv[0]} failed ({proc.returncode}): {proc.stdout.strip()}")
        return False
    return True


def query_copy(db, sql, params=()):
    """Run a read-only query against a copy of a WAL database and its sidecars."""
    if not os.path.exists(db):
        return None
    with tempfile.TemporaryDirectory(prefix="temple-demo-clean.") as tmp:
        copy = os.path.join(tmp, os.path.basename(db))
        for suffix in ("", "-wal", "-shm"):
            if os.path.exists(db + suffix):
                shutil.copy2(db + suffix, copy + suffix)
        con = sqlite3.connect(copy)
        try:
            return [row[0] for row in con.execute(sql, params)]
        finally:
            con.close()


def in_demo(path):
    return any(path.startswith(p) or path == p.rstrip("/") for p in DEMO_PREFIXES)


def clean_claude():
    dirs = sorted(glob.glob(os.path.join(HOME, ".claude/projects/-private-tmp-temple-demo-*"))
                  + glob.glob(os.path.join(HOME, ".claude/projects/-tmp-temple-demo-*")))
    for d in dirs:
        if dry_run:
            say(f"  would remove {d}")
        else:
            shutil.rmtree(d, ignore_errors=True)
    say(f"Claude Code: {len(dirs)} demo project folder(s)" + (" found" if dry_run else " removed"))


def clean_codex():
    codex = shutil.which("codex")
    db = os.path.join(os.environ.get("CODEX_HOME", os.path.join(HOME, ".codex")), "state_5.sqlite")
    try:
        rows = query_copy(db, "SELECT id || char(9) || cwd FROM threads WHERE cwd LIKE ? OR cwd LIKE ?",
                          tuple(p.rstrip("/") + "%" for p in DEMO_PREFIXES))
    except sqlite3.Error as e:
        say(f"Codex: skipped, its index could not be read ({e})")
        return
    if rows is None:
        say("Codex: no store here, skipped")
        return
    ids = [row.split("\t", 1)[0] for row in rows if in_demo(row.split("\t", 1)[1])]
    if not ids:
        say("Codex: no demo sessions")
        return
    if not codex:
        say(f"Codex: {len(ids)} demo session(s) left, no codex on PATH to delete them: {' '.join(ids)}")
        return
    done = sum(run([codex, "delete", "--force", i]) for i in ids)
    say(f"Codex: {done} of {len(ids)} demo session(s)" + (" to delete" if dry_run else " deleted"))


def clean_antigravity():
    agy = shutil.which("agy") or (os.path.join(HOME, ".local/bin/agy")
                                  if os.access(os.path.join(HOME, ".local/bin/agy"), os.X_OK) else None)
    db = os.path.join(HOME, ".gemini/antigravity-cli/conversation_summaries.db")
    try:
        rows = query_copy(db, "SELECT conversation_id || char(9) || COALESCE(workspace_uris, '') "
                              "FROM conversation_summaries WHERE workspace_uris LIKE '%/tmp/temple-demo%'")
    except sqlite3.Error as e:
        say(f"Antigravity: skipped, its summaries could not be read ({e})")
        return
    if rows is None:
        say("Antigravity: no store here, skipped")
        return
    ids = []
    for row in rows:
        cid, uris = row.split("\t", 1)
        # workspace_uris is a JSON array of file:// URLs; match on the path.
        if any(("file://" + p.rstrip("/")) in uris for p in DEMO_PREFIXES):
            ids.append(cid)
    if not ids:
        say("Antigravity: no demo conversations")
        return
    if not agy:
        say(f"Antigravity: {len(ids)} demo conversation(s) left, no agy to delete them: {' '.join(ids)}")
        return
    ok = run([agy, "conversations", "clean", "--yes", *ids])
    say(f"Antigravity: {len(ids)} demo conversation(s)"
        + (" to delete" if dry_run else (" deleted" if ok else " NOT deleted")))


def clean_demo():
    if dry_run:
        say(f"would remove {DEMO} and the {DEMO_DEFAULTS_SUITE} defaults")
        return
    shutil.rmtree(DEMO, ignore_errors=True)
    subprocess.run(["defaults", "delete", DEMO_DEFAULTS_SUITE],
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    # The agents first: their sessions are found by the demo's folders, which
    # must not be needed afterwards, and nothing below depends on the demo.
    clean_claude()
    clean_codex()
    clean_antigravity()
    clean_demo()
    say("✓ demo data " + ("would be removed (dry run)" if dry_run else "removed"))


if __name__ == "__main__":
    main()
