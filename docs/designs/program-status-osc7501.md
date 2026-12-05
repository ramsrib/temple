# Program status (OSC 7501): research for Temple

Mentes 0b4feb15. Researched 2026-12-04. This note says what the protocol is,
what the agents Temple hosts already send, what stands between them and
Temple, and how Temple could use it.

**Built 2026-12-05 (ADR-052, Mentes 4f6f0224).** Two findings since: upstream
has no apprt action for it, so the forwarding patch is Temple's own, not a
backport; and Claude Code also turns reports off while
`CLAUDE_CODE_DISABLE_TERMINAL_TITLE` is set, in its settings' `env` too. The
captured reports of all three agents are in ADR-052.

## The problem it answers

Temple works out a tab's state by inference (`OpenSessionsModel`):

- a title change means working;
- a bell or an OSC 9/777 notification means stopped, which is attention if
  the tab is in the background;
- Return means working;
- a 15 s settle timer decays working to at rest.

Every one of these is a guess about a program that knows its own state. The
cost shows up in docs/designs/remote-ssh.md (B2, working at close) and in the
cold-read of `temple sessions`, where an agent took a status-like title
("need user response", written by dotfiles' tab-titler) for the session's
state. OSC 7501 lets the program say it.

## The protocol

Spec: [Program Status Protocol (OSC 7501)](https://www.superlogical.com/rex/docs/build/program-status),
revision 0.4 (2026-10-10), by Mitchell Hashimoto; announced in
[A Terminal Protocol for Program Status](https://mitchellh.com/writing/program-status-osc7501)
(2026-10-06).

```
OSC 7501 ; pairs ST        report
OSC 7501 ; ? ST            feature detection
pairs := key=value (":" key=value)*      value := [A-Za-z0-9_.,+/=-]*
```

- **`state`** (required): `idle`, `working` (may carry `progress` 0–100),
  `done` (finished; the user hasn't seen it yet), `blocked` (needs the
  user; `kind` is `permission`, `question` or `auth`), `error`. `clear`
  removes records. An unknown state makes the terminal ignore the report.
- **Other keys:**
  - `app`: a stable program id such as `claude-code`.
  - `msg`: one line, base64 UTF-8, at most 2048 bytes decoded. Untrusted; the
    terminal must not read meaning into it.
  - `title`: base64.
  - `id`: a `/`-separated path. Records are hierarchical: a root plus
    children such as subagents. Each report replaces its record whole.
- **Lifetime:** `working` and `blocked` are dropped when the process exits or
  a new shell prompt begins (OSC 133 A). `done` and `error` survive both, and
  the terminal decides when they have been seen. There is no heartbeat.
- **Feature detection:** a supporting terminal must answer `OSC 7501 ; ? ST`,
  optionally listing the states and kinds it accepts. A program that gets no
  reply (CSI c sent after the query tells it fast) treats the protocol as
  unsupported.
- **Limits and security:**
  - A report is at most 4096 bytes, and a terminal keeps at most 256 records
    (it must support at least 64).
  - A report whose `msg` or `title` decodes to a control character is
    refused whole.
  - Nothing is ever echoed back.
  - What a terminal shows outside the grid should say which terminal it came
    from.
  - Anything a record causes outside the terminal, such as a notification or
    a sound, should be rate-limited.

## What the agents send (measured on this Mac, 2026-12-04)

| Agent | Version | Sends | Gate |
|---|---|---|---|
| Claude Code | 2.1.337 (support since 2.1.295, 2026-10-08) | yes | Probes `OSC 7501 ; ?` at startup and reports only on a reply ("probe: no reply to OSC 7501 ; ?" otherwise). Off with `CLAUDE_CODE_DISABLE_TERMINAL_TITLE`, in a background worker (`CLAUDE_CODE_SESSION_KIND=bg`), and in terminals known to print unknown sequences. Sends the root record (preferring a `blocked` one) plus child records, and can drop `title`/`msg`. |
| Codex | 0.173.0 | yes | An emitter (`codex_tui::terminal_program_status`) that clears its record before suspend and before handing the terminal to an external program. The binary has no `7501;?` query and `codex features list` has no flag for it, so how it decides to send is **not established**. One secondary source says it was opt-in during the 0.163 alpha. |
| Antigravity (`agy`) | 1.5.24 | yes | Probes first. `AGY_CLI_OSC7501=off` turns it off; `=on` sends without a reply (for a terminal that supports it but doesn't answer); `AGY_CLI_OSC7501_MESSAGES=brief` leaves out the pending command or question. Stays `working` while background subagents run; daemon tasks such as dev servers don't count. |

Read from the installed binaries (strings and the bundled changelog). For
Claude Code, the code around the probe was read directly. No agent has been
watched sending a report to Temple yet: Temple doesn't answer the probe (see
below), so two of the three would send nothing to it today.

## Rex, and verifying against it

Rex is Superlogical's terminal (Hashimoto's company), in a waitlisted beta
admitting testers in batches. It holds the second implementation of the
protocol, next to libghostty's, and Claude Code's support was verified
against it before release. Temple can't verify against Rex: it isn't
available to us. It doesn't need to. The normative behavior is the spec, and
libghostty's parser is the reference implementation Temple would embed.
Verification would use captured reports from each agent, recorded through a
pty that answers the probe, replayed through the parser in tests.

## What stands between the agents and Temple

1. **Temple's libghostty predates the parser.** OSC 7501 parsing merged into
   libghostty-vt on 2026-10-06 ([ghostty#14560](https://github.com/ghostty-org/ghostty/pull/14560),
   `a4aacd91`). It ships in v1.4.0 (2026-10-27); Temple pins v1.3.1
   (`Scripts/build-ghostty.sh`).
2. **The embedding API doesn't forward it.** The parser reaches embedders
   through libghostty-vt's C API (`GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS`,
   where the embedder keeps the records). Temple embeds the full app runtime
   through `ghostty.h`, whose action list on `main` has `PROGRESS_REPORT`
   (OSC 9;4) and nothing for program status. The Ghostty app ignores the
   reports. So Temple needs a patch, beside the one in `Patches/ghostty/`:
   the termio stream handler raises a new apprt action carrying the parsed
   report, and `GhosttySurfaceView` handles it like `DESKTOP_NOTIFICATION`.
3. **The probe must be answered.** libghostty answers `OSC 7501 ; ?` only
   while the report effect is set. Without that answer Claude Code and `agy`
   never send anything. The patch has to set the effect, so the answer and
   the forwarding come together.
4. **tmux drops it.** A tab on a host runs its agent inside tmux, which
   neither forwards OSC 7501 nor answers the probe (remote-ssh.md, B2:
   measured with Codex on masterblaster). Passthrough (`allow-passthrough`)
   needs the program to wrap its sequence in DCS, which none does. `agy`'s
   `AGY_CLI_OSC7501=on` would make it send, but tmux would still drop the
   sequence. Host tabs therefore keep today's inference until tmux supports
   the protocol, or until Temple reads the agent's pane another way.

## OSC 3008, for comparison

[UAPI.15 OSC 3008: Hierarchical Context Signalling](https://uapi-group.org/specifications/specs/osc_context/)
answers a different question: who is in control of the terminal now. Its
contexts are a stack (`boot`, `shell`, `command`, `remote` for ssh,
`container`, `vm`, `elevate` for run0, `app`, …), opened with
`OSC 3008;start=<id>;type=…;user=…;hostname=…;cwd=…` and closed with
`OSC 3008;end=<id>;exit=success|failure|crash|interrupt;status=…`. systemd's
tools emit it (run0, nspawn, vmspawn). No agent Temple hosts does. It says
nothing about whether a program is working or waiting on the user, so it
can't stand in for OSC 7501. Its one point of contact with Temple is that
`remote` and `command` contexts could someday mark where an ssh session or
an agent's own commands begin in the scrollback. That is a separate idea,
not part of this.

## How Temple could use it

On this Mac, once the patch delivers reports:

- **A tab's activity comes from its agent's root record.** The mapping:

  | Record | Tab |
  |---|---|
  | `working` | `.running` |
  | `blocked` | `.needsAttention` (whatever the tab, since it can't go on without you) |
  | `done` in a background tab | `.needsAttention` |
  | `done` in the tab you're on, and `idle` | `.idle` |
  | `error` | at rest, with the error noted |

  The settle timer, the title-means-working rule and the bell-means-stopped
  rule stand aside for that spawn once a first report has come. They remain
  the fallback for agents and versions that send nothing, which is the same
  stand-aside rule the spec gives terminals for OSC 9;4.
- **Attention can say why.** For `blocked`, `kind` gives "needs permission",
  "has a question" or "needs you to log in". That is exactly what the
  dotfiles tab-titler guesses at today. `msg` is untrusted text, shown as
  plain text and never parsed.
- **The command line reports the fact, not an inference.** `temple sessions`
  already reports raw facts (`state`, `last_notification`, `exit_status`,
  `last_message_at`, PR #5). It could add the record as sent, for example
  `program_status: {state, kind, msg, at}`. Then an agent reading Temple's
  output stops depending on a title.
- **Lifetime is the spec's:** `working` and `blocked` end with the process,
  and `done` and `error` last until the tab is seen. Nothing is persisted:
  a restored tab starts with no record, and the agent reports again when it
  runs.
- **Subagent records** (Claude's children, `agy`'s background work) could
  later feed a per-tab detail. The first step uses the root record only.

Work, roughly in order:

1. Bump libghostty to v1.4.0 and re-check the existing patch. This is the
   larger risk: a renderer and SDK review, and the title-band and
   sidebar-inset tests.
2. Add a patch with an apprt action and the effect, plus `GhosttySurfaceView`
   handling.
3. Add the `TerminalSurface` delegate call and the mapping in
   `OpenSessionsModel`, with tests from captured reports.
4. Add the CLI field.
5. Update FEATURES.md and add an ADR.

Host tabs stay as they are.
