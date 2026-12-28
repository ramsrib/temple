#!/usr/bin/env python3
"""A stand-in for `claude` and `codex` in `make demo-board`: it answers any
message after a few seconds, keeps its transcript in the demo's own store and
reports its state as the real ones do (OSC 7501), so sessions there can be
opened, started and stopped without running an agent or spending quota.

A message with the word "ask" makes it stop and ask for permission, and one
with the word "slow" keeps it working for 15 minutes.
Scripts/demo-board.py copies it to <demo>/bin/claude and <demo>/bin/codex.
"""
import base64
import json
import os
import sys
import time
import uuid
from datetime import datetime, timezone

HERE = os.path.dirname(os.path.abspath(__file__))
DEMO = os.path.dirname(HERE)
NAME = os.path.basename(__file__)
DIM, BOLD, OFF = "\033[2m", "\033[1m", "\033[0m"


def report(state, **pairs):
    fields = [f"state={state}", f"app={'claude-code' if NAME == 'claude' else 'codex'}"]
    fields += [f"{k}={base64.b64encode(v.encode()).decode() if k == 'msg' else v}" for k, v in pairs.items()]
    sys.stdout.write("\033]7501;" + ":".join(fields) + "\033\\")
    sys.stdout.flush()


def stamp():
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def find(root, sid):
    for folder, _, files in os.walk(root):
        for name in files:
            if sid in name and name.endswith(".jsonl"):
                return os.path.join(folder, name)


class Session:
    def __init__(self, sid):
        self.sid = sid or str(uuid.uuid4())
        self.cwd = os.getcwd()
        root = f"{DEMO}/{NAME}-store"
        self.path = find(root, self.sid)
        self.fresh = self.path is None
        if self.fresh and NAME == "claude":
            self.path = f"{root}/{self.cwd.replace('/', '-')}/{self.sid}.jsonl"
        elif self.fresh:
            now = datetime.now()
            self.path = f"{root}/sessions/{now:%Y/%m/%d}/rollout-{now:%Y-%m-%dT%H-%M-%S}-{self.sid}.jsonl"

    def append(self, *records):
        os.makedirs(os.path.dirname(self.path), exist_ok=True)
        with open(self.path, "a") as fh:
            for record in records:
                fh.write(json.dumps(record) + "\n")

    def say(self, role, text):
        if NAME == "claude":
            self.append({"type": role, "sessionId": self.sid, "cwd": self.cwd, "timestamp": stamp(), "gitBranch": "main",
                         "message": {"role": role, "content": text if role == "user" else [{"type": "text", "text": text}]}})
            return
        if self.fresh:
            self.append({"timestamp": stamp(), "type": "session_meta", "payload": {
                "session_id": self.sid, "id": self.sid, "cwd": self.cwd, "originator": "codex-tui", "timestamp": stamp()}})
            with open(f"{DEMO}/codex-store/history.jsonl", "a") as fh:
                fh.write(json.dumps({"session_id": self.sid, "ts": int(time.time()), "text": text}) + "\n")
            self.fresh = False
        self.append({"timestamp": stamp(), "type": "response_item", "payload": {
            "type": "message", "role": role,
            "content": [{"type": "input_text" if role == "user" else "output_text", "text": text}]}})

    def history(self):
        if self.fresh:
            return
        for line in open(self.path):
            record = json.loads(line)
            message = record.get("message") or (record.get("payload") if record.get("type") == "response_item" else None)
            if not message or "role" not in message:
                continue
            text = message["content"]
            if not isinstance(text, str):
                text = "".join(part.get("text", "") for part in text)
            print(f"{BOLD}> {text}{OFF}\n" if message["role"] == "user" else f"⏺ {text}\n")

    def turn(self, text):
        self.say("user", text)
        report("working")
        seconds = 900 if "slow" in text.lower().split() else 8
        for left in range(seconds, 0, -1):
            sys.stdout.write(f"\r{DIM}Working… {left}s{OFF}  ")
            sys.stdout.flush()
            time.sleep(1)
        sys.stdout.write("\r\033[K")
        if "ask" in text.lower().split():
            question = "Can I run the migration on the staging database?"
            report("blocked", kind="permission", msg=question)
            answer = input(f"{BOLD}{question}{OFF} (y/n) ")
            report("working")
            time.sleep(2)
            reply = "The migration ran on staging: 14 tables, no errors." if answer.startswith("y") else "I left staging as it was."
        else:
            reply = ("Done. This is the demo's stand-in agent, so nothing was changed.\n\n"
                     f"You asked: {text[:120]}")
        self.say("assistant", reply)
        print(f"⏺ {reply}\n")
        report("idle")


def main():
    args = sys.argv[1:]
    if "--version" in args:
        print("2.1.400 (Claude Code)" if NAME == "claude" else "codex-cli 0.180.0")
        return
    sid, words, i = None, [], 0
    while i < len(args):
        if args[i] in ("--session-id", "--resume", "-r", "resume") and i + 1 < len(args):
            sid = args[i + 1]
            i += 2
        elif args[i] == "--":
            words += args[i + 1:]
            break
        elif args[i].startswith("-"):
            i += 1 if "=" in args[i] or i + 1 >= len(args) or args[i + 1].startswith("-") or args[i + 1] == "resume" or i + 2 >= len(args) else 2
        else:
            words.append(args[i])
            i += 1
    session = Session(sid)
    print(f"{DIM}This is only a demo: a stand-in for {'Claude Code' if NAME == 'claude' else 'Codex'}, so nothing here uses your quota.\nIn Temple itself the real agent opens here. This one answers after 8 seconds; say “ask” and it asks you something.{OFF}\n")
    session.history()
    report("idle")
    if words:
        print(f"{BOLD}> {words[-1]}{OFF}\n")
        session.turn(words[-1])
    while True:
        text = input("> ").strip()
        if text:
            print()
            session.turn(text)


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        pass
