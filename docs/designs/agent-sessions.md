# Agents that use Temple sessions: design

Status: built (2026-12-17, ADR-061); this is the design it was built from.
What differs in the build is under "As built". Revision 1 was reviewed by Gemini 4 Neon,
revision 2 by gpt-6.3-astra ("Review history", below). Revision 3 is the
owner's direction of 2026-12-17: **ship the simplest version that works the
same way every time, and leave the rest for later.** Builds on the command
line (ADR-034), agents reporting their own state (ADR-052), remote
(ADR-036), Antigravity (ADR-043, ADR-044).

## The goal

The owner's words: "I want any agents to work with any agents using Temple
as interface. So that I can in future build skills for agents to do their
own orchestration using Temple."

So: **any agent can start a session of any agent, give it work, wait for
it, read what it said and reply, on this Mac or on a host, through
Temple.** Temple supplies the building blocks; orchestration (splitting
work, choosing agents, retries, fan-out) lives in skills written on top.

### Principles

1. **Building blocks, not orchestration.** Nothing in Temple decides how
   work is split or routed.
2. **Every agent looks the same, from both sides.** The same commands and
   JSON for Claude, Codex and Antigravity, whichever of them calls. Another
   CLI later is an adapter inside Temple, not a change to skills.
3. **The JSON is a contract.** snake_case, the exact key set of every
   answer pinned by tests, refusals with a stable `reason` a skill can
   branch on.
4. **The agent's own facts, never Temple's guesses**: its transcript, and
   on this Mac its own state reports (OSC 7501). ADR-034's rule stands.
5. **Open to every caller.** Any caller reaches any session: start, read
   (screen included), send, wait, close. No access rules, allow-lists or
   limits on how many sessions are started (owner).
6. **Temple does not diagnose agents.** A CLI that is missing, signed out
   or out of quota says so in its own words; Temple passes them on.
7. **Do what the agent does.** A message is typed and sent with Return,
   and the agent does with it what it does with a person's: Temple adds no
   queue, no modes and no timing of its own.

## What was measured (2026-12-17)

Claude Code 2.1.352, Codex 0.177.4 and 0.179.0, Antigravity CLI (`agy`)
1.6.0, each in a fresh folder in tmux, outside Temple.

**Starting with a task**

- `claude "<prompt>"`, `codex "<prompt>"` and `agy -i "<prompt>"` start the
  interactive screen and run the prompt as the first turn. (`agy --prompt`
  is `--print`: one turn without the screen, then exit.)
- A folder's first launch asks whether to trust it (Claude, `agy`). The
  prompt waits behind the question and runs once it is answered. Claude's
  highlighted answer is **"No, exit"**. `agy` reports `blocked` there
  (ADR-052).
- **Codex updated itself at launch** (0.177.4 → 0.179.0) and exited after
  updating; 0.179.0 then opened an announcement dialog at startup ("Watch
  now / Don't ask again").

**Sending a message**

A message typed as a paste and then Return, several lines included,
arrives as one message in all three. What Return does while the agent
works, each CLI's default:

| | Return while working | also offered |
|---|---|---|
| Claude | joins the running turn: recorded as an attachment `queued_command`, read at the turn's next step; runs as its own turn if the turn ends first | Esc interrupts |
| Codex | joins the running turn (one `task_complete` for both) | Tab queues for after the turn; Esc interrupts |
| `agy` | queued, runs as the next turn | Esc cancels |

**Claude starts turns by itself**: when a background shell it started
finished, it began a turn with no message from anyone.

**The end of a turn is in the transcript**, for all three, so it can be
read on a host:

- Claude: a `system` record `subtype: "turn_duration"`, once per finished
  turn. An interrupted turn (Esc) writes none: it ends with a `user` record
  whose text starts `[Request interrupted by user`.
- Codex: `event_msg` `payload.type: "task_complete"`, after `task_started`;
  an interrupted turn ends with `event_msg` `turn_aborted` (`reason:
  "interrupted"`).
- `agy`: the conversation's row in `conversation_summaries.db`, `status`
  `CASCADE_RUN_STATUS_RUNNING` → `…_IDLE`, interrupted or not.
- A turn that fails (an API error) was not reproduced; on this Mac the live
  report's `error` ends it, on a host `wait` runs to its timeout.

**Reply text**: Claude's and Codex's assistant records; `agy`'s
`step_type` 15 steps, `step_payload` field 20.1 (decoded from a test
conversation; SESSION-FORMATS.md had only "the agent's reply").

**Live reports** (ADR-052, measured 2026-12-05): through a terminal that
answers OSC 7501's query, Claude sends `idle` at launch, then `working`,
`blocked kind=permission`, `idle`; Codex reports unasked and sends `clear`
on exit; `agy` reports `blocked` on its trust question; all three end a
finished turn `working` → `done`. **Host tabs get none** (tmux drops them),
and Claude sends none while `CLAUDE_CODE_DISABLE_TERMINAL_TITLE` is set.

## The building blocks

Five verbs, all on `temple sessions`, all with `--json` and `--host`.

```
temple sessions new ~/p --cli codex --prompt "Fix the failing test" --json
  → {"handle": "t-6f1c…", "id": null, "state": "running", …}
temple sessions wait t-6f1c… --json
  → {"reason": "stopped", "messages": [{"role": "assistant", "text": "…"}], …}
temple sessions send t-6f1c… "Now run the whole suite"
temple sessions wait t-6f1c…
temple sessions read t-6f1c… --screen
temple sessions close t-6f1c…
```

### Naming a session: its id, or the handle `new` gave

A session is its CLI's own id (ADR-034), but a new one may have none yet:
Codex and `agy` mint theirs as their first turn starts, and an `agy` held
at its trust question has none at all. So `new` also returns a **handle**,
an opaque string naming that tab for as long as it is open (Temple's tab
id; never shown as a session id, never stored as one). Every verb that
takes `<id>` also takes a handle. A caller can always wait on, read, send
to and close what it started, id or not. Answers carry both: `handle`, and
`id` (null until the CLI has one).

### `new [dir] --cli NAME [--host NAME] [--prompt TEXT | --prompt-file PATH] [--name TEXT] [--background]`

- **Refused when Temple already knows the CLI cannot run** there: its own
  detection (`AgentToolchain` here, the host's checks there) found no
  working one. Reason `not_runnable`, with the detection's own words
  ("no `agy` on your PATH"). Proven failures only; anything else launches,
  and the CLI says what is wrong.
- **The prompt goes on the CLI's command line**, never typed:
  `claude [--session-id ID] -- <prompt>`, `codex -- <prompt>`,
  `agy --prompt-interactive=<prompt>` (measured: a prompt starting with `-`
  works in all three this way; `agy -i -- <prompt>` fails, `agy` has no
  `--`). No NUL, at most 16 KiB; longer work goes in a file the prompt
  points to. On a host the prompt is written to a file in the launch's
  staging and the pane reads it, so it never counts against tmux's command
  size (the pane command already carries the script, folder and
  environment, `KeepAlive.paneCommand`, and quoting can grow text fourfold,
  `RemoteQuoting`).
- **The prompt is used once, at creation.** A restart or a reattach never
  sends it again. It does not count as typed input: the flag that decides
  "new or resume" on a host (`inputSubmitted`, `RemoteTabController`) is
  left alone, so a fresh Claude still launches with `--session-id`.
- **`--background`** opens the tab without moving the window. Today `new`
  activates the tab and brings Temple forward; that stays the default.
- **`--name`** gives the session the name a person can give it. Held on the
  tab until the id is known, then written.
- **`--host`** takes ⌘N-on-a-host's path (`RemoteTabController`); the
  folder is checked there, not here (today the command line and
  `ControlService.newSession` check it on this Mac).
- **Codex in one folder, one at a time.** A local Codex tab is matched to
  its rollout by when it started, and two started together in one folder
  are ambiguous (`SessionLauncher`, `LocalSessionSource`). Rather than a new
  way of identifying Codex, `new --cli codex` in a folder where another
  Codex launch is still waiting for its id waits for that one first (up to
  its usual window). Workers in one repository start a few seconds apart;
  each gets a sure id.
- Returns at once, with `handle`, and `id` when known (Claude's always is).

### `send <id|handle> TEXT` (or `--file PATH`, or stdin)

Types TEXT into the session's terminal as a paste, then presses Return.
The agent does what it always does with Return: joins the running turn
(Claude, Codex), or queues it (`agy`), or starts a turn if it was waiting.

- **Refused when it would not reach the agent's input:** `blocked` (the
  agent reports a permission, question or sign-in prompt: Return would
  answer it; this Mac only, see "Known limits"), `exited`, `not_launched`
  (a restored chip: `open` launches it), `not_connected` (a host tab whose
  client is not running, or has shown no sign of the session yet: the tab's
  phase reads `.connected` from the spawn, before ssh has authenticated, so
  `send` also needs `evidenceSeen`, set by the pane's record or a tmux
  title).
- **Cleaned first:** control characters other than tab and newline
  (C0, DEL, and C1, U+0080–U+009F, which include an 8-bit CSI that could
  end the paste early) are removed; `\r\n` and `\r` become `\n`. At most
  16 KiB.
- **Typed through the surface's hand-off queue** (`GhosttySurfaceView`
  `enqueue`, which file drops use), so a send and a drop never interleave;
  the queue reports whether the text was typed (today it drops it silently
  if the surface is gone), and Return follows as a key event once the paste
  is in.
- **On a host tab, ssh's escape is turned off** (`-o EscapeChar=none` on the
  tab's ssh): a pasted line starting with `~.` would otherwise disconnect
  it. The same is true of a person's paste today.
- **Best effort, said plainly.** Temple types; it cannot see a half-written
  prompt a person left in the box, or a dialog on a host. `send` answers
  `sent` when the text and Return were typed, not "the agent got it": the
  transcript says that, and `wait` reads it.

### `wait <id|handle>… [--timeout SECONDS]`

Returns when the agent has **stopped after your last send** (or after the
launch prompt, when nothing has been sent).

- **The rule is the transcript's, the same everywhere:** the message
  appears (a user record, or Claude's `queued_command`), and a turn end
  follows it. This covers both what Return did: joined the running turn
  (that turn's end) or queued (the next turn's end). On this Mac the live
  report wakes the wait early and adds `blocked`.
- **Answer:** `reason`, and `messages`, the agent's replies after your
  message, so most callers need no `read`:

| `reason` | meaning |
|---|---|
| `stopped` | a turn ended after the message |
| `blocked` | it reports a permission, question or sign-in prompt (`kind`, `message`); this Mac only |
| `exited` | its process ended (`exit_status` when known) |
| `closed` | its tab was closed |
| `timeout` | `--timeout` passed |

- **Several sessions:** with several ids or handles, returns when the first
  stops, naming which. A caller that wants all of them waits again with the
  rest.
- **Rounds:** the server answers within its handler deadline (150 s), so one
  request waits at most 120 s; the command line asks again until the
  caller's `--timeout`. Waiting requests do not count against the
  connection cap (32 at `accept()` today), and the command line's own
  socket timeout for `wait` is longer than a round.
- **On a host,** Temple reads the transcript's end over the tab's existing
  ssh connection every few seconds, only while someone waits. Nothing
  watches host transcripts today (`RemoteSessionSource` reports no changes).

### `read <id|handle> [--limit N] [--screen]`

- **Messages**, oldest first, the last N (default 20): `{"role", "text",
  "at"}`, prompts and replies only. Text a CLI injects is not a user message
  (Codex's `AGENTS.md` block and `<environment_context>`). Read through the
  owning host's `HostSessionSource`, identity checked first; `agy` on a
  host through `AntigravityRemote`, which today reads the ids, the first
  user step and the summary row without its `status`; it gains a query for
  the last steps (14 and 15) and the status.
- **Bounded**: the read widens from the end until it has N messages or hits
  its byte bound; answers stay under 256 KiB, with `truncated: true` when
  cut.
- **`--screen`** adds `screen_lines`, what the tab shows now (the reader
  `sessions.focused` uses). It works with no transcript at all: a trust
  question, a sign-in screen, a dialog.

### `ls`, `get`, `close`

- `ls` and `get` gain `handle` and `activity`: `working`, `stopped`,
  `blocked` (this Mac), `exited`.
- `close` refuses a session that is working by the agent's own facts (a
  `working` report, or a message with no turn end after it), not by the
  sidebar's reading, which decays after 15 s of quiet. `--force` as today.
  Its answer says what happened on a host: stopped, detached, or not
  confirmed.

## When an agent is not set up

The CLI's own words, in a known place:

1. **Not installed or will not run:** `new` refuses `not_runnable`.
2. **Signed out:** its sign-in screen. On this Mac `wait` returns
   `blocked`, `kind: "auth"`; on a host, `--timeout`. `read --screen` shows
   it either way.
3. **No plan or out of quota:** an error in the transcript (`read`), an
   `error` report, or an exit (`exited`, `exit_status`, the last screen
   lines).

## Answers and refusals

Refusals keep `code` (`not_found`, `ambiguous`, `refused`, `invalid`) and
add `reason`:

| reason | from |
|---|---|
| `not_runnable` | `new` |
| `blocked` | `send` |
| `exited` | `send` |
| `not_launched` | `send` |
| `not_connected` | `send` |
| `too_long` | `new`, `send` |
| `already_running` | `open`: the session already runs somewhere, another tab included, or that couldn't be checked; `--force` opens it anyway (ADR-069) |
| `opening` | `open`: the host has not answered within the wait; the tab is still opening in Temple |
| `quitting` | every action, `wait` |
| `outcome_unknown` | `new`, `send`, `close`: Temple acted, and the answer was lost (the socket's committed-then-expired case, `ControlSocket`) |

With `--json` an answer or a refusal is always JSON on stdout (today the
command line prints refusals as text). Exit status: 0 success, 1 refused,
2 usage, 3 timeout.

## Known limits

- **On a host, `blocked` is not seen** (no live reports through tmux).
  `send` can then type into a dialog, and `wait` runs to `--timeout`;
  `read --screen` shows the dialog.
- **Claude with `CLAUDE_CODE_DISABLE_TERMINAL_TITLE`** has no live reports,
  so on this Mac it is like a host tab.
- **Claude can start a turn by itself** (a finished background shell).
  `wait` is not confused by it (it looks for your message, then an end),
  but `activity` says `working` with no send behind it.
- **Codex may update itself at launch and exit**, or open with a startup
  dialog. `new` then shows `exited` or, with the prompt not yet run, a
  `wait` that times out; `read --screen` shows why.

## Later (not in this version)

- **Interrupt:** `sessions interrupt <id>` (Esc). All three stop on Esc.
- **Choosing queue or steer:** Codex queues on Tab; Claude and `agy` have
  one behaviour each. Return's default is enough for now.
- **Sending without typing:** `claude-msg` and `agy-msg` (dotfiles) reach a
  live Claude or `agy` through the agent's own channel; Codex has none for
  a running interactive session. Worth it if typing proves unreliable.
- **Who started whom:** a lineage record and `ls --started-by`. Until then a
  skill keeps the handles it started.
- **`blocked` on hosts:** getting live reports through tmux.
- **The window:** showing sessions under the one that started them.
- **A skill** in dotfiles teaching the loop, the reasons and what to do
  about each; orchestration skills build on it.

## Protocol 6

New commands `sessions.wait`, `sessions.read`, `sessions.send`; new request
fields (`prompt`, `name`, `background`, `ids`, `timeout`, `limit`,
`screen`, `text`); new answer fields (`handle`, `activity`, `reason`,
`messages`, `truncated`). A newer `temple` against an older running Temple
is told to reopen it. abra moves to 6 with it.

## Records this changes

- ADR-034: amendment "the command line is also for agents" (goal and
  principles); handles beside ids; `read --screen` by id and `send`, for
  every caller (widens the 2026-12-14 amendment).
- ADR-036: `new --host`; `EscapeChar=none` on tab ssh.
- ADR-052: the transcript as the source for turn ends, everywhere.
- SESSION-FORMATS.md: turn ends for all three, `agy` step 15 text, Claude's
  `queued_command`, Codex's self-update at launch.
- FEATURES.md, `temple sessions --help` (cold read of every message, per
  docs/copy-review.md), release notes, abra.

## Build order

1. `new` (prompt, name, background, host, `not_runnable`, handles, one
   Codex per folder at a time), `wait`, `read`, `activity`, the `close`
   fix, structured errors and exit codes, protocol 6.
2. `send`, `EscapeChar=none`.

**Tests:** protocol tests with exact key sets (`ControlServiceTests`);
reader and turn-end tests on fixture transcripts of all three agents,
including a steered message (Claude's `queued_command`, Codex's folded
turn), a queued one (`agy`), an interrupted and a failed turn, and Claude's
self-started turn; **fixture agents** that write into the stores `make
demo` redirects, since real agents write their own stores (`demo-data.py`);
the real agents, each, in an isolated acceptance run; hosts through the
Linux acceptance (`TEMPLE_REMOTE_ACCEPTANCE`, `masterblaster-mentes`).

## Checked before building (2026-12-17)

- A prompt starting with `-`: `claude -- <p>` and `codex -- <p>` work;
  `agy -i <p>` and `agy -i=<p>` work, `agy -i -- <p>` exits 2. Temple uses
  `--prompt-interactive=<p>`.
- Interrupted turns: recorded as above for all three. Failed turns: not
  reproducible on demand; covered by the live report on this Mac only.
- A host tab's proof of attachment: `evidenceSeen` with `.connected` and a
  live client (above).
- Codex's startup dialog and self-update: each appeared once (the first
  launch after an update) and could not be brought back; a later launch with
  a prompt ran it. Left as a known limit.
- `AntigravityRemote`: reads less than `read` and `wait` need (above).

## Decisions

All settled (owner, 2026-12-17): the goal and principles; open to every
caller, no limits; protocol 6 with abra after; callers on a host without
Temple are not a case; send with the CLI's own Return, no modes, no
interrupt yet; the simplest version first.

## As built (2026-12-17)

- `new`, `get`, `open` and `close` print the session object itself, as
  ADR-034's verbs always have; `wait`, `read` and `send` print an object
  with `session` (or `sessions`, for a `wait` that timed out on several).
- Waiting requests share the socket's connection cap, raised from 32 to 128,
  rather than standing outside it.
- `close` decides "working" by the agent's own facts first (its report, its
  transcript); its answer on a host is the one it already gave.
- On this Mac the wait reads the transcript every 0.5 s and the live report
  every 0.1 s; on a host, the transcript every 3 s.
- Verified live with all three CLIs on this Mac (first prompt, follow-up,
  a message sent mid-turn, waiting on two, timeout, refusals). On a host:
  unit tests, the launch through a real tmux, and the remote readers run by
  the local shell; not yet against a real host.
- A new folder's trust question blocks a new session (Claude and `agy`):
  `wait` answers `blocked`, `send` refuses, and nothing in Temple answers
  it. A caller starts sessions in folders the agent already trusts.
- After the code review (below): `wait` needs the message itself in the
  transcript, counts messages sent before it grew, and stops replies at
  the turn end that answered; `failed` for an error reported after the
  message; `transcript_unavailable` rather than a guessed mark; each
  session read on its own; `send` asks again before Return; Codex's first
  Return asks for its id again (Codex writes its rollout only then);
  round two: activity from the transcript's last turn boundary, apart from
  the wait; a sent message found by its text, awaited from Return, its mark
  kept until it is seen; a wait ends `closed` when the tab moves session;
  `read` refuses an unreadable transcript; locators found again on any
  failure; remote close needs evidence of rest; Codex's rollout name read
  in local time; `blocked` must stand four seconds;
  a remote launch that can't hand over its prompt fails.

## Review history

**Round 1, Gemini 4 Neon, on revision 1.** Remote tabs have no live
reports (taken: transcripts); `wait` returning early (taken: rule rewritten
in revision 3 around "your message, then an end"); host prompt size and
leading `-` (taken: staged prompt, `--`); process-tree attribution
dodgeable (lineage moved to Later); `send` gaps, C1 controls, hand-off
queue (taken); protocol and abra (bump, abra after); `new` stealing focus
(`--background`); `read` sizes and Codex's injected text (taken); access
proposals (out: open to every caller).

**Round 2, gpt-6.3-astra, on revision 2.**

- *No remote transcript watch*: right; `wait` reads the host transcript
  while waiting.
- *Delivery numbers don't prove which turn answers which message*: right;
  the rule is now "your message in the transcript, then a turn end".
- *`at_rest` can't make typing safe*: right; the at-rest rule is gone,
  `send` is best effort and says so, and the agent's own channels are in
  Later.
- *Pending sessions can't be addressed*: taken, handles.
- *Codex identity from its process is unproven*: taken, no new identity
  mechanism; one Codex launch per folder at a time.
- *Marking launch input changes the launch*: taken, the prompt is not
  typed input.
- *States collapse*: reduced to `working`, `stopped`, `blocked`, `exited`
  with the rules above; Claude rotation and remote `agy` `/clear` are not
  followed today and `wait` answers `closed` or times out there.
- *`wait --any` semantics*: first to stop, then wait again with the rest.
- *`read` cursors and branches*: `wait` returns the replies to your
  message; `read` stays "the last N".
- *`close` can stop a working worker*: taken.
- *Retries, `outcome_unknown`, exit codes*: taken; idempotency keys left
  out of this version.
- *Transport bounds, ssh `~.`*: taken.
- *Lineage*: moved to Later.
- *`make demo` can't validate transcripts*: taken, fixture agents.

**Code review, gpt-6.2-sol and gpt-6.3-astra, on the build.** Taken:
`wait` could take an earlier turn (a follow-up sent before the transcript
existed, two sends at one end, a read cut past the message, a Claude turn
begun by a background task, agy's queued message seeing the previous
run); missing evidence read as "stopped" or as mark 0; a slow host held up
wait-any and the timeout; Codex prompts written as markup were dropped;
a failed turn hung the wait; a working host tab whose ssh had dropped
could be stopped by `close --force`; Codex tabs whose first message came
after the launch window never got an id (also for ⌘T); a Return could
answer a question begun after `send` was accepted; a send could type into
the session a `/clear` moved the tab to; a remote prompt could be lost
while the launch succeeded; remote agy marks over-read; short reads gave
wrong ends; `outcome_unknown` on a committed timeout and never on a
protocol mismatch; `messages: []` always. Declined, each a narrow edge or
a feature: a durable record of a remote pending launch's input, separate
connection capacity for waits, per-message clipping flags, re-verifying a
cached transcript against replacement, durable handles, ssh escapes on
interactive tabs (kept off), and a terminal "id never found" answer.
