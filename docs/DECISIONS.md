# Temple — Architecture Decision Records

Short, dated records of the choices that shape the project and *why*. Append new
ADRs; supersede rather than delete.

---

## ADR-001 — Name: **Temple**
**Date:** 2026-07-10 · **Status:** Accepted

A place you enter to do focused work — a home your agent sessions live in.
One word, weighty, memorable; reads clean as a verb-of-place ("it's in my
Temple"). Bonus meaning: *temple* = the side of the head, by the mind — a place
for thinking. Only dev-world echo is TempleOS (unrelated); no meaningful
collision.

Identity direction still open: sleek-minimal vs. a light "monks/acolytes do the
work" motif. Deferred — does not block engineering.

---

## ADR-002 — What Temple is
**Date:** 2026-07-10 · **Status:** Accepted

A native desktop app that wraps CLI coding agents (**Claude Code**, **Codex**)
and presents their sessions as a **chat-like, project-grouped index** — recent
sessions per project, click to open a tab with a **real terminal** that
auto-resumes that session. Think "Codex desktop / ChatGPT sidebar" as the shell,
a true terminal as the working surface.

---

## ADR-003 — Terminal engine: **libghostty** (hard requirement)
**Date:** 2026-07-10 · **Status:** Accepted

The terminal surface is Ghostty's engine embedded via its C API (`ghostty.h`).

**Consequence that drives everything else:** libghostty is not just a VT parser —
it is a **GPU renderer that owns a native OS surface** (Metal-backed `NSView` on
macOS; a GTK GL widget on Linux). The host *hosts that native surface as a
subview*. This is why the stack must be a native per-widget toolkit, not a
single-surface GPU framework or a webview.

> ⚠️ Assumption to validate in the Phase 0 spike: that libghostty is
> render-owning and exposes no "headless, you-draw-the-cells" mode. The whole
> architecture rests on this — confirm against Ghostty's source first.

libghostty is Zig; building it needs the Zig toolchain + Ghostty source. It is
frontier as a *standalone* embed, but no longer unproven — see the reference
implementations below.

**Update 2026-07-10 — standalone Swift embeds exist; risk materially lower.**
Beyond Ghostty's own macOS/Linux apps, third-party apps already embed libghostty
in a standalone Swift/AppKit host — closely validating this ADR's central
assumption *and* Temple's overall shape:

- **[cmux](https://github.com/manaflow-ai/cmux)** (manaflow-ai, MIT) — a native
  macOS Swift/AppKit terminal that uses **libghostty as a library (not a fork)**,
  with vertical tabs purpose-built for AI coding agents (git branch, PR status,
  cwd, ports, notifications per workspace) and a `cmux notify` CLI wired into
  agent hooks. This is essentially Temple's architecture and near-adjacent
  product — the single most relevant reference for Track T, and notable prior art
  worth studying for what it does and doesn't solve (see ADR-002).
- **[muxy](https://github.com/muxy-app/muxy)** — a lightweight **SwiftUI +
  libghostty** terminal; a second standalone-embed reference.
- **[awesome-libghostty](https://github.com/Uzaaft/awesome-libghostty)** — curated
  list of libghostty embedding projects and API notes.

Consequence: the "frontier standalone embed" risk in PLAN.md drops from *unknown*
to *demonstrated* — cmux/muxy are working proofs and readable source, alongside
Ghostty's own app.

---

## ADR-004 — Platforms: **macOS first; Linux later; not Windows**
**Date:** 2026-07-10 · **Status:** Accepted

Ghostty targets macOS + Linux only. A hard libghostty requirement therefore caps
us at **mac + Linux** — Windows is out of scope until Ghostty supports it (if
Windows ever becomes a must, *that* requirement collides with libghostty and one
has to give). We ship macOS first and treat Linux as a deferred second target.

---

## ADR-005 — Stack: **Swift + AppKit/SwiftUI, native** (no Rust, no webview)
**Date:** 2026-07-10 · **Status:** Accepted

Ranked by how cleanly each hosts libghostty's render-owning native surface:

| Option | libghostty embed | Verdict |
|---|---|---|
| **AppKit (Swift)** | add its `NSView` as a subview — trivial, = Ghostty's mac app | ✅ **chosen** |
| GTK (Linux, later) | add its widget to the tree — trivial, = Ghostty's Linux app | ✅ later |
| Webview (Tauri) | float a native view under a "hole" in the page | ❌ awkward |
| Single-surface Rust GPU UI (GPUI/iced/egui) | inject a foreign `NSView` over a wgpu window — fights the framework | ❌ hardest |

Swift/AppKit is the proven, lowest-risk path and gives the best native feel and
the Codex-desktop aesthetic we want.

**Why no Rust:** for a native Swift mac app, Rust earns its place *only* to share
non-visual logic with a **non-Swift (gtk-rs) Linux frontend** — a soft "someday."
The core here is light glue (watch dirs, parse JSONL, spawn processes, hold a
model); Swift does all of it natively with no hot path Rust would improve. An FFI
boundary now would tax mac iteration while the design is fluid. So: **no Rust
today.** See ADR-006 for how we keep the door open cheaply.

---

## ADR-006 — Internal layering: `TempleCore` (no AppKit) + `TempleUI`
**Date:** 2026-07-10 · **Status:** Accepted

Split the app into a **`TempleCore`** module — session index, file watching,
process spawning, data models, *zero* AppKit/SwiftUI imports — and the UI on top.
Costs nothing now, and makes any future Linux job well-bounded: either port
`TempleCore` to Rust behind an FFI, or run it as portable Swift under a GTK
shell. Decide *then*, with real information.

---

## ADR-007 — Session index is built from the CLIs' on-disk stores
**Date:** 2026-07-10 · **Status:** Accepted

The sidebar (projects → recent sessions) is driven by **reading the agents' own
session files**, not by scraping terminal scrollback. This decouples the nice UI
from any terminal-parsing fragility and is most of the app's value.

> **Since ADR-023 (2026-09-25):** the on-disk index is still the source of what
> sessions *exist*, but which of them Temple *shows* is Temple's own record —
> the rows in its DB — not the index.

> **Since ADR-029 (2026-10-03):** the sidebar is not built from these files at
> all. Rows are Temple's `session_state` records; a transcript fills a row's
> missing facts once and is otherwise read only to verify identity.

- **Claude Code** → `~/.claude/projects/<encoded-cwd>/<uuid>.jsonl`. One file per
  session; filename stem = session id; the *true* `cwd` is a field inside the
  file (the dir-name encoding is lossy — collides on paths with `-`/spaces —
  so we read `cwd` from the contents). Resume: `claude --resume <id>`.
- **Codex** → `~/.codex/sessions/YYYY/MM/DD/rollout-<iso>-<uuid>.jsonl`. First
  line is `type: session_meta` with `payload.session_id` + `payload.cwd`.
  `~/.codex/history.jsonl` lines `{session_id, ts, text}` give the first prompt
  (used as the session title). Resume: `codex resume <id>`.

"Resume" = spawn the agent's resume command in a new libghostty surface, with the
surface's working directory set to the session's `cwd`.

> ⚠️ Verify exact resume flags against installed CLI versions before wiring the
> launch path (`claude --resume` and `codex resume` are current best-known).

Full reverse-engineered schemas: [SESSION-FORMATS.md](./SESSION-FORMATS.md).

---

## ADR-008 — Session identity: id == CLI id; asymmetric minting
**Date:** 2026-07-10 · **Status:** Accepted

Temple's session id **is** the underlying CLI's session id (UUID), and each
session records its **type** (`claude` | `codex`). This keeps Temple's records
1:1 with the CLIs' own session files — no separate id space to reconcile.

Minting a *new* session's id differs by agent (verified against installed CLIs):

- **Claude Code — inject.** `claude --session-id <uuid>` accepts a caller-chosen
  id. Temple generates the UUID, passes it in, and **knows the id immediately**.
  (Also available: `-r/--resume <id>`, `-n/--name <name>`, `--fork-session`.)
- **Codex — reconcile.** Bare `codex` mints its own id (no injection flag). For a
  new Codex session Temple launches `codex [prompt]` then **watches
  `~/.codex/sessions` for the newly created rollout file** (match by `cwd` +
  creation time) and **adopts** its `payload.session_id`. Resume is direct:
  `codex resume <id> [prompt]`.

Consequence: the launch layer needs a small **reconciliation watcher** for the
Codex new-session case; everything else is deterministic.

> **Since 2026-12-17 (ADR-061):** Codex (0.179) writes the rollout at the
> first message, not at launch (measured: none nine seconds after a bare
> `codex`), though its header and name date it from the launch. A tab still
> unidentified asks again after its first Return, around its launch, once
> the launch's own round is over (`OpenSessionsModel.surfaceDidSubmitInput`).
> The rollout's name is in local time (`T17-41-02` for 01:41:02Z, UTC-8);
> the adoption pre-filter read it as UTC, which a write seconds after the
> launch hid (its modification time admitted it) and a write at the first
> message did not.

---

## ADR-009 — Persistence: session DB for app state; filesystem is source of truth
**Date:** 2026-07-10 · **Status:** Accepted

Two stores with clear ownership:

- **Filesystem session files** (`~/.claude/projects/**`, `~/.codex/sessions/**`)
  are the **source of truth** for session existence, content, `cwd`, and titles.
  Temple never writes them.
- **Temple's own session DB** (local, SQLite via GRDB.swift is the intended
  choice) holds **app state the CLIs don't track**: pinned/archived flags, custom
  name/order, tab-restore state, last-opened, and a fast cached index. Keyed by
  the CLI session id (ADR-008).

A **filesystem watcher** (FSEvents/`DispatchSource`) keeps the DB/index in sync as
session files appear/change. The DB is a cache + app-state layer, never the
authority — it can be rebuilt from disk at any time.

> **No longer wholly true (ADR-023, 2026-09-25):** which sessions are Temple's —
> the `session_state` rows, and how each joined — is authoritative and cannot be
> rebuilt from disk: nothing the CLIs write says Temple touched a session. Losing
> the DB now empties the default sidebar until sessions are opened again. The
> rest of this ADR stands.

> **Since ADR-029 (2026-10-03):** the DB is also the authority for a session's
> core fields (directory, title, last activity, host). The files remain the
> truth for what a session contains, and fill a field only where Temple has
> none.

> v0 note: `TempleCore` currently derives everything directly from disk with no
> DB. The DB lands when we add pins/tab-restore/process-registry (Phase 2–3).

---

## ADR-010 — Temple owns the agent processes; graceful lifecycle
**Date:** 2026-07-10 · **Status:** Accepted; amended by ADR-036 (an agent on another machine is not Temple's child process: an idle close ends it, a working one detaches, an unconfirmed end is listed and never performed later, and a quit leaves every one running)

Temple maintains the set of **running agent processes** (each a CLI in a
libghostty PTY surface) and is responsible for their clean lifecycle:

- **A tab *is* its agent process** (1:1, both directions). The terminal never
  hosts a bare shell — it always runs a claude/codex process directly, so there is
  no "detached process" state (an agent is always attached to a tab; a live tab
  always has an agent).
- **Close a tab** → gracefully end that session: signal the CLI to exit (flush its
  session file), `SIGTERM`, wait, force-kill only past a timeout, then reap. The
  session remains in the sidebar (it lives on disk) — closing a tab ends the
  *process*, not the *session*.
- **Process exits on its own** (user quits the agent — Ctrl+C, `/exit`; it
  finishes; or it crashes) → Temple detects the child exit and **auto-closes the
  tab.** Ctrl+D (EOF) is passed through to the agent unmodified — Temple never
  interprets it as detach/background. The session stays in the sidebar.
- **Quit the app** → shut down **all** live processes the same way before exiting;
  never orphan an agent, never quit mid-write (avoids corrupting session files).
- A **process registry** (in the DB, ADR-009) tracks live pids/sessions so a
  crash-restart can detect and adopt or clean up stragglers.

---

## ADR-011 — Title source: first human prompt (CLI summaries unreliable)
**Date:** 2026-07-10 · **Status:** Accepted

Ideal is the CLI-generated session title, but empirically Claude Code sessions do
**not** reliably carry a `summary`/title line in-file (0/40 recent sessions
sampled). So the working rule:

1. Use a CLI-generated **summary** if present (prefer it).
2. Else the **first human prompt** (skipping synthetic wrappers — slash-command
   echoes, `<local-command-caveat>`, `<bash-input>`; see
   `ClaudeSessionStore.isLikelyHumanPrompt`). *(implemented)*
3. Allow a **user rename**, stored in Temple's DB (ADR-009).

Optionally, Temple may set a name at launch (`claude --name` / Codex session
names) to influence the CLI's own display.

> **Re-checked 2026-09-25 (Claude Code 2.1.282):** Claude now writes
> `{"type":"ai-title"}` lines, but in only 5 of ~1,900 transcripts — 4 of them
> background sessions, the fifth with an agent name — and `{"type":"custom-title"}`
> in one, after a rename.
> The rule above still holds for what Temple launches. Codex keeps titles in its
> private `state_5.sqlite` `threads` table; see SESSION-FORMATS.md.

> **Since ADR-029 (2026-10-03):** the row's own `title` is what shows: the
> agent's terminal title as it runs, filled once from the transcript's
> recorded title facts (`titleFact`) when Temple has none.

---

## ADR-012 — Scope boundary: agent **sessions** only — not git, not the filesystem
**Date:** 2026-07-10 · **Status:** Accepted

Temple manages **terminal agent sessions** and nothing else. It does **not** run
git (no branch / checkout / worktree creation), does **not** create or edit files,
and does **not** manage repositories. A "project" is simply a **working directory**
an agent runs in; a "session" is an agent **process** in that directory.

Consequence: the new-session flow picks an **agent** + a **directory** (an existing
indexed project, or a "Choose folder…" pick) — never a branch or worktree. Any
git/worktree workflow a user wants is the *agent's* job inside its terminal, not
Temple's. This keeps Temple a thin, safe session manager with no destructive
filesystem/git surface area, and is revisited only if a concrete need appears.

---

## ADR-013 — v0.1 UX revisions from live use
**Date:** 2026-07-10 · **Status:** Accepted

Live use of v0.1 supersedes several speculative interaction choices in the
original UX spec. The shipped app favors stable spatial memory, project-scoped
actions, native window behavior, and visible failure over extra creation chrome.

- **Launcher-as-home** replaces the modal new-session composer. The empty-state
  launcher is the only general new-session UI; there is no separate sheet,
  dialog, or prompt composer. It launches empty agent terminals in a project or
  chosen directory *(ADR-008, ADR-012)*.
- A per-project **`+` menu** replaces the global “+ New session” primary action.
  Creation is scoped to each project header (plus the launcher's action rows,
  the tab-bar `+`, and `⌘T` for the default-agent fast path).
- Project and session order is frozen by recency at launch. New discoveries
  prepend, but existing rows never live-resort under the user *(ADR-009)*.
- The tab bar lives in the native unified title-bar toolbar band,
  ChatGPT/Codex-desktop-style, rather than in a separate strip below a custom
  frameless titlebar.
- **`⌘B` toggles the sidebar**, superseding the earlier `⌘\` choice in UX.md.
- Closing a busy tab asks for native confirmation before interrupting its agent.
  A non-user-initiated exit within roughly five seconds of spawn remains visible
  with a red exited dot so launch failures cannot flash away *(extends ADR-010)*.
- Per-agent arguments apply to every new and resumed launch. Defaults deliberately
  bypass permission/sandbox gates — `--dangerously-skip-permissions` for Claude
  and `--dangerously-bypass-approvals-and-sandbox` for Codex — accepting that risk
  for this local single-user app; either value is overridable or clearable in
  Settings *(ADR-008)*.
- The v0.1 app identity is settled as **`com.sriramb.temple`**, for both the
  bundle identifier and the `os.Logger` subsystem prefix. The app adopts the
  login-shell `PATH`, raises `RLIMIT_NOFILE`, caches the session index, and
  retries files observed mid-write so sessions appear promptly. Its embedded
  terminal uses a Temple-owned Adwaita/Adwaita Dark config and never reads the
  user's Ghostty config.
- Distribution is a deliberately monochrome/no-blue, Developer-ID signed app;
  `make install` provides the local installation path. Notarized `.dmg`
  packaging remains later.

---

## ADR-014 — Docs consolidation for the public repo
**Date:** 2026-07-10 · **Status:** Accepted

FEATURES.md is now the single product document: what Temple is, its shipped
behavior, and its roadmap. UX.md and PLAN.md are retired, with their live content
absorbed into FEATURES.md; DECISIONS.md remains the append-only “why” record,
while SESSION-FORMATS.md and BUILDING-GHOSTTY.md remain technical references.
Historical references to UX.md and PLAN.md in older ADRs remain intact as history.

---

## ADR-015 — The window is the app: closing it quits, and a relaunch returns to the active tab
**Date:** 2026-08-24 · **Status:** Accepted

Temple is a single-window, document-less app, so the window's lifetime *is* the
app's. Closing it now quits through the normal `applicationShouldTerminate` path
*(ADR-010)* rather than leaving a windowless process behind.

Keeping the process alive was not the safe option it appeared to be. The agents
kept running with no way to see or reach them, and the moment a new window was
created SwiftUI rebuilt `RootView` — which recreates the terminal surface views
and drops the old ones, killing every attached agent within seconds and skipping
the graceful drain entirely. Measured: alive 60s after the window was shut, gone
5s after reopening it. The alternative fix (make the surfaces survive window
re-creation, plus an `applicationShouldHandleReopen`) is strictly more machinery
in service of a state — an invisible app holding live agents — that we do not
want to offer.

Because the close button is one stray click, quitting now **asks** when any agent
is mid-task, and cancels cleanly without freezing the tab set. Idle sessions
never prompt: they resume from disk with nothing lost. This applies to `⌘Q` too,
so both routes out of the app behave identically *(extends ADR-010, and the
busy-tab confirmation in ADR-013)*.

**The question must be asked before the window closes, from `windowShouldClose`.**
v0.1.13 shipped it in `applicationShouldTerminate`, which AppKit only reaches once
the window is already destroyed: the prompt appeared over nothing, Cancel had no
window to return to, and SwiftUI — its `WindowGroup` now empty — tore the scene
down and exited regardless of `.terminateCancel`. Cancel lost exactly the work it
offered to protect. Nor may the close handler answer by starting a termination and
letting *that* ask: `NSApp.terminate()` re-enters the close callback, and one click
produced two prompts. The close handler decides in place, and a close it approved
marks the quit as already-confirmed so the drain does not re-ask. Deciding there
means displacing SwiftUI's window delegate, so Temple interposes a forwarding
proxy that answers this one selector and passes everything else through,
reinstalled whenever the window becomes main or key, swept once at launch for a
window that became main before the observers existed, and dropped when the window
closes.

Two traps found by review, both real. The prompt must not be gated on a window
being *visible*: `isVisible` and `canBecomeMain` are false for a minimized or
⌘H-hidden window, so that test skipped the warning for an app the user could
restore perfectly well, and killed the agent in silence. The gate is the window's
lifetime instead — it exists until it posts `willClose`. And the "already asked"
approval is scoped to the window that was closing and expires on the next run-loop
turn; a global flag would be banked by a close that never terminated and spent
later by an unrelated ⌘Q.

Restore is the other half of making an accidental quit cheap. Lazy restore
*(ADR-009)* rebuilt the chips but left no tab active, so every relaunch landed on
the launcher and read as "Temple lost my session". The persisted tab set now
records **which** tab was active (`open_tabs.active`), and restore reactivates
exactly that one — resuming a single agent, not the whole set. Quitting from the
launcher (`⌘⇧H`) still returns to the launcher: an empty active tab is a
deliberate choice by the user, not missing state to be filled in.

---

## ADR-016 — Find in the terminal is libghostty's search; Temple draws the bar
**Date:** 2026-09-02 · **Status:** Accepted

`⌘F` finds text in the active terminal. Matching, highlighting and scrolling to
a match are libghostty's own search (1.3+), driven through its binding actions
(`search:<needle>`, `navigate_search:next|previous`, `end_search`) and reported
back through the `start_search` / `end_search` / `search_total` /
`search_selected` actions. Temple contributes only the bar over the terminal's
top-right corner and the per-tab state behind it. Reimplementing search over
the scrollback in Temple was never on the table: the terminal already has an
indexed, thread-off-main search that tracks content as it scrolls, and a second
one could only disagree with it.

Consequences and choices:

- **The bar is a view of `TerminalFindModel`, which lives on the `SessionTab`,
  not in the view.** `MainContentView` rebuilds the terminal view on every tab
  switch (`.id(tab.id)`), so view-owned state would close the search each time.
  The bar claims the keyboard only when the model was asked to open (a focus
  request consumed once), never on a plain rebuild — returning to a tab with a
  search open leaves the keyboard with the terminal.
- **The surface API stays optional.** `TerminalSurface` gained `search`,
  `navigateSearch`, `endSearch` and four delegate callbacks, all with default
  no-ops, so the stub and test doubles need nothing and the UI shows no count
  for a surface that cannot search.
- **`⌘F` moved off the sidebar.** Focusing sidebar search was the only thing
  the key did before; the sidebar field is now click-only and has no shortcut.
  `⌘F` with no terminal on screen does nothing (the Edit menu item is disabled).
- **Keys stay with `KeyCatcher`.** `⌘F`, `⌘G`, `⌘⇧G` are handled by Temple's
  event monitor so they work from the field and from the terminal alike; the
  Edit menu's system Find submenu is replaced by items that mirror them, per the
  menu-mirrors-KeyCatcher rule (the placement covers the whole text-editing
  group — Spelling, Substitutions, Transformations, Speech go too; none applies
  to a terminal). Find Next / Previous act only while the bar is open, as the
  keys do. A floating panel (`⌘K` / `⌘Y` / `⌘N` / `⌘/`) swallows `⌘F` and `⌘G`:
  it owns the keyboard and the bar must not take focus underneath it. libghostty's own `⌘E` (search the selection) and
  `Esc` (end an active search) still fire when the terminal has focus, and the
  bar follows them through the callbacks.
- **Ghostty's defaults are kept where they matter.** Short needles (1–2 chars)
  are debounced 300 ms; the count uses the compact `3/12` form inside the field
  and is silent when nothing matches; `Esc` in a focused terminal during an
  active search ends the search rather than reaching the agent (the next `Esc`
  goes through). Navigation does not wrap at the last match — libghostty does
  not, and a "select first" action does not exist to fake it with.

---

## ADR-017 — Archive is a visibility mask Temple owns; manual project order sits above recency
**Date:** 2026-09-06 · **Status:** Accepted; amended by ADR-030 (Temple archives a session nobody can resume, its transcript or its folder gone) and ADR-031 (archive is a scope of History; opening or restoring brings back one session, Restore project is named)

The sidebar had grown past the point where "grouped by project, newest first"
found anything: too many finished sessions, too many projects in an order nobody
chose. Two additions, both Temple-side state in the session DB (ADR-009), neither
touching a session file (ADR-007).

- **Archiving hides; it never deletes or moves.** A session or a whole project
  can be archived. Archived things leave every browse surface — sidebar, `⌘K`,
  `⌘Y`, launcher recents, the `⌘N` picker — and live only in the `⌘⇧Y` archive
  browser, a sibling of `⌘Y`. The sidebar carries **no** archive section: the
  point was a tidier rail, and an "Archived" group at the bottom would grow
  without bound and undo it. A project is a visibility mask over its sessions:
  archiving one hides the pins inside it, unarchiving brings them back; archiving
  a single session clears its pin, because pinned-and-put-away is a
  contradiction.
- **Opening is the only implicit unarchive.** Resuming an archived session from
  the browser, or starting a session in an archived project, brings it back — you
  went looking for it. Activity on disk does not: a session resumed in some other
  terminal updates its file and stays archived, because a file changing is not a
  decision. Archive is refused while the session (or any session in the project)
  has an open tab; the alternative — closing through the busy-agent prompt and
  archiving on completion — made a menu item asynchronous.
- **Manual project order wins over recency, and unplaced projects float above
  it.** A project header is a drag handle: drop it on another header to land
  above that project, or anywhere in that project's body to land below it (a
  collapsed project has no body, so the lower half of its header means below),
  with an insertion line marking the slot. The launcher's Recent Projects are
  the sidebar's first five, so they follow the same order. The whole visible order persists; projects
  the user has never placed — every newly discovered one — sort above the placed
  block in the launch-frozen recency order, so new work surfaces at the top
  instead of falling under the eight-project cap. Hidden (archived, noise)
  projects keep the slot they held; a move rewrites the visible slots through
  them. The drag payload is a private in-process type, never text, so a drop that
  misses the rail cannot paste a path into a live terminal. Move Up/Down menu
  items were tried first and rejected as too clumsy for a list this long. "Move
  to Top" by drag is therefore not a permanent top — a new project will still
  appear above it until placed. Accepted on purpose.

## ADR-018 — The sidebar owns its layout; its actions live in the title bar
**Date:** 2026-09-22 · **Status:** Accepted

A redesign pass on the rail, aimed at readability and structure, not density
(a first attempt that shrank rows was rejected: "compaction is not the goal").
Four decisions came out of it.

- **The rail is a plain `ScrollView { VStack }`, not a `.sidebar` List.** The
  List is an AppKit source list whose row height comes from the system "Sidebar
  icon size" through SwiftUI's own delegate — `defaultMinListRowHeight`,
  `controlSize` and the table's `rowHeight` were each tried and none moved a
  row — and a `LazyVStack` animated children it re-created from its own origin,
  so a collapsing project's rows flew up over the header. Owning the layout
  made the pitch ours and retired the negative row insets that fought the
  List's indent. The disclosure is `if expanded { rows }` inside a clipped
  stack: rows leave the tree when folded and are swallowed inside the group's
  box while they fade. Cost accepted: nothing is lazy; the rail is capped, and
  "N more projects" is the one path that could make that felt.
- **Project headers speak the launcher's section language.** Uppercase,
  letter-spaced, a hairline rule, a chevron — one vocabulary across the rail
  and the home pane, and the rows become the primary items, which is what you
  click. Known cost, kept on purpose: caps and tracking cost long kebab-case
  names width and case. Sessions are two-tone (open at full strength, history a
  step back) with badges faded until open or hovered; a resting fill on open
  rows was tried and removed — in dark mode it read as selection. The dot that
  pulses is the one asking for you (needs attention), never running.
- **The rail's actions are title-bar items, and the sidebar toggle is ours.**
  Open-folder, search and the toggle sit as one `ToolbarItem` at the trailing
  edge of the sidebar's section, opted out of macOS 26's shared glass capsule:
  AppKit only forms the capsule once the items have slid into the bare band on
  collapse, and forming it compacts their spacing in one unanimated step. The
  system toggle cannot opt out, so it is removed (`.toolbar(removing:)`) and
  replaced by a button with the same glyph and ⌘B's action. Consequence: the
  title-bar tab strip measures the items parked beside the traffic lights
  instead of budgeting a fixed inset for one toggle. Search unfolds from the
  magnifier and folds when empty and unfocused; a permanent field was the
  strongest element at the top and its removal was asked for.
- **Colour tokens adapt, including the colour-mark wash.** A mark's wash over
  a panel row is a `Palette` token with light and dark alphas, because a fixed
  alpha of a saturated colour is a strong pastel on white next to the grey
  selection and a faint band on the dark panel. The sidebar row keeps a 3pt
  capsule as its density-appropriate rendering.

Verification changed with it. Snapshots come from the in-process hook; the same
gate installs `USR2` (toggle sidebar), `INFO` (fold the first project),
`TEMPLE_SNAPSHOT_PRESENT` (open a panel through its real toggle) and
`TEMPLE_SNAPSHOT_APPEARANCE` (force a theme through `AppModel.effectiveTheme`,
never the persisted setting), because two of the day's bugs — rows drawn over
the title bar, a fill that read as selection only in dark mode — were invisible
to code review and to a light-mode, one-tab snapshot.

## ADR-019 — The sidebar is not spring-loaded
**Date:** 2026-09-24 · **Status:** Accepted

Reported as the collapsed sidebar opening by itself, at random, while working.
The one clue that survived was a screenshot: the sidebar fully open while the
rail's title-bar buttons still sat beside the traffic lights, where they belong
only when it is collapsed — an open the toolbar had not been told about.

`NavigationSplitView` builds the sidebar as an `NSSplitViewItem` with sidebar
behavior, and AppKit ships those spring-loaded (`NSSplitViewItem.h`: the item
"can be temporarily uncollapsed during a drag by hovering or deep clicking on
its neighboring divider"). Measured in a scratch app and pinned by a test: the
SwiftUI item has `behavior == .sidebar`, `isSpringLoaded == true`. So a drag —
a file into the terminal, a chip, a row — that hovers the left edge expands
the sidebar through spring-loading. Inference from the screenshot, not
instrumented: that path leaves the item's collapsed flag and the toolbar alone,
and never writes `sidebarVisibility` — which is why the persisted state still
said hidden, why the didSet trace behind ADR-015's follow-up (which found only
the relaunch) saw nothing, and why the next ⌘B visibly does nothing (it assigns
shown to a sidebar the model already believes is hidden).

Ruled out on the way, so nobody re-walks them: dragging the collapsed divider
(hit-testing at the edge lands on the detail pane; a simulated drag leaves it
collapsed), Ghostty keybinds (Temple loads only its own generated config), a
stray ⌘B (one toggle, no hotkey tool or script sends it), and relaunch
(persistence was already installed). Not covered by this flag, and not seen:
AppKit's own size-driven collapse/expand and the full-screen overlay sidebar.

**Decision:** clear `isSpringLoaded` on the sidebar item. SwiftUI's
`.springLoadingBehavior(.disabled)` was measured first, on the split view and
on the sidebar column: neither reaches the item, the flag stays on. So
`SidebarSpringLoadingDisabler` reaches the `NSSplitViewController` through the
split view's delegate, from a background view of the split view (the sidebar
column may not be loaded while collapsed; the split view always is). It
re-applies rather than latches — on `viewDidMoveToWindow`, on layout, on every
SwiftUI update, and on `NSSplitView.didResizeSubviewsNotification` for its
window — because SwiftUI can rebuild the controller (a detail-pane layout
change rewraps the split view; see AGENTS.md) and a rebuilt item is
spring-loaded again. The split view is cached weakly, so a re-apply is a
delegate cast and a short loop; the window is walked only when the cache is
stale. The tests pin the premise, the fix through the static walk and through
the mounted representable, and the re-apply and its teardown; the walk reports
how many items it changed so a version that misses the split view fails
instead of passing quietly.

Cost accepted: a drag can no longer reveal the hidden sidebar to drop on it.
Nothing in Temple accepts a drop there from outside the sidebar, and the
sidebar's own reorder drags start from rows that are visible.

## ADR-020 — Spawned shells identify as Temple
**Date:** 2026-09-24 · **Status:** Accepted

An agent running in a Temple tab read `TERM_PROGRAM=ghostty` and told Sri to
grant Full Disk Access to Ghostty. The grant belonged to Temple: the process
tree was Temple → login → claude → zsh. Nothing was inherited — Temple is
launched by launchd — libghostty itself sets `TERM_PROGRAM` and
`TERM_PROGRAM_VERSION` for every PTY it spawns.

**Decision:** Temple overrides both, in one place, for every spawn.
`TerminalIdentity` supplies `TERM_PROGRAM=Temple` and the bundle's marketing
version (`0.0.0` for a bare SwiftPM binary, matching the app build script's
fallback), and `OpenSessionsModel.ensureSurface` merges it into the command's
environment with the command's own values winning. libghostty applies the
surface config's environment after its defaults — the block is commented
"override any others" — which is what makes a config-level override enough.

Deliberately not done: clearing `GHOSTTY_*`. `GHOSTTY_RESOURCES_DIR` is where
the shell integration scripts live (and `TERMINFO`, set beside it, is what
resolves `xterm-ghostty`); `GHOSTTY_BIN_DIR` feeds the PATH and helper
integration. Removing them breaks cursor, title and path features in every
tab. Nothing in the shell integration or the config tests for the value
`ghostty`; the one check in `Config.zig` asks only whether `TERM_PROGRAM` is
non-empty. Foreign identity variables (`ITERM_*`, `TERM_SESSION_ID`) only
appear when Temple is started from another terminal, and the surface config
can add variables but never remove one — if that case ever matters, the place
is an `unsetenv` at app startup, since libghostty copies Temple's own process
environment.

## ADR-021 — A freed surface does not hand its messages to its successor
**Date:** 2026-09-24 · **Status:** Accepted

Live terminal titles occasionally appeared on the wrong tab, across projects
and within one. Temple's attribution was checked and correct; the cross was
at runtime. Root cause, confirmed in the vendored libghostty and unchanged on
upstream main as of today: a surface's queued messages (`set_title` is a
256-byte copy) are tagged with the raw surface pointer, and the app-thread
drain validates them by pointer equality against the live surface list.
Surface A queues a title; A is freed before the drain; B is allocated at A's
address; the drain accepts A's message for B. Upstream has since added a
64-bit `Surface.id`, but the message and its validation still use the pointer,
so there was no fix to pull.

The sequence that produced it here ran entirely inside one tick: libghostty's
child-exited callback → the tab's `.exited` → the tab is removed → its surface
freed by ARC → the neighbour is selected → a new surface spawned, all before
the drain reached A's message.

**Decision:** Temple orders frees, drains and creations in `GhosttyApp`, and
tabs release their surface explicitly. Three rules, and all three are needed.

- **Never free inside a drain.** A release requested while the mailbox is
  draining is held until `ghostty_app_tick` returns. While A is alive its
  address cannot be reused, so nothing spawned by the drain's callbacks can
  inherit it.
- **Drain after every free, before returning.** Once `ghostty_surface_free`
  returns, A's IO, renderer and search threads are joined and can queue
  nothing more; the drain then finds A gone from the live list and drops
  what was left. The drain's own callbacks may release more; each round
  frees before it drains again.
- **Create nothing while a drain is on the stack.** The first two rules are
  not enough on their own: a drain that pops another tab's child-exited
  message closes that tab and spawns its neighbour from inside the drain,
  and that spawn could take A's freed address before A's leftovers were
  popped. So `GhosttySurfaceView.startSurface` goes through
  `GhosttyApp.spawn`, which runs the creation at once normally and, from
  inside a drain, only after every release the drain triggered has been
  freed and drained. A `ghostty_surface_new` that returns nil is still
  thrown to the caller when creation ran at once; deferred, there is no
  caller left (it was told "running", as it always was — the pid was
  never real), so the failure is reported through the child-exited path and
  the tab keeps its terminal with the launch-failure header, the way any
  early death does.

Two lifetime consequences of freeing early, both found in review:

- libghostty calls back into the view through the surface's `userdata`
  (close-surface, clipboard) until the surface is gone, not through Temple's
  registry. A held release retains its owning view until the free.
- libghostty installs its render layer as the view's layer, with a display
  callback holding a raw pointer to the renderer. SwiftUI can keep the view
  in the tree for a render pass after the tab is gone, so `closeSurface`
  swaps in a plain layer before the free. That removes the view-tree
  display path; the raw callback inside the detached layer is not cleared
  (only libghostty could), and no other path that would invoke it has been
  identified.

`removeTab` calls `TerminalSurface.release()`, so teardown happens at a known
point on the main actor; `GhosttySurfaceView.deinit` still frees as a
fallback but cannot drain and is documented as still carrying the race.
`closeSurface` now unregisters on every path, closing the older
deinit/unregister asymmetry. Ticks are non-re-entrant (`tick()` ignores a
nested call): a wakeup landing mid-drain is not lost, its `wakeup_cb` has
already queued the next tick on the main queue.

Not covered, and documented rather than claimed: libghostty's drain stops
early on an error or a quit message, so leftovers can survive one drain and
be delivered by the next; a surface freed through `deinit` rather than
`release()` (model destruction, never a continuing session) keeps the race.
The categorical fix is in the library — validate queued messages by a
monotonic surface id rather than the address, which upstream's `Surface.id`
now makes a small patch — and is the next step if these rules prove fragile.
It was not taken now because the vendored tree is untracked and rebuilt by
`Scripts/build-ghostty.sh`, so it needs patch plumbing and a toolchain this
change did not want to add.

Review ledger for this change (gpt-6-astra): round 1 found three defects in
the release path — the held release did not retain the view, the drain's
callbacks could spawn at the freed address, and the render layer outlived
the renderer — all in `GhosttyApp.release`/`closeSurface`. Each is a rule or
consequence above; the tests pin the ordering of free, drain and spawn and
the owner's lifetime through the runtime's injectable seams.

## ADR-022 — A dead usage meter says why, and never prompts on its own
**Date:** 2026-09-24 · **Status:** Accepted

A Claude meter stuck on "Couldn't refresh" for days on one machine, with the
refresh control doing nothing, while `ccmeter` — the tool the reader was
ported from — read the same Keychain and the same endpoint fine. Nothing
Temple recorded could say which failure it was: the reader collapsed every
non-200 into one outcome, which Keychain item it chose and whether that
token was past its expiry went unrecorded, and the credential lookup ran
`/usr/bin/security` as a child process — whose Keychain prompts are
attributed to `security`, so "Always Allow" never stuck to Temple, and
which, blocked on a prompt nobody answered, would have blocked the whole
refresh with nothing logged. A read-only look at the stuck instance found
no such child, no pending prompt, no thread parked in the usage path, and a
freshly rotated token; the best remaining explanation is the old breaker,
tripped by one failed read, with the refresh click dropped by its
five-second floor — unproven, because nothing was persisted. Both of those
are changed below, and the file exists so the next time is not a guess.

**Decisions.**

- **The Keychain is read in-process** with the Security framework:
  attributes of every generic password are listed (no secret, no prompt),
  the Claude Code service variants are read newest-modified first, the first
  one carrying a token wins, and the credentials file is the fallback. Two
  deliberate differences from ccmeter, which reads every variant and keeps
  the latest expiry: the walk stops at the first token, because each read
  can be its own prompt and the token-less stubs Claude Code leaves behind
  are long-lived (2026-10-02: two July stubs ahead of the live item meant
  three dialogs per click; the user approved the two that held nothing and
  refused the third); and an item that needs a prompt stops the walk and
  the fallback, because older items and the file may both hold credentials
  the CLI no longer refreshes, and after a Deny the next read would raise a
  second dialog behind the refused one. No child process, so nothing to time out,
  signal or reap. The lookup runs on one serial queue, and the interaction
  switch is saved and put back rather than assumed.
- **Unattended polls never prompt.** `SecKeychainSetUserInteractionAllowed`
  is switched off around every lookup except the one the refresh control
  starts. It has been deprecated since macOS 10.10 and is still the only
  switch that governs login-keychain items — the per-query `kSecUseAuthenticationUI`
  covers the data-protection keychain alone (SecItem.h says so). It is
  process-wide; one lookup runs at a time, its previous value is read and
  put back, and an unattended lookup that cannot establish "no prompts" —
  the switch cannot be set, or its previous value cannot be read — does not
  read at all and reports the permission state instead. An item Temple may
  not read fails with `errSecInteractionNotAllowed`,
  which is a new outcome, `needsPermission`: it trips the same breaker as
  no credentials, and the card says "Temple needs permission to read the
  Claude Code sign-in. Refresh to allow." The refresh control is the one
  place a prompt may appear, attributed to Temple — one prompt per item that
  needs it — where "Always Allow" makes every later poll silent, and it
  bypasses the click floor so a click seconds after opening the card still
  asks. Any answer from the endpoint, a 401 included, clears the permission
  state: the token was read, whatever it was worth. Consequence on first
  launch after this change: no Claude number until that click, because
  Temple itself was never in the items' access lists; the card, reached
  through the Codex figure or View → Refresh Usage, carries the line.
- **The footer never alarms.** It shows numbers or nothing: the footer is
  glanced at all day, a stale number is easy to ignore and a colored symbol
  is not, and pulling attention to something the user may not be able to
  fix is the worst trade the sidebar can make. Explanations live in the
  card, opened on purpose, and the record lives in a file. Because a meter
  that has never shown a number has no footer to click, the View menu
  carries "Refresh Usage", the same interactive refresh as the card's
  control — the route to the Keychain prompt for a Claude-only user.
- **A log file, not just the unified log.** `UsageLog` writes every lookup
  and every fetch outcome — successes included, as one line of figures —
  timestamped, to `<state dir>/logs/usage.log` (trimmed to its newer half
  past 512 KB) as well as to the unified log. Only the app turns the file
  on, at launch; the test suite drives the same model and must not write
  one. A file that cannot be written is reported once through the unified
  log rather than failing silently.
  Info-level unified-log lines are gone within hours and the persisted ones
  take a predicate to find; "it happened last week on my other Mac" needs a
  file a person can open and hand over. Never the token, never the Keychain
  account. Under the state directory, so a demo run writes its own.
- **The HTTP status rides in the reader's outcome**, and the model's
  per-outcome log line prints it; a 401 is its own outcome. The model keeps
  polling on a 401 (a new sign-in lands in the Keychain without any action
  in Temple) but the card says "Sign-in rejected. Run claude auth login." at
  once — a refused token is definitive, not a hiccup.
- **The reader logs its credential choice**: which item, how many were
  enumerated, how many newer ones held no token, which item needed a prompt,
  and the token's expiry relative to now (Claude Code writes epoch milliseconds; seconds are
  read as such). The service name is public — a fixed label plus an opaque
  suffix — the account is not. Never the token.
- **Transitions at notice, polls at info** in the unified log — notice is
  the level it keeps on disk — and everything in the file.

Not changed: which credential wins. The reader takes the latest `expiresAt`,
so "skip expired items" would be a no-op — if the winner is expired, every
item is (assuming one unit; Claude Code has only ever written milliseconds).

Reviewed by gpt-6-astra over nine rounds and then, as one diff, by Claude
Fable. The mechanism changed twice on the way — a subprocess runner with
deadlines and signals, then the framework — because findings kept landing in
the same function, which is the signal that the mechanism, not the patch,
is wrong (`dotfiles/docs/review-escalation.md`).

## ADR-023 — Temple browses its own sessions by default
**Date:** 2026-09-25 · **Status:** Accepted; the *All on disk* setting is superseded by ADR-027

ADR-007 built the sidebar from everything the CLIs write to disk. On a machine
that runs agents from other terminals, scripts and editors, that is most of
the rail: 1,976 sessions in 42 projects on Sri's, most of them work that
happened elsewhere and was browsed, never opened.

- **A Temple session is one with a row in `session_state`.** Temple writes a
  row the first time it touches a session: starts it, resumes or restores it
  in a tab, or pins, renames, colors or archives it. That is the whole rule —
  no flag beside the row saying "but was it really Temple's". A project is
  shown when it holds a Temple session. Membership follows the row, never
  the attempt: if the join's write fails, the session stays out and the
  action that asked for it does nothing; whatever touches it next joins it.
  A failed write is not retried, like every other write in the overlay — a
  retry ledger was tried and grew a new edge case each review round, for
  local SQLite writes that fail essentially never. Failure may lose a record;
  it never shows the wrong sessions.
- **Every row records how it joined, once.** `joined_via` is `created`
  (Temple started it: a minted Claude id, or the Codex id adopted for a
  session it launched), `opened` (an existing session first resumed here) or
  `imported` (brought in without running it — acted on while browsing all
  sessions). `joined_at` is when. The first join is the one kept (`ON
  CONFLICT DO NOTHING`). Rows from before this ADR stay `NULL`: nothing Temple
  kept says whether it started those or resumed them, and a later open does
  not get to claim them. It never decides visibility; it is there because it
  can never be reconstructed later.
- **How a session joined is not where it came from.** Lineage — continued or
  forked from another session — is a separate fact and gets its own columns
  or table (`parent_id`, `relation`) when it lands, never a `JoinedVia` value.
  The case that forces the split: `←` in a Temple tab continues the session
  under a new id *and* that new id was created in Temple's tab — both true at
  once. And the link on disk runs parent → child, so the row that changes when
  a session is continued is the parent's ("superseded; show my child"); the
  sidebar shows the tip of a continued chain.
- **Built to grow in one place.** A continued or forked session, a background
  agent's session, and an explicit "Import" / "Open in Temple" on a session
  from elsewhere all become Temple's through the same `join`, not a new flag,
  and none of them may change the visibility rule above. The on-disk hooks
  each needs are in SESSION-FORMATS.md; the load-bearing ones:
  - **Claude `←` / `/bg`** forks the conversation to a **new id** run by a
    background worker. The link runs parent → child only: the old transcript
    ends with `{"type":"continued-in","continuedInSessionId":…}`. Until this is
    followed, the tab and its `open_tabs` row keep pointing at the frozen
    parent, and a relaunch resumes that copy rather than the live agent.
  - **A live Claude background session** opens in a tab with `claude attach
    <short-id>`, which keeps the id; `--resume` would start a copy.
  - **Which session a tab's process is on now** is in
    `~/.claude/sessions/<pid>.json` — the way to rebind a tab after `←`.
  - **Codex** records lineage itself: `forked_from_id`, and
    `source.subagent.thread_spawn.parent_thread_id` (also
    `thread_spawn_edges` in its `state_5.sqlite`). Background threads on its
    daemon keep their id.
  Subagents are not sessions for either CLI (ADR-024) and never join.
- **Outside sessions are nowhere, not demoted.** The scope is a stage between
  the noise filter and the archive mask (`AppModel.scopedProjects`), so the
  sidebar, `⌘K`, `⌘Y`, the launcher, the `⌘N` picker and the `⌘⇧Y` archive all
  agree. Archiving a whole project writes a project row, not one per session,
  so it does not import the project's sessions.
- **"All on disk" writes nothing.** Settings ▸ Sessions ▸ Show: *Temple
  sessions* (the shipped default) / *All on disk*. The full index already lives
  in memory (and the launch cache file); switching scope only changes which of
  it is listed, so toggling the setting cannot bloat the table however many
  sessions are on disk. Only acting on a session imports it. Like every
  setting, only the user's choice is persisted (`temple.settings.sessionScope`).
- **Upgrading shows only what Temple already has a row for.** No migration
  guesses at the past (ADR-009's rule; `recordOpened` was never called, so
  `last_opened_at` holds nothing). A session has a row from before only if it
  was pinned, renamed, colored, archived, or retitled itself in a Temple tab;
  open tabs join when they are restored. On Sri's machine that is 180 sessions
  in 8 projects. A session Temple started that left none of those behind is
  not shown until it is opened again — and then it joins as `opened`, not
  `created`. That is the rule working, not data lost.
- **`make demo` imports its seeded sessions** with `templectl --import-all`,
  which refuses unless `TEMPLE_STATE_DIR` names a directory other than the
  real one (an empty value, or the real path spelled differently, is refused):
  a row for every session on the real disk would erase the line the sidebar
  draws, and could not be told apart from the rows the user made.

## ADR-024 — Subagent transcripts are not sessions
**Date:** 2026-09-25 · **Status:** Accepted

Both CLIs keep a transcript for every subagent, and neither is a session a
person opens: it runs inside its parent, for its parent, and ends with it.

- **Claude** files them under `<session>/subagents/agent-<id>.jsonl`, below the
  level the index reads. Already excluded, now on purpose.
- **Codex** writes each as a top-level rollout with
  `source.subagent.thread_spawn.parent_thread_id`. `CodexSessionStore` now skips
  those (`isSubagentThread`). It also reads the thread's id from `payload.id`,
  not `payload.session_id`: `session_id` is the *root* thread's, so for a
  subagent it is the parent's, and reading it first filed each of the 42
  subagent rollouts on Sri's machine as a second copy of its parent — the
  duplicate ids `AppModel` had been deduping in the palettes, and that the
  sidebar did not. Resume, reveal-in-Finder and titles could each land on the
  subagent's file instead of the parent's.

Showing subagents under their parent is a possible later feature; if it comes,
they are rows *of* a session, never sessions of their own.

## ADR-025 — A failed probe is retried, and says why it failed
**Date:** 2026-09-27 · **Status:** Accepted

Temple 0.3.0, installed through Homebrew at 22:44, launched a June 2025 npm
Claude Code for every new session the next morning ("unknown option
--session-id"), while six sessions restored at launch ran the current
2.1.283. Settings showed why: "Also found ~/.local/bin/claude — can't be
launched." The system log around that second, as observed: at 22:44:25
Apple's system policy daemon logged that it could not apply a provenance
sandbox to a child of Temple; at 22:44:26 syspolicyd logged a Gatekeeper
scan result for com.anthropic.claude-code and the creation of its provenance
record. The likely explanation — not established, since the probe threw the
error away — is that the first exec of a freshly downloaded binary by a
freshly installed app failed while macOS evaluated it. What is established:
the probe recorded the failure without the reason, detection ran once, and
the verdict stood until opening Settings happened to re-run it. Both binaries
probed fine the next morning.

**Decisions.**

- **The launch error is kept.** `CommandCapture.launch` throws the OS error;
  the probe's verdict reads "can't be launched: <reason>", in Settings and in
  the log. "Can't be launched" alone read as a broken install and sent the
  first look past the real cause.
- **A flawed verdict is retried.** When something on the PATH was skipped
  ahead of what was chosen, or installs exist and none ran, `ToolchainModel`
  detects again — successive waits of 10, 30 and 60 seconds after each
  detection completes — then stops; a user-initiated detection restarts the
  schedule. A clean verdict is never retried, and a failed install *behind*
  a healthy winner does not count as flawed: it cannot change what launches.
  A permanently broken earlier install costs three extra detections per
  launch, which is accepted. The schedule covers the observed gap (the log
  events above are two seconds apart) without turning detection into a poll.
- **The automatic resolution is logged** at notice level — for each agent
  with any install found, the chosen path and version (or that nothing runs)
  and each skipped install with its reason — so "why did it launch that" is
  answerable from `log show` days later. Override checks are shown in
  Settings and not logged.

Not changed: which install wins (PATH order, first that runs), and that a
user override is taken as-is.


## ADR-026 — Upstream Ghostty fixes are carried as patches until a release has them
**Date:** 2026-10-01 · **Status:** Accepted

Temple 0.3.x, nine days up with 37 tabs open: 25–55% CPU in Temple itself.
A sample put every background tab's renderer thread to work. Only the active
tab's view is in the window, but nothing told libghostty, which assumes a
surface is visible and focused; the host now sends occlusion (commit
35d3a88). That stops drawing, not the cost: stock v1.3.1 still rebuilds a
hidden surface's frame (shaping, link matching) on every output, and that is
where the CPU went. Upstream fixed exactly this on 2026-05-21 (`14d9e600ac`,
"renderer: skip updateFrame when surface is not visible"), after v1.3.1, and
no release has shipped since. Measured with 21 surfaces redrawing 4×/s, one
visible, occlusion on in both: ~39% of a core stock, ~5% patched; a tab
hidden for 5s while its output changed showed current output 300ms after
being shown again.

**Decisions.**

- **Carry the fix as a patch on the pinned tag**, not a bump to ghostty
  `main`. `main` has moved to Zig 0.16 and much else; the fix is 14 lines
  that apply cleanly to v1.3.1. `Patches/ghostty/` holds upstream commits
  verbatim, and `build-ghostty.sh` applies them (BUILDING-GHOSTTY.md).
- **Only upstream commits, as temporary backports.** This narrows ADR-003's
  "a library, not a fork" rather than giving it up: every patch is code
  Ghostty has already merged, and a change upstream hasn't taken is not a
  patch here. Upstream merging it is not proof it works on our older base;
  Temple checks each one on the pinned tag (BUILDING-GHOSTTY.md).
- **Patches expire.** A bump drops every patch the new tag contains; the
  build stops on one that neither applies nor reverse-applies.
- **A stale artifact is a build error.** `Vendor/` is git-ignored and outlives
  `make clean`, so a checkout gaining a patch would otherwise keep linking the
  old xcframework and ship without it. The artifact carries a stamp of what it
  was built from, written only after the build has checked its source is the
  tag plus the series and nothing else; the app build and `make build` refuse
  a mismatch. The build script itself is deliberately not in the stamp (a
  comment edit would force a rebuild); if a build-flag change must invalidate
  artifacts, add an explicit recipe revision to the stamp then.

Accepted side effects, all shared with upstream `main` and bounded: on
showing a tab, one frame can come from before it was hidden (Core Animation
can redraw the layer before the renderer catches up), search highlights can
sit at old positions until the next search refresh, and a tab shown in the
middle of a synchronized-output frame keeps its hidden-time cells until that
frame ends.

Not taken yet: upstream `c4e16970a8` (2026-08-25), which frees a hidden
surface's GPU memory (upstream measured 385 → 18 MiB at 1 visible + 20
hidden tabs). It is a larger change across four files; it goes through the
same door if it applies and measures.

**Amended 2026-12-04: a Mac installs the engine CI built.** No Mac can build
the engine any more (zig 0.15 cannot link against a macOS 26+ SDK,
BUILDING-GHOSTTY.md gotcha 1), so a new patch could only be built by the
release workflow, whose engine stayed in its cache. Every run now uploads
that engine as an artifact named for the stamp's digest, and
`Scripts/fetch-engine.sh` installs the newest one from `main` whose name
matches, after checking the stamp inside it. The stamp is still the only
thing that vouches for an engine, wherever it was built. Installing Xcode
16.4 for its SDK was the other option; it is a 3 GB download per Mac and
breaks again when the image that has it retires, where the workflow is
pinned in one place.

**Amended 2026-12-04: the series is empty and a Mac builds again.** Ghostty
v1.4.0 carries `14d9e600ac` and the GPU release (`releaseGpuResources`) left
out above, and its Zig 0.17 links against the current SDK, so patch 0001,
the SDK and libtool shims and the `macos-15` engine job are gone (ADR-051).
The patch mechanism and the stamp stay for the next backport;
`fetch-engine.sh` stays as the fast path.

**Amended 2026-12-05: one patch of Temple's own.** The owner approved one
exception to "only upstream commits": forwarding program status (OSC 7501)
to the apprt, which upstream hasn't done (ADR-052). It is held to the same
rules otherwise: applied by the same script, in the stamp, checked on every
bump, and dropped once upstream does the same.

## ADR-027 — Temple indexes only its own sessions, and hears about them through FSEvents
**Date:** 2026-10-02 · **Status:** Accepted; the launch cache and per-write parsing are superseded by ADR-029

Temple 0.3.3 after two hours: 5,220 open files, 4,106 of them session logs, one
`O_EVTONLY` watch per `.jsonl` on disk (Claude 1,354 with subagents, Codex
2,751), and the session-watcher thread at two thirds of the app's CPU. Every
reload, at most every 0.4s while anything wrote, re-read the size and date of
all ~4,100 logs and re-walked both trees; the event said which agent changed,
never which file. All of it fed a sidebar that, since ADR-023, shows the 337
sessions in `session_state`. The whole disk was also parsed at launch and kept
in memory, and a 2.2 MB `index-cache.json` was rewritten every five seconds.

**Decisions.**

- **"All on disk" goes.** Every surface lists Temple sessions only. Outside
  sessions are read in one place, on demand: `SessionCatalog`, used today by
  `templectl` and built for the History tab, which is how an outside session
  is imported. The setting's removal does not ship in a release before that
  tab does: without it, someone who browsed All on disk would lose those
  sessions with no way to bring one in. Nothing outside Temple is watched.
- **The live index holds members, nothing else.** Members are the
  `session_state` rows, any `joined_via` including the legacy NULL ones, plus
  runtime joins. AppModel's membership filter stays as a guard.
- **Where a member's log is: a hint, then a map.** `session_state` gains
  nullable `agent` and `transcript_path` (migration `v9-session-transcript`),
  written when a session joins with a known file and after a legacy row first
  resolves. A hint is validated by parsing; it never decides membership. Rows
  without one fall back to a filename map built at launch from the real
  directories (Claude's cwd encoding is lossy and is never reconstructed;
  Codex filenames give the thread id, including the `thread/revert` form, see
  SESSION-FORMATS). A member found by neither is absent, rechecked when a file
  with its id appears. There is no search of file contents for it: a first
  version read every rollout's header to find rows whose filename id might
  differ from the id inside, and it cost launch time, then steady CPU on every
  outside write, while finding nothing. On the real stores, 0 of 2,761
  rollouts had such a mismatch and 0 of the 173 unresolved rows were in any
  file; they were deleted logs. Sessions joined from now on carry a path hint,
  which covers a renamed file.
- **One FSEvents stream replaces the watches.** File events over both roots,
  started before the launch listing (Apple's required order) with events
  buffered and reconciled after. An event means "reconcile this path": flags
  are tested as bits, current existence decides. Paths are mapped through the
  resolved roots (`/tmp`, `/var`, symlinks). Under `~/.codex`, anything that is
  not a rollout or one of the two title files is dropped before any stat. A
  member's write reparses that file; a non-member's costs nothing. Folder
  moves, `MustScanSubDirs`, dropped events and a changed or missing root each
  have a reconcile rule.
- **Each member has a resolution state:** resolving, awaiting creation (a
  Claude session Temple just launched), loaded, confirmed absent, unreadable.
  Only a finished resolution establishes absence. "Awaiting creation" exists
  only for a join made in this launch for a file not written yet; a restored
  row whose log is gone (Claude prunes old transcripts) is absent, so a failed
  resume still says why. A deleted log never removes membership. Every
  committed join goes through one path that loads the session at once (an
  import has no file activity to wait for). Joins committed by another process
  (`templectl --import-all`) are seen at the next launch.
- **Codex adoption is registered before the process spawns,** sweeps only
  rollouts whose time falls in its ±5s window, and is decided when that window
  closes, over every candidate seen: one candidate per request, ambiguity
  refused. A rollout whose header can't be read yet blocks the decision rather
  than counting as "not a candidate". Adopting at the first unique match was
  tried and dropped: a second session started in the same folder moments
  later could then no longer prevent a wrong match, and a wrong match is saved
  as the id the tab resumes. The cost is a tab without its id for ~5 s.
  Candidates never reach the index.
- **The launch cache holds members** (schema 3, filtered by membership on
  load), and AppModel compares index content, so a title-only change reaches
  the UI.

**Measured** with `templectl --watch` on APFS clones of the real stores (337
members, 164 with a log on disk; 1,355 Claude and 2,761 Codex logs), one member
written 4×/s and one outside Codex log 2×/s, over 60s:

| | before | after |
|---|---|---|
| CPU | 50–53% of a core | 2.8% |
| open files | 5,081 | 47 |
| first index | 9.0–9.2 s | 1.5 s cold, 1.3 s warm |
| memory | 326–505 MB | 36–38 MB |

80 writes to the outside log produced no index publication.

Launch still lists file names across the whole disk; everything after that
scales with the sessions Temple manages. Not changed: the usage meter's own
scan of recent Codex logs, and continuation following (`←` / `/bg`, ADR-023),
which is still to be built; the event classifier is where it lands.

## ADR-028 — History is a tab over the whole disk, and the one way in
**Date:** 2026-10-02 · **Status:** Accepted; Temple's rows no longer take a live-index copy (ADR-029); scopes All / In Temple / Archived / Not in Temple, In Temple excluding archived rows (ADR-031); ⌘Y no longer goes back when pressed on History (amended 2026-10-06, below)

With *All on disk* gone (ADR-027), sessions run elsewhere are on no surface,
and ADR-023's "imported" join had no way to happen. The ⌘Y overlay also read
as a search box over Temple's own sessions, not as history.

**Decisions.**

- **History is a tab**, a singleton beside Settings: ⌘Y opens or focuses it,
  ⌘Y on it goes back to the previous tab and leaves it open (*superseded
  2026-10-06: ⌘Y on History stays; see the amendment below*). The overlay is
  gone. It lists **every session on disk**, newest first in day groups, one
  line each; Temple's own rows at full strength with the gate mark, the rest a
  step quieter with **Import**, archived ones tagged. Search and the All / In
  Temple / Not in Temple, agent and project filters narrow the page in place.
  Noise stays hidden.
- **It reads the disk when shown and on ⌘R, never watches it.** Through
  `SessionCatalog.stream`, newest first, cancelled when the tab goes. Temple's
  own rows take the live index's copy. Watching the whole disk is exactly
  what ADR-027 removed; a page you look at for a minute does not need it.
- **Import is explicit and confirmed.** A row's Import, ⌘I or the selection
  bar asks first ("Nothing runs until you open one, and the session files on
  disk are not changed"), then joins as `imported` through the same committed
  join path as every other join, so the session loads at once. Opening an
  outside row (Return) joins it as `opened`, as anywhere else.
- **Import can be undone, narrowly.** `TempleDB.leave` deletes a row only while
  it still says nothing but "imported": not pinned, named, colored, retitled,
  archived, opened since, or in a restorable tab. It is the only write that
  removes membership; a committed leave tells the engine, which drops the
  session. ADR-023's "first join is kept" is untouched: an undone row was
  never kept.
- **⌘K stays the quick switcher over Temple's sessions.** When it finds
  nothing it offers "Search history for …", which opens the tab searching.
  (Since 2026-10-05 that row ends every typed query, not only one that finds
  nothing: archived sessions are not in ⌘K, and a query that matched a live
  one had no way on to the archived one in History.)

**Amended 2026-10-06: a command that names a place goes there.** ⌘Y going
back when pressed on History was the overlay's toggle carried over into a
tab, and it read as a bug: View ▸ Session History, chosen while History was
on screen, took you somewhere else, or to the launcher with no other tab
open. ⌘Y (View ▸ Session History, the launcher's Session history) and ⌘⇧Y
(View ▸ Archived Sessions) now only ever open or focus History; repeating
one changes nothing, except that ⌘⇧Y switches History to the Archived scope
when another scope is showing. Over a floating panel, either one puts the
panel away and stays. ⌃⇥, or Esc once History's search and selection are
clear, is the way back. Panels keep their toggles (⌘K, ⌘/ and the ⌘N
picker close on their own key); tab destinations (⌘, Settings, ⌘⇧H Home,
History) never navigate away on a repeat.

---

## ADR-029 — The row is the session; the transcript is enrichment
**Date:** 2026-10-03 · **Status:** Accepted; amends ADR-007, ADR-009, ADR-011, ADR-027, ADR-028; "the rest are kept" is amended by ADR-030; "What remote needs" is amended by ADR-036 (no v13-project-host; a restored chip's host is its row's; a host's project archive and order persist in the remote store)

Temple began as a browser over the CLIs' stores (ADR-007), so a sidebar row
was a parsed transcript. ADR-023 made membership Temple's own record and
ADR-027 parsed members only, but a row was still assembled from the file and
merely let through by its `session_state` row: a member whose transcript could
not be read had no row at all (ADR-027 counted 173 of 337 members without a
log on disk). The plumbing outlived the premise, and it tied every surface to
files on this Mac, which a session on another machine will never have.

**Decisions.**

- **The `session_state` row is the session.** `v10-session-core` adds `host`,
  `directory` (with `directory_source`), `title` and `last_active_at`. Temple
  writes them: the agent's terminal title becomes the title; spawn, retitle,
  input, exit and close are activity (in memory at once, on disk at most every
  30 s per session, never backwards, and quitting is not activity); a
  successful spawn in an existing directory records that directory as
  `tab`-sourced, replacing whatever was there. Copying a row into a restored
  chip writes nothing; a chip joins and records the open when it spawns.
  Where the row lacks the agent or directory (every legacy row, on the first
  launch), the chip's own saved tab facts stand in, so the spawn is a real
  launch that records its folder; a chip neither can place says so on screen,
  and a restored active one opens as soon as its row learns a folder. Every surface renders rows grouped by
  `ProjectKey(host, directory)`, and opening resumes from the row's agent,
  directory and id without waiting for a file.
- **The transcript is enrichment, and parsers never invent.** A parser returns
  nil for what a file does not state; "(untitled)", "(no prompt)", "(unknown)"
  and Claude's lossy directory decode are display hints, never stored. A row's
  NULL field is filled once from a transcript's facts (cwd, mtime, and one
  title chain, `TranscriptSummary.titleFact`: Claude's recorded summary,
  Codex's shared title, the first prompt, the history prompt — the same chain
  History and templectl show before any hint), with the fill checked against the
  row's host inside the write; a filled field is never overwritten by a file.
- **The engine verifies, then enriches, then stats — and never writes.**
  `SessionEngine` is an actor, one per host, that owns the whole per-member
  machine: locate, verify identity, parse only while the row still lacks a
  field (backing off 1 s → 60 s), and decide the verdict. `mismatch` and
  `unreadable` never become `absent`; only a completed enumeration of every
  eligible agent proves absence. It reads the database (membership and the
  fields each row still wants) but writes nothing: it publishes, in every
  snapshot, the facts it currently stands behind for each member, authorized
  by `(run epoch, operation revision, incarnation)`. The app applies them on
  the main actor through `FactPersister`, whose SQL carries
  `WHERE id = ? AND host = ? AND incarnation = ?`, so a leave and rejoin
  between publish and write cannot let stale facts land. Facts are revoked —
  dropped from the next snapshot, and any pending retry with them — on every
  invalidation: a transcript change to a member that still wants a field, a
  coverage reset or reconnect, a shared-facts change, an explicit open, a new
  candidate, a membership change. A member whose row is complete holds no
  facts, and an append to its file is a stat that publishes nothing; it is
  re-verified only on a new file identity, a shrink, a same-size rewrite or a
  new locator (accepted: a file rewritten in place to another session and
  grown on the same inode stays loaded until one of those happens).
  `index-cache.json` is gone (removed once, so an older build installed
  alongside keeps its own): SQLite is the fast launch path, and the sidebar
  draws from it before the engine runs. (History's catalog keeps a cache of
  its own, for browsing only: ADR-032.)
- **One primitive seam per host.** `HostSessionSource` lists and stats
  (`locate`), reads one transcript (`read`, identity and facts with the
  signature the read saw), reports changes (`changes`, with a coverage reset
  on reconnect), lists the whole store (`catalog`), adopts a new Codex
  session (`adopt`) and answers folder evidence asynchronously; a transport
  failure never proves absence. The agent formats — filename selection
  (including Codex's revert rule), identity, bounded parsing with head/tail
  provenance, shared facts, adoption headers — are pure functions in
  `TempleCore/Formats`, so a remote source feeds them bytes rather than
  reimplementing them. A contract suite runs against the local source and a
  fake remote alike. Local transcript I/O is the `TempleLocalHost`
  module; its stores are internal and `LocalSessionSource` is its only public
  type; `TempleUI` imports it in one composition file (a test asserts the
  import list; it cannot police new Foundation reads — that is a review rule).
  `SessionEngine` is host-agnostic, one per host from `HostRegistry`. Each
  registry entry also carries a `HostLauncher`, which builds the command from
  intent (`AgentLaunchSpec`: agent, new or resume, id, directory): the host
  picks its own executable and arguments, so this Mac's detected `claude` path
  never reaches another machine. Directory existence is the owning host's
  evidence (exists, missing or unknown), and unknown neither hides a row nor
  claims a folder is gone. What a tab may record is the launch's own report:
  `prepare` returns the command and a result channel, and only its
  `.directoryEstablished`, after a started spawn, records the folder
  tab-sourced. Locally the agent runs behind a `cd`-then-`exec` shell
  wrapper that writes a per-launch marker, so it never runs in Temple's cwd
  when its folder is gone, and the failure is shown whenever the process
  exits. A launcher with no channel (a future ssh one, until it relays the
  same report) records nothing; its command must still `cd` or exit, and a
  remote new session's folder then comes from its transcript. The session id
  stays the key and `host` an attribute: a join refuses an id already in
  Temple on another host (`hostConflict`) or as another agent
  (`agentConflict`), inside one transaction, and opens, fills, hints,
  activity, launch folders and undo all carry the host predicate.
- **Catalogs are host-tagged and pick before they parse.** Hosts are listed
  concurrently and each batch names its host; a failed host reports itself.
  History takes each host's batches in a lane of its own, folder checks
  included, so a host that answers slowly holds up only its own rows, and
  ending the read (Refresh, leaving the tab) cancels its checks in flight.
  The local catalog chooses each thread's authoritative rollout by the same
  rule member resolution uses, before parsing, and shows nothing for a thread
  whose chosen file is unreadable rather than an older rollout. A file is
  read as a member's is, identity before facts: one named for a session
  that records another, or none, shows nothing (a name is not an identity,
  and an import's fills are never overwritten). History keys
  every row by `(host, agent, session id)`; a catalog row for an id that is a
  member on another host or as another agent is shown, not importable, with
  the reason.
- **Older builds keep working on the file; newer ones stop this build.** v10
  only adds columns and keeps `generated_title`, written alongside `title` and
  reconciled on open (open-time only: an older process's later writes arrive
  on the next open). A database carrying a migration this build does not know
  is neither migrated nor written: both entry points show an update-required
  window before any model, overlay or tab restore exists, and `templectl`
  exits non-zero. Open, check, migration and reconcile run under a
  cross-process lock (`<db>.migrate-lock`, waited on for at most 15 s), so a
  future incompatible migration cannot land in the gap. The writer opens
  first and checks the schema before any write: only a writer can roll back
  a hot journal a crash left behind, and a read-only probe would fail on it
  every launch. Any other open failure shows a "couldn't open its data"
  window, never an in-memory database that silently forgets. Builds before this one have neither
  guard, which is why v10 is additive. `v11-session-incarnation` is additive
  too: an opaque membership identity per row, backfilled and set by an
  insert trigger, so every insertion path — this build's join, a setter, an
  older build's own SQL — gets one, and a rejoin after a leave gets a new
  one. `v13-project-host` (host in `project_state`/`open_tabs` keys) waits
  for remote, with process exclusion as its precondition.
- **Recency is Temple's activity, not the file's.** A session resumed in
  another terminal does not move here, as it already did not un-archive
  (ADR-017). History still shows the disk's time: it is the disk's view.
- **Members are not noise.** The noise filter classifies non-members in
  History only. A member whose directory is gone keeps its row; opening it
  starts nothing (the terminal would otherwise run the agent in Temple's own
  cwd) and the banner says the folder no longer exists, on its own line.
- **Legacy rows are completed from facts, and the rest are kept.** v10 copies
  `generated_title` to `title` and nothing else. The standing fill completes
  every legacy row whose transcript exists on the first launch, through the
  same path an import uses; there is no migration mode. A row that never
  resolves stays: no sidebar group without a directory, found by ⌘K, listed
  in History under In Temple and tagged "No transcript" only once a
  completed resolution says so, and archivable from there.

**Known limitations, kept:** Claude's in-process id rotation (`/clear`,
in-session `/resume`) is not followed, so titles and activity land on the
tab's original row; a rebind is now a row write and is next. Codex adoption
still correlates cwd and time, not process identity, and stays noncommittal
when in doubt. The Codex usage meter reads the local store only.

**What remote needs, and only needs:** `RemoteSessionSource` passing the
contract suite; an ssh `HostLauncher` (`prepare` and `availability`, with a
`cd -- dir || exit` command so the agent never runs elsewhere); host entries
in `HostRegistry` and a host picker; and `v13-project-host` (host in
`project_state`/`open_tabs` keys and `PersistedTab.host`; until then non-local
project archive and order are memory-only and a restored chip takes its host
from its row). The engine, the database's conflict handling and the sidebar,
History and ⌘K consumers do not change. Kept local-only: the Codex usage
meter, Reveal in Finder, and toolchain detection in Settings.

**Measured** with `templectl --watch --metrics` (`Scripts/bench-member-engine.py`)
on synthetic APFS clones shaped like ADR-027's (337 members, 164 with a log;
1,355 Claude and 2,761 Codex logs), one member written 4×/s and one outside
Codex log 2×/s, over 60 s, with the harness rejecting any run whose watcher
delivered no events:

| | upgrade (fields NULL) | filled |
|---|---|---|
| parses at startup | 164 | 0 |
| reads / locates / enumerations at startup | 164 / 2 / 1 | 164 / 2 / 1 |
| parses / reads / publications / enumerations while writing | 0 / 0 / 0 / 0 | 0 / 0 / 0 / 0 |
| open files | 12 | 12 |
| first engine publication | 0.02 s | 0.02 s |
| rows readable from SQLite | 0.01 s | 0.01 s |

Steady CPU while writing, in a release build: 0.61–0.72% of a core; the
engine before this decision, re-run on the same machine, used 0.55%. Synthetic stores, so not directly comparable with ADR-027's
real-store figures; they show the shape (no work per member write once filled),
not a benchmark result to quote.

---

## ADR-030 — Temple archives what nobody can resume any more
**Date:** 2026-10-05 · **Status:** Accepted; amends ADR-017 and ADR-029

ADR-029 kept every row that never resolved: 173 of Sri's 337 members had no
transcript on disk, most of them removed by Claude Code's retention cleanup,
the rest ids that never got a file. Each sat dimmed in the rail, could not be
resumed (`claude --resume <id>` answers "No conversation found"), and could
only be archived a click at a time. A session whose project folder was deleted
is the same: Temple will not launch an agent in a folder that is gone. ADR-017
said archive is something you do. It still is, with one addition: when the
CLI has already deleted the session, or the user the folder, Temple is
reacting to that, not initiating anything.

**Decisions.**

- **The proof is taken when the sweep decides, through the host seam.**
  The engine's `.confirmedAbsent` is a hint: it makes an idle row a
  candidate, arms a sweep and dims the row, and it may lag the truth by a
  sweep (accepted). Right before it writes, the sweep asks the owning host's
  `proveAbsent`: one call per host and agent for that sweep's hinted
  candidates, every agent for a row that never recorded one. Every host's
  proofs run at once, and each host's archives are written, in one
  transaction, as soon as its own proofs are in, so a slow host does not
  widen the accepted window for another.
- **What proves absence.** An id the proof says is missing from a listing
  that was exhaustive (ADR-032's rule) and quiescent: from before the
  listing to the change stream's latency after it, nothing happened that
  could make a file named for an asked id appear or change what the listing
  covers (`AbsenceProof.decide` has the table). Writes to other sessions'
  transcripts do not count, since FSEvents reports even an append as a
  creation and live sessions would otherwise starve the sweep. The proof is
  taken only for a store whose root, and every volume mounted inside it, is
  a local filesystem (`MNT_LOCAL`, and not NFS, SMB, AFP, WebDAV or FUSE).
  The window ends at a delivery barrier: a sentinel file made in a folder of
  Temple's own that the stream also watches, and the wait for its event.
  Within this Mac's per-host stream, on local volumes, event IDs increase in
  the order events enter the stream (Apple's FSEvents guide), so the
  sentinel's arrival means every event the stream already held has been
  delivered. That bounds delivery; it is not a completeness proof: a
  mutation that had not yet entered the stream when the sentinel did is not
  seen. (A flush alone is not even that barrier: measured, an event made
  just before `FSEventStreamFlushSync` arrives after it returns.)
- **What never proves absence.** A network volume, which changes behind
  this Mac's event stream. A notification that says the stream lost track
  (dropped events, a root changed, subdirectories to rescan, wrapped event
  IDs), wherever it points, the sentinel included: it invalidates every
  running proof and pending barrier and is never a barrier's evidence. A
  sentinel folder deleted or moved, which fails what relied on it and is
  replaced. No barrier, a stream stopped or re-armed, a dropped transport, a
  cancelled proof (up to its very last step), or an agent with no store
  configured on the host. A proof is for the memberships it was asked
  about: a leave and rejoin while it runs proves nothing about the rejoin.
  A proof that was not quiescent is tried again a bounded number of times
  (15 s, 1 min, 5 min), then left to the hourly sweep; sweeps run at launch,
  on hints (coalesced) and hourly. An unproven hint leaves the folder to
  decide.
- **The idle week bounds what is left.** Two kinds of residue are accepted:
  a file created in the gap after the window and before the write, and a
  mutation not yet in the stream when the sentinel landed. Both are bounded
  in practice by the seven-day idle guard (a session nobody has touched in a
  week is rarely being written to that second). There is no automatic
  un-archive (decided against); Undo or Restore brings the row back.
- **Only on proof, only what nobody is using.** A row is archived by Temple
  when its transcript is proven gone at decision time, or its owning host
  says its folder is `.missing`, and it is not pinned, has no tab open or restored, has had no
  Temple activity for seven days, and was not kept by a person. A failed,
  partial or cancelled listing, `unreadable`, `mismatch`, `incomplete`,
  `awaitingCreation` and a folder that is `unknown` prove nothing and archive
  nothing; a transport failure never does. A verdict is about one
  membership: each snapshot names the host and incarnation it read, and an
  absence proven for an earlier membership of an id says nothing about a
  rejoin. A store root that does not exist, Claude's or Codex's, is a failed
  listing, not an empty store (History still shows it as empty), and a
  folder or file gone under a root that is gone proves nothing even when
  its event arrives before the root's; so a row
  that names no agent stays unproven while either store is unavailable, and
  only its folder or a person can archive it. Soundness over coverage. A
  folder is `missing` only when its nearest existing ancestor, resolved
  through its symlinks, is on the filesystem the path should be on: under
  `/Volumes/<name>/` that is the volume mounted at exactly that point, so an
  unplugged drive, a leftover empty mount point and a symlink whose target
  is gone are all `unknown`. An unplugged drive is not a deleted project.
  The launcher asks the same question the same way (one implementation), so
  it no longer says such a folder "no longer exists"; the launch goes ahead
  and the wrapper's own `cd` decides.
  When both reasons hold, the transcript is the reason. Seven days is
  for the causes the cleanup is not (it removes only transcripts idle a month):
  an id that never got a file, a deletion, a transcript under another config
  dir. Nothing touched this week leaves on its own.
- **Recorded, and reversed by a person.** `v12-archive-provenance` adds
  `archive_reason` (NULL for the user's archive, `transcript_missing` or
  `folder_missing` for Temple's), `kept_at` and `archived_at` (stamped by every
  archive write, NULL for an archive from before it). The way back is the
  notice's Undo or Restore, as for any archive; a file that turns up again
  changes nothing, because a file is not a decision (ADR-017). Any unarchive a
  person performs stamps `kept_at`, and a kept row is left alone until
  activity that happened after that stamp (not activity from before it that
  is only written later), after which the idle week protects it: a Restore is
  never undone by the next sweep. Undo Import still removes a row Temple
  archived, which was not the user's decision, but not one a person restored
  since, which was (including an older build's restore, which leaves the
  reason on an unarchived row). The activity that spends a keep is dated
  when it happened, not when it was written.
- **Archived rows are not watched.** The engine's members are the rows that
  are not archived. Archiving one, by anyone, takes it out the way a leave
  does (facts and verdict revoked); restoring it brings it back the way a join
  does, freshly resolved. Watching what nobody can see, and whose files are
  gone, buys nothing.
- **Told once, undone from the notice.** One sweep is one line at the foot of
  the sidebar ("Archived 172 sessions whose transcripts are gone", or folders,
  or both) with Undo, merged if a second batch lands; it is not on the window's
  undo stack, because the sweep was not the user's action. The archive tags
  Temple's rows "No transcript" or "No folder" and says why.
- **The engine still never writes.** The sweep gathers folder evidence for the
  few rows that pass every other guard (no folder watching), then makes a pure
  plan over the rows as they are after that wait, the merged snapshot and that
  evidence, on the main actor a second after verdicts, memberships or rows
  change, at launch and when the app comes forward. The overlay writes it in
  one transaction under `id, host, incarnation`, and the SQL rechecks what
  another connection could have changed since: pinned, kept, archived, an
  open tab, the idle cutoff (by the same dates the plan reads) and, for a
  missing folder, that the row still names that folder. Only the app runs it:
  a model a test or a tool builds never sweeps.

**Amends ADR-017:** "archiving is something you do" gains "or something the
CLI or the user's own deletion did, which Temple records". **Amends ADR-029:**
"the rest are kept" becomes "the rest are kept until a completed enumeration
proves them gone and a week has passed; then they are archived, labelled, and
come back when a person restores them." The `v12-project-host` migration it
reserved is `v13-project-host`.

---

## ADR-031 — Archive is a scope of History
**Date:** 2026-10-05 · **Status:** Accepted; amends ADR-017 and ADR-028

After ADR-030, 173 of 337 members were archived, and the way back was a
separate ⌘⇧Y popup shaped like the sidebar, while History listed the same
sessions tagged "Archived" under In Temple. Two places to look for one lost
session, and an In Temple scope that was half put-away rows. The rule now:
the sidebar shows what is in play; History shows every session Temple or the
disk knows about, one status per row. If a session is not in the sidebar,
⌘Y and its name find it, and the row says why and what to do.

**Decisions.**

- **Archived is a scope, not a section or a sibling tab.** The control reads
  All · In Temple · Archived · Not in Temple. In Temple means in Temple and not
  archived (what the sidebar and ⌘K show), Archived means in Temple and put
  away (by the row's flag or its project's mask), and the three narrow scopes
  partition All, so the header says exactly that, "3,812 sessions · 164 in
  Temple · 173 archived", and nothing more: a condition (no transcript, no
  folder) is the row's tag and the sidebar notice's, not the header's. One
  list, one sort, one search, one selection model. A section
  at the foot would break chronology and grow without bound, which is why
  ADR-017 refused one in the sidebar; a sibling tab is the popup relocated.
  The popup is gone. ⌘⇧Y (View ▸ Archived Sessions, the launcher's Archived
  sessions) opens History in the Archived scope, leaving search and filters
  as they are; pressed there, it stays, like ⌘Y (until 2026-10-06 both went
  back; see ADR-028's amendment). It is no longer one of the
  mutually exclusive panels.
- **One status per row.** The fixed status column holds the relationship or
  the verb, never a condition: the gate mark (in Temple), **Restore**
  (archived), **Import** (outside). Conditions are a tag after the title, for
  any member: **No transcript**, **No folder**. The Restore tooltip states who
  archived it and why, then what Restore does.
- **Restore acts on one session.** History is a list of sessions, so archive
  is a per-session status, and the project mask survives as one named verb,
  **Restore project**. Restore on a session whose project is archived brings
  back that session only: in one transaction the mask is converted lazily
  into the row flag of every other member of that project not already
  archived (reason, date and keep cleared, pins untouched), then lifted. No
  migration, and nothing is rewritten for a project nobody touches; older
  builds read the result as they read any archive. A converted row's
  `archived_at` is NULL, because when the project was archived is not
  recorded. Opening an archived session (ADR-017's implicit unarchive) uses
  the same conversion, so opening one session of an archived project no
  longer floods the sidebar with the rest. Restore project lifts the mask and
  leaves every row's own flag as it is.
- **Undo of a Restore is exact.** A Restore records the archive columns of
  every row it touched (archived, reason, `archived_at`, `kept_at`) and Undo
  writes them back under the row's incarnation, and puts a lifted mask back
  on: a session Temple archived stays Temple's archive, with its reason and
  date, rather than becoming the user's. Restore names memberships, not
  ids: History hands over the membership each row showed (id, host,
  incarnation), Redo hands over the same ones again, and the write checks
  each. One that left and joined again in between is not the session
  restored, and is skipped with its project. The page says what the write
  did: the number actually restored, Undo only when this operation put a
  step on the undo stack, and "Nothing to restore; it changed since the list
  loaded." with no Undo when it restored nothing (Redo the same). Every
  person's restore stamps `kept_at` (ADR-030), including one that only
  lifted a mask.
- **An archived member's missing transcript needs a completed listing that
  found no file.** The engine does not watch archived rows (ADR-030), so for
  a user-archived member "No transcript" can only come from the catalog's
  completion, which names, per host and per completed agent (an agent it
  does not name proves nothing), every session id that agent's listing found
  a candidate file for (ADR-032's `.completed(candidates:)`), ids compared in
  the host's candidate spelling (`provesNoTranscript`). The member's
  transcript is missing only when its agent's listing completed and named no
  file for its id (every agent's, for an agentless row). A missing usable
  summary is not absence: a file that was unreadable, belonged to another
  session, or changed under the read is a candidate, and the row keeps Open.
  Another agent's file under the same id hides nothing, and an older read's
  evidence is replaced by the latest. A host that sends no completion (a
  failed or missing store, a lost transport, a cancelled read) proves
  nothing, and History drops a row it showed before only within a completed
  listing too. Folders come from the read's folder answers, asked for
  members' projects too.
- **The ways in.** The auto-archive notice gains **View**: History, Archived
  scope. It is two rows, the sentence ("3 sessions archived: no transcript
  on disk", "…: folder gone", "…: transcript or folder gone") with its
  dismiss, then View and Undo, so the sentence never shares a line with its
  verbs; it sits below the rail's list, never over it. View opens with an
  "Archived just now" chip that filters exactly the notice's
  memberships (cleared by its ×, any scope pick, or Esc, whose ladder is
  search, chip, selection, leave). The sidebar's project header and session
  row gain **Show in History**. A project filter on an archived project shows
  "raven is archived · Restore project". ⌘⌫ archives the selection when every
  row can be archived; Return on an all-archived selection restores it. The
  import sheet says a session bound for an archived project "will appear in
  History under Archived".
- **History is instant for members, and stays smooth at 10,000 rows.** "Look
  in History" only holds if History answers at once. Members, archived ones
  included, come from SQLite rows and are on the page before any file is
  read. The page's data outlives the tab: closing History clears its search,
  filters, selection and notices, and keeps the prepared rows, so reopening
  shows them at once and refreshes underneath. Everything that shapes the
  list (the membership union, noise, the chronology, counts, filtering,
  search, day grouping, and each row's text, tags and tooltips) runs in a
  projection off the main actor, fed immutable values, and keeps keyed rows,
  merging a batch into the chronology rather than sorting it all again. It
  publishes one coherent snapshot; the main actor installs it and checks the
  selection against its index, nothing else. A snapshot built for a query the
  page has moved past never lands. Catalog batches after a read's first are
  coalesced (about 100 ms). Each host's stream is consumed on its own, so a
  stalled host never holds up another; a host's lane waits only while the
  rows handed to the page and not yet projected are over their bound, so
  that backlog stays bounded and nothing is dropped. The hand-off from the
  source to a lane is not bounded: batches are small (200 summaries) and a
  10,000-row read is a few megabytes, so it is accepted rather than pushed
  back to the host. An unchanged projection publishes
  nothing; a new day, time zone or locale re-formats the page even when
  nothing else arrives. Every way into History (Show in History, the ⌘K
  bridge, which asks in All) clears the "Archived just now" chip.
- **Commands on the selection follow one rule.** A command (arrows, ⌘A,
  Return, ⌘⌫, Restore N, the selection's Import) goes to the model
  unconditionally, and acts only on the page that answers what was typed
  when it was given: newer input cancels it, and it does nothing where it
  does not apply. So typing then Return opens the first match, ⌘A then ⌘⌫
  after a filter archives what the filter shows, one Return opens one tab,
  and nothing acts on rows the user never saw. The protocol (when a command
  is recorded, what cancels it, how a replay stops) is a comment on
  `HistoryKeys.perform`, beside the code that keeps it.

  *Amended 2026-10-16:* which keys are commands depends on who has the
  keyboard. While a text field has it, History's search included, every key
  that edits or selects text is the field's: ⌘A, ⌘C, ⌘X, ⌘V, ⌘Z, ⌘⌫ and
  any arrow with ⇧. Typing a query and pressing ⌘A selected the rows, which
  the owner reported as a bug. From History's search, ↑ and ↓ (with ⌥ or ⌘
  too), Return, Esc, ⌘I, ⌘R and ⌘F still drive the page, and Tab gives the
  list the keyboard, as a click on a row does. So "⌘A then ⌘⌫ after a filter"
  is now from the list.
- **The page lays out by the pane it is given.** Its width is read from what
  the detail pane offers, never from the page's own content, and the page is
  clipped to it: a page that measured itself reported its overflow as its
  width, never compacted, and pushed the split view (and the sidebar) left.
  From 1000 pt the toolbar is one row; below, search has its own row with
  the scope control and the filter menus under it; below 692 pt the agent
  and project menus are one Filter menu. A row's fixed status column (where
  Restore is) always shows; its project column is a fixed width that
  truncates before the title, and is hidden below 600 pt.
- **Rows draw prepared.** A row looks nothing up when it draws, and the
  page observes History alone, not the app model; tab activity reaches it as
  a small map. The list stays a `LazyVStack`: the measured stalls were in
  the model, not the container.

**Amends ADR-017:** archived things "live only in the ⌘⇧Y archive browser"
becomes "are a scope of History"; "starting a session in an archived project
brings it back" becomes "opening a session brings back that session; Restore
project is the one verb that acts on many, and it is named". **Amends
ADR-028:** the scopes are All, In Temple, Archived and Not in Temple, and In
Temple excludes archived rows; History reads members from the database
before the disk, and keeps its rows when the tab closes.

---

## ADR-032 — History's catalog cache
**Date:** 2026-10-05 · **Status:** Accepted; amends ADR-029

History read every transcript on disk every time it was shown. On synthetic
stores shaped like real ones (about 280 KB per transcript, half Claude, half
Codex), a full read of 10,000 transcripts took 67–110 s and one of 2,000 took
14–23 s, and closing the tab threw the result away, so the next open paid it
again. ADR-029 had just retired `index-cache.json`, and for a good reason: the
sidebar drew from it, so a stale entry was a wrong sidebar, and SQLite had
become the launch path. A catalog cache had to be something that file was not.

**Decisions.**

- **The host source keeps what its catalog read.** `LocalSessionSource` owns a
  `CatalogSummaryCache`, as long-lived as the source (the app), so closing and
  reopening History, or refreshing it, parses only what changed. One entry per
  transcript the catalog read, keyed by agent, store root and normalized
  transcript path; each holds the summary and the stamp its read saw. A store
  root is its normalized path and the inode it resolves to *on its
  filesystem*: an inode number means nothing off its own volume, so within a
  run the device (`st_dev`) is part of it, and on disk, where device numbers
  are not stable across reboots, the volume's UUID is. A volume that reports
  no UUID has no identity that survives a relaunch, so its summaries are
  reused within the run and never written to disk. A moved store, or
  another volume mounted at the path, is another root, and drops everything
  kept for the old one.
- **A stamp is the whole validation, and it includes the change time.** Size,
  modification time and change time to the nanosecond, and the inode, from
  one `lstat` taken at lookup — not the listing's, which may be many batches
  old and only orders the read. An entry answers only for exactly that stamp.
  The change time is what makes this safe: it moves on every write,
  truncation, chmod or rename onto the path, and no ordinary process can set
  it, so a same-size rewrite that puts the old modification time back is
  still seen. Not the device, which is not stable across reboots on every
  volume (the store root's identity carries the filesystem). A transcript that is a symbolic link is never kept: its `lstat`
  describes the link, its read the target, so it is read every time.
- **Pick first, then look up; keep only what verified and read whole.** The
  catalog chooses each thread's file by member resolution's rule
  (`TranscriptCandidates`) before anything kept is consulted, so a new revert
  is read at once and an older rollout's entry stands in only when the rule
  picks it again. Only a read whose identity verified and whose stamps before
  and after agreed is kept, and only when every read its facts needed
  succeeded: the catalog's parse says what it came to (`CatalogParse`), and
  a summary missing its tail, its wider head or its stat is shown as it
  always was but read again next time, while a failed head keeps and shows
  nothing. An unreadable file, one that records another session's identity
  or none, and one whose head cannot be read show nothing, keep nothing and
  lose what was kept for them; they are read again every time, and never
  show their old summary or an older rollout. A file found missing loses
  nothing until a completed listing says it is gone (below). A verified file
  read whole whose bytes state no session (a Codex subagent rollout) is kept
  as such, a proven exclusion, so it is not reparsed; a failed read never
  becomes one.
- **Shared inputs are applied, never kept.** `TranscriptFormat.withShared` is
  the one way facts carry Codex's `history.jsonl` and `session_index.jsonl`
  fields, so an entry is kept without them and every use applies the current
  ones. Codex appends to `history.jsonl` on every prompt; keying entries on
  its signature would have reparsed every rollout after any Codex use. A
  shared-title change now costs no transcript read at all.
- **Absence needs completed coverage, in the catalog too.** A catalog ends
  with `.completed(candidates:)`, one mapping whose keys are the agents whose
  listing finished and whose every thread was decided, with the store root
  still there and still the same directory on the same filesystem when the
  read ends. An agent without a key proves nothing; there is no separate
  list of agents for a missing key to disagree with. A failed listing, a
  store root that is not there (ADR-030) or that went away or was replaced
  during the read, a cancelled read and a lost transport complete nothing.
  Nor does a listing that is not exhaustive. Browsing keeps its exclusions
  (Codex skips hidden entries; neither store follows a symbolic link to a
  directory), so what a listing lists cannot be the evidence; one
  conservative rule (`ListingAudit`), applied in the same pass to every entry
  either store's listing meets under its root, decides instead:

  | the listing met                                        | exhaustive |
  |--------------------------------------------------------|------------|
  | a plain directory or file                              | yes        |
  | `.DS_Store`                                            | yes        |
  | any other hidden entry (dot name or hidden flag)       | no         |
  | any symbolic link: to a file or a directory, hidden or not, dangling or not | no |
  | an error reading an entry's metadata, or metadata that does not say | no |
  | an error from the enumerator                           | no (the listing fails, as it did) |

  Scope: exactly the entries the candidate listing walks. Claude's walks the
  root's entries and the entries directly inside each project folder
  (transcripts are `<root>/<project>/<id>.jsonl`) and no deeper, so the links
  Claude Code itself keeps in `<project>/<session>/subagents/` decide
  nothing; Codex's walks everything under `sessions/`, to any depth.

  One rule for both of its consumers: History's per-read completion
  (`.completed(candidates:)`, below) and the absence proof ADR-030's sweep
  takes at decision time (`HostSessionSource.proveAbsent`). The engine's own
  completeness stays what it was (complete after a successful full listing);
  its `.confirmedAbsent` is a hint that dims a row and arms the sweep, and
  nothing destructive rests on it.

  A link's target is never inspected. Two review rounds found new holes in
  classifying what a hidden entry or a link could hold; this rule does not
  classify, and costs only completeness on stores that keep links or hidden
  entries under their roots, which then browse as before and prove nothing
  absent. The cache forgets a path, and History drops a
  row it showed before, only within completed coverage; until this, History
  pruned every row a read had not seen, so one failed store emptied that
  agent's history from the page.
- **No summary is not no transcript.** A completed read that shows nothing
  for a session has not shown the session has no transcript: the picked file
  may be unreadable, another session's, or changing under the read. So the
  completion also carries `candidates`: per completed agent, every session
  id the listing found a transcript file named for, whatever reading it came
  to. That a session has no transcript on a host is proven only by its id
  missing from the candidate set of an agent the completion covers
  (`CatalogBatch.provesNoTranscript`) — the one fact History may use to say
  an archived member has none. Ids on both sides are spelled by the agent's
  `candidateKey` (lowercased: Codex reads its UUIDs in any case, and a
  case-insensitive volume finds a Claude file in any case), so a spelling
  the agent would read as the same session never proves absence. Every
  host's catalog reports it; the contract suite checks unreadable and
  mismatched files are candidates, a mixed-case rollout is found in either
  case, and a removed file, after a completed listing, is not a candidate.
- **On disk: `history-catalog-cache.s<layout>-f<facts>.sqlite`, in the state
  directory.** The first History read after a relaunch takes every unchanged
  summary from it. This is safe where `index-cache.json` was not, for four
  reasons. It caches summaries of external transcripts for browsing and
  nothing else: the catalog is its only reader, and it holds no membership,
  never fills a row and never populates `session_state`; membership, member
  titles and archive state always come from current rows. Every entry is
  checked against the file's current stamp before use, exactly like one kept
  in memory, so a stale entry costs a parse, never a wrong row. It is
  disposable, without ever being deleted under someone: the installed app
  and a dev build share the state directory, so the name carries the table
  layout (`schemaVersion`) and the facts version
  (`TranscriptFormats.factsVersion`, which **moves with any change to what a
  format's facts produce**), and a build with other parsers uses its own
  file and never touches this one while it is in use. Any contention (a busy or locked
  database, a held transaction, a write that times out), or a file whose own
  record disagrees with its name makes the process keep its summaries in
  memory for the run, and leaves the file as it is. Only a file SQLite
  reports corrupt is deleted and rebuilt, and only while no other process
  has it open: every user holds a shared `flock` on `<file>.lock` while it
  has the file open, and the rebuild takes it exclusively without waiting,
  or does not happen. And it is written only with what a read changed, in
  one transaction when the read ends: an unchanged refresh writes nothing,
  and there is no timer (`index-cache.json` rewrote 2.2 MB every five
  seconds). It loads off the main thread while the stores are listed; a read
  waits for it at most once, under one deadline (2 s) for the whole read,
  ends the wait if it is cancelled, and a load that stalled once is not
  waited on again.
- **The seam carries the contract, not the cache.** Caching is host-internal;
  `HostSessionSource.catalog` states what any source's catalog must honour
  (pick before lookup, a kept summary only under the stamp it was read at,
  shared inputs applied fresh, `.completed` only for completed listings), and
  `withShared` and `factsVersion` live in `TempleCore/Formats` so a remote
  source caches the same way. The contract suite checks it against the local
  source and `FakeHostSource`, whose stamp carries a change counter as a
  remote host's `stat` would carry a change time.
- **Cold reads got cheaper too.** Parsers keep the last message's raw text and
  clean it once, not once per message; `cleanTitle` stops collapsing a long
  message once its capped result is decided; and lines are split on bytes,
  not by walking grapheme clusters. All three are byte-identical to before:
  the format golden file was re-recorded with the parsers as they stood
  before this change, with new long-Unicode fixtures, and randomized parity
  tests pin `cleanTitle` and the line splitter against the old code.

**Known limitations, kept:** a stamp cannot see a change made with the system
clock set back to the old change time (root only), or, on a filesystem that
reports no change time, a same-size rewrite within the modification time's
resolution. The first read after a relaunch still lists every store before it
shows anything (0.1 s at 2,000 transcripts, 0.4 s at 10,000); showing the
last snapshot at once is History's to do, not the catalog's. A corrupt file
that another Temple has open is not rebuilt: this process keeps memory only
for the run, and the next one alone with it rebuilds it. An older version's
database (lower layout or facts version, neither higher) is deleted, with its
journal files, when a newer build opens its own and can take that version's
lock exclusively without waiting (amended 2026-10-16; until then every old
file stayed, a few MB each). Its lock file is never deleted: unlinked, a lock
file a process had already opened and one created under the same name would
be two locks, each holder sure it was alone. A file an older build still has
open stays until a later launch finds it free. A downgraded build leaves a
newer version's cache untouched; going back to the newer build reuses that
cache, and it can then sweep the older ones.

**Measured** with a release-built harness calling `LocalSessionSource.catalog`
on the synthetic stores (`/private/tmp/history-perf`, one process per launch,
caches warm, ranges over three launches; "before" is the same harness on the
previous commit, whose every read is a full parse):

| | 2,000 transcripts | 10,000 transcripts |
|---|---|---|
| full read, before | 13.6–19.7 s | 67.2–104.0 s |
| first launch, cold (first batch / whole) | 0.12–0.15 s / 0.40–0.51 s | 0.42–0.67 s / 1.98–2.67 s |
| refresh, one transcript changed | 0.07 s, 1 parse | 0.36–0.38 s, 1 parse |
| refresh, nothing changed | 0.07 s, 0 parses | 0.34 s, 0 parses |
| relaunch, first read from disk (first batch / whole) | 0.10 s / 0.11 s, 0 parses | 0.43–0.44 s / 0.49–0.50 s, 0 parses |
| disk cache size | 1.3 MB | 6.5 MB |

## ADR-033 — An overlay panel owns the keyboard from the call that presents it
**Date:** 2026-10-05 · **Status:** Accepted

A hands-on UI test found that typing straight after `⌘K` split the keys
between History's search field and the palette. SwiftUI builds a panel's
field a turn or more after the chord, so for that interval the keyboard
belongs to whatever was focused underneath: History's search, a sidebar
field, or a terminal. The same gap let a key meant for the `⌘N` picker, or a
`⌘⌫` under the shortcuts card, reach a terminal.

**Decision: one invariant, focus ownership.** In the same call that presents
a panel (`⌘K`, the `⌘N` picker, the `⌘/` card), `OverlayFocus` records who
had the keyboard and makes an inert responder the first responder. The
panel's field takes the keyboard when it is ready (`PanelHostingView`
readiness, once per presentation token, counted only when it really holds
it); a click inside the current panel always may. While a panel holds the
keyboard, nothing else may take it: terminal surfaces refuse first
responder, and every terminal and field focus request goes through the
`OverlayKeyboard` gate in `TempleTerminalAPI` (the one UI concept the
terminal module knows). A request refused while held is kept, latest wins,
and made again on release only if nobody else has taken the keyboard since.
Dismissal restores by intent: where the panel's action sent focus, else the
recorded control. Modal windows (the `⌘O` chooser) get the keyboard because
panels are put away before they open.

**Rejected, each after two or three review rounds that kept finding new
cases:** holding keys typed before the field had focus and replaying them
(IME and dead keys, ordering, reentrancy, replay racing SwiftUI's state,
keys landing in a terminal if focus moved mid-replay); and classifying keys
with a deny list, then an allow list (each leaked chords such as `⌘⌫`,
`⌘←`, `⌘⇧F` to a terminal, and neither covered the interval before the panel
existed). Do not reintroduce either: a key never needs judging when the
terminal is simply not first responder.

**Consequence, accepted:** a key typed before the panel's field is ready is
dropped, never delivered elsewhere. Esc and Temple's own shortcuts still work
throughout, because menus and the key router act before a key reaches the
inert responder.

---

## ADR-034 — A `temple` command line for the sessions you have open
**Date:** 2026-10-13 · **Status:** Accepted; amended by ADR-036 (sessions close refuses a working session on a host, --force detaches; sessions new is this Mac only; amended 2026-12-14 (`sessions.focused` for a helper, protocol 5 speaks snake_case)); amended by ADR-061 (the command line is also for agents: handles, `new --prompt` and `--host`, `send`, `wait`, `read`, `activity`, protocol 6)

Temple's job is managing many Claude and Codex sessions at once: projects
scope them, each project holds its tabs, History keeps the rest, and nothing
is lost. The app is the only way in. This adds a command line over the
same model, so the sessions can be listed, found, opened and closed from any
terminal or script, and later by an agent. It adds no new concepts: project,
session, tab and History mean what they mean in the app.

**Shape: noun, then verb.**

```
temple projects ls                          # projects with an open tab
temple projects get <dir>

temple sessions ls [--project DIR] [--cli NAME]
temple sessions search <term> [--cli NAME]
temple sessions get <id>
temple sessions new [DIR] [--cli NAME]      # default: Settings' default
temple sessions open <id>                   # resume, or focus its tab
temple sessions close <id> [--force]

temple history ls [--project DIR] [--cli NAME]
temple history search <term> [--cli NAME]
temple history get <id>

temple --version                            # also `temple version`
```

`--version` (added 2026-11-02, v0.8.1) prints the version of the Temple.app
the binary ships in, read from that bundle's Info.plist, so the command line
and the app it came with never disagree; a binary outside an app says it is
a development build. It takes no other word or flag.

**Two scopes.**

- **`sessions` and `projects` are what has a tab.** A session is listed when
  a tab holds it, a restored chip included (state `restored`), and a project
  when it has one. This is the tab strip, not the sidebar: a sidebar row
  without a tab (pinned, recent) is found through `history`. Chosen on
  purpose: the command line is for the work in hand, the way a browser's
  tab API lists tabs and leaves history to history. (Review proposed the
  sidebar's population instead; rejected for that reason, and noted here so
  the choice is not mistaken for an oversight.)
- **`history` is the app's History: every session**, open ones included,
  exactly what its All scope shows. It is the catalog of the agents' stores
  on disk joined with Temple's membership, not the database alone, so it
  finds sessions Temple never imported. The catalog's disk cache is shared
  between processes by design (ADR-032), so the command line reads it with
  Temple closed; a cold read is a full scan and can take seconds.

**Rules.**

- **History is read-only.** Every action is on `sessions`.
- **Only `sessions new` starts a fresh session.** Every other command acts on
  a session that already exists, and an unknown id is an error ("no open
  session has the id …" for the live verbs, which points to `history get`;
  "no session has the id …" for `open` and `history`).
- **`sessions open` is the app's Open: resume, or focus the tab.** It takes
  any id `history` shows. One that is not yet Temple's joins as opened; an
  archived one is restored on the way (ADR-017); one that cannot resume (no
  transcript, folder or CLI) is refused with the reason, and nothing changes.
  It is not "what Return does": Return on an archived row that cannot resume
  restores it without opening a tab, and `open` must never succeed without a
  tab to show for it.
- **`open` and `get` share the same session details: only what Temple
  knows or the agent itself exposes, never Temple's interpretation.**
  `state` is a process fact: `restored` (the tab has not launched),
  `running` (its process is alive) or `exited`, with `exit_status` when a
  process on this Mac reported one (a host tab's status is its ssh
  client's, and -1 is Temple's own mark for a launch that never ran).
  `idle`, `attention` and `starting` were reported until 2026-12 and
  removed: they come from title churn, the bell's grace timing and whether
  the tab was on screen. The app's own activity and the sidebar dot are
  unchanged, and `close` keeps its own working check. `last_notification`
  is the agent's last desktop notification since the tab launched, as it
  sent it, held in memory on the tab. `last_question` and a derived
  `last_active` were tried and removed (2026-12). `last_message_at` is the
  `timestamp` the agent wrote on the transcript's last message record
  (SESSION-FORMATS.md), as written, read with the identity check's facts:
  no filtering of turns, no cap, and left out when it is missing or does
  not parse, or the format has no time per message (Antigravity). A tail
  that does not join the head starts inside a record, so no message from
  before the tail is reported. `transcript` is reported only once a read
  has verified it as this session's. Control protocol 4: the state values changed, so an older
  command is refused rather than handed a state it cannot decode (the
  socket refuses any other version). `open` reports the state as it is
  after the open. After the open action commits, preparation and the
  transcript check have a shared two-second observation window.
- **Every command is an action the app already has, with the app's guards.**
  `close` on a running agent asks in the app; the command line cannot ask,
  so it refuses and names `--force`. A verb with no app equivalent does not
  belong here.
- **`ls`, `search` and `get` mean the same on every noun**, and all three
  take `--json`. `search` matches what the app's search matches (title,
  project, CLI), not transcript content.

**Identity.** `<id>` is the CLI's own session id (Claude's UUID, Codex's
thread id), the one its resume command takes. It is never a tab's UUID,
which lives only as long as the tab. Ids are host-local; every key in the
code already carries a host (`SessionKey`, `ProjectKey`, `HistoryKey`), so a
host qualifier can be added later without changing what a bare id means.
Until then an id that matches more than one session is refused, not guessed.
`<dir>` is resolved the way Temple stores project paths, so `/tmp/x` and
`/private/tmp/x` name one project.

**A session can exist before its id does.** Claude's id is minted at launch;
a Codex tab is provisional, with no id, until its rollout appears
(`SessionTab`, U4), which may be after its first turn. So `sessions new`
does not wait for one: it prints the id when it has one, and otherwise
reports the session as `pending` with no id (`"id": null` in JSON).
`sessions ls` lists a pending session the same way, and it is addressable by
id once Codex has written it. Nothing invents a placeholder id: an id the
CLI did not issue would be a promise the agent never made.

**`--cli`, not `--agent`.** The flag names the CLI Temple launches for the
session, and nothing else. Each alternative collided with something:
`--agent` with the agents that will call this command line (`--agent codex`,
run by Claude, reads as the caller); `--type` with every other way a session
will differ (background, subagent, proxied), which would all want it;
`--provider` and `--model` with proxied backends, where `claude` runs on a
non-Anthropic model (FEATURES roadmap), so the CLI, the provider and the
model are three different answers. A future harness is one more value
(`--cli gemini`), not a new flag. The values are `Agent`'s raw values
(`claude`, `codex`). Whether the app's own "Default agent" setting and
History's "Agent" filter are renamed to match is open.

**Transport.** `history` reads the catalog and the database itself, as
above. `sessions` and `projects` ask the running app, and say "Temple isn't
running" rather than print an empty list. The database does keep a copy of
the open tabs (`open_tabs`, for restoring them at launch), but it is not the
source: it never holds a provisional Codex tab (`TabPersistence`) or any
activity state, so a list built from it would disagree with the window.
Actions (`new`, `open`, `close`) go to the app, and the app stays the only
writer. `new` and `open` start Temple first when it is not running; `close`
does not, since a Temple that is not running has nothing open. The channel is a Unix socket under the state
directory, mode 0600, answered only for a peer running as this user, and
close-on-exec, so no agent Temple launches inherits it. The
server is `AppModel.startControlServer()`, called from `StartupRootView`
beside the archive sweep: that view is shared by both `TempleApp.swift`
files, so the `.app` and `make demo` cannot disagree (AGENTS.md, "Two entry
points"), and a model built by a test or a tool never opens a socket. Only
one process serves a state directory, decided by a lock (`control.sock.lock`,
held for as long as it listens), never by whether a connect succeeds: a busy
Temple's full accept queue refuses connections too. Only the holder creates
or removes the socket file, so a stale one is replaced exactly when its owner
is gone. The server stops when the quit drain begins, and from
`prepareForQuit` on the app refuses `new`, `open` and `close`.

**A new binary, not `templectl`.** `templectl` stays the developer harness it
is: `--import-all`, `--init-db`, `--watch --metrics` and the benchmark
control are refused outside a redirected state dir or exist for scripts in
`Scripts/`, and none of them belongs in a shipped command. The new `temple`
is a thin `main.swift` over `TempleCLIKit`, which links `TempleCore` and
`TempleUI`: History's catalog read and projection live in `TempleUI`, and
`HistoryReader` runs them without a page, so a session reads on the command
line exactly as the History tab shows it. Moving them to `TempleCore` would
be the cleaner boundary; it was not worth the churn for one caller. SwiftPM's
app product is renamed `temple-app` (`make run`, `make demo`). In the `.app` the binary cannot sit
beside `Contents/MacOS/Temple`, because the volume is case-insensitive; it
gets a directory of its own (`Contents/Helpers/temple`) and reaches the PATH
through the Homebrew cask's `binary` stanza.

**Rejected.**

- **`temple [dir]`, like `code .`.** For a folder Temple has never seen it
  could only do what `⌘O` does, start a session, so one command would focus
  a tab or launch an agent (with the default
  `--dangerously-skip-permissions`) depending on state the terminal cannot
  see. `⌘O` gets away with it because a person chose the folder in a
  chooser.
- **Flat verbs (`temple ls`, `temple open`).** `ls` had to mean projects and
  sessions at once, and listing only projects had no spelling.

**Deferred.** Agent-facing verbs (`whoami` from an injected session id,
`wait` on a session's activity state, notifying for the caller's own tab),
which depend on that state being accurate first. Sending input into a
session's terminal, which is the one verb here that reaches inside a session
rather than managing it; Chrome gates the equivalent (`execute javascript`,
CDP attach) separately from tab management, and so should this.

**As built.**

- `new` and `open` start Temple only when no Temple is running at all, and
  only the app the binary ships in (`…/Temple.app/Contents/Helpers/temple`,
  through any symlink), as a new instance of that bundle: LaunchServices
  asked to open a bundle id that is running activates the running copy. A
  Temple that runs but does not answer (an older version, most likely) is
  reported after a few seconds' grace, never joined by a second instance.
  Never for a redirected state directory; a dev build starts nothing. Both
  commands bring the window forward; a snapshot run (`TEMPLE_SNAPSHOT_DIR`)
  does not.
- `open` focuses a session that has a tab, as clicking its chip does.
  Everything else is judged by History's rule for its id
  (`HistoryProjector.rows(member:disk:…)`, the function the History page
  itself uses), so the command line has no resume rule of its own. The slow
  part comes first: `HistoryReader.lookup` reads the catalog and returns what
  it says about the id, without a verdict. Then, in one synchronous
  main-actor turn, the id's rows are built against membership, archived
  projects and tabs as they are at that moment, and the open acts on that
  verdict or refuses with its reason. Nothing that changes during the read
  can be missed, because nothing is judged until it ends. More than one row
  is ambiguous; a store that failed to read makes "not found" a refusal with
  the store's error, since it proves nothing. The read can take seconds
  cold; the command waits up to two minutes.
- Every action (`new`, `open`, `close`) claims the request's
  `ControlCommit` in the same turn as its change; the server's deadline (150
  seconds) claims it before answering "did not answer in time, and changed
  nothing". One wins, so that answer is always true. A request that
  committed and still has not answered ten seconds after its deadline is
  told "Temple acted but did not finish answering", never "changed nothing".
- The server keeps every connection on one serial queue, each descriptor
  owned by a `DispatchIO`, which closes it exactly once after its last
  operation: no path closes a number another may still use. Requests and
  answers each have a five-second transfer deadline, and more than 32
  connections at once are closed unanswered. Network.framework was the other
  candidate; it would have dropped the peer-uid check and any say over
  close-on-exec. Close-on-exec is set right after `socket`/`accept` (Darwin
  has no atomic form for sockets), so an agent forked in that instant can
  inherit one descriptor; ownership is the lock, not the socket, so even
  then a restarted Temple serves.
- `sessions search` is ⌘K's ranking (`SessionRowSearch`) over the open
  sessions with rows, then any tab without one whose title has the term.
  `history search` is History's own match: title, folder, branch, last
  message, or an id prefix.
- Text output is a table, `*` marking the tab or project on screen; `--json`
  keys and enum values are snake_case (`resume_command`, `updated_at`,
  `"status": "in_temple"`; camelCase keys and `in-temple` until 2026-12,
  renamed once with no shim, since nothing outside the repo read them;
  text tables keep their own words), dates ISO 8601, and a pending session's `id` is `null`. One
  encoder strategy at the command line's output names every key, from the
  Swift names; the socket uses the same names since protocol 5 (amended
  2026-12-14). Exit
  status: 0 done, 1 failed or refused (the message on stderr), 2 usage.
- Requests and responses both carry the protocol version, read before
  anything else; any other version is refused in either direction, not
  guessed at. Old versions, when there are any, get adapters on purpose.

**Amended 2026-12-14: `sessions.focused`, and protocol 5.**
abra, a dictation app on this Mac, cleans up what you dictate into a
session, and to spell its words right it asks Temple which session you are
typing in. It is the socket's first reader besides the command line.

- **`sessions.focused` is the session whose terminal has the keyboard.**
  Temple must be the active app and that terminal its key window's first
  responder: with ⌘K, the find bar, a sheet or a sidebar field holding the
  keyboard, or an overlay up, the answer is `not_found`, so a helper never
  pairs your words with a terminal they are not going into. It takes no id
  and no host, and refuses either: it can only read the terminal that has
  your keyboard, while it has it.
- **The answer is the session as `sessions ls` gives it**, plus the
  transcript the engine has verified for it (a session on this Mac only),
  not read again to answer: nothing here acts on the file, and a reply that waited on the
  disk could arrive after a helper stopped listening.
- **`screen: true` adds `screen_lines`**: the non-blank lines the terminal
  shows, top to bottom, trailing spaces trimmed (the visible rows of a
  soft-wrapped line come back joined). There is no line count or size to
  ask for: a screen is a few kilobytes, a count means something different
  in every window, and the budget a helper spends on it is its own. Temple
  bounds it at 64 KiB for the socket's sake, keeping the newest lines.
- **What it exposes.** Before, nothing on this Mac could read what a
  terminal showed and never saved: a token printed in a host tab, a secret
  an agent echoed. Now any process running as you can, for the terminal
  that has your keyboard, while it has it, and only by asking for it. Accepted:
  such a process can already read every local transcript, and reach your
  hosts with your keys and read theirs.
- **No `temple` verb.** It is for a helper beside Temple, not for a person
  at a prompt.
- **Protocol 5: the socket speaks snake_case.** With a reader besides the
  command line, its names follow the rule for names clients see: every key
  and value is snake_case (`exit_status`, `not_found`) and dates are ISO
  8601, written and read in one place (`ControlProtocol.encoder` and
  `decoder`), so `--json` and the socket agree. Nothing outside the repo
  read the old names (abra had not been released), and the command line
  ships inside the app, so the bump costs only the usual "quit and reopen
  Temple" when an update replaces a running copy.

## ADR-035 — The usage meter keeps the token it read
**Date:** 2026-10-15 · **Status:** Accepted (amends ADR-022)

ADR-022 assumed one "Always Allow" on the refresh control would make every
later poll silent. usage.log says it does not last. Every mid-run loss of
access (2026-10-02 09:38 and 17:35, 10-05 17:02) came within minutes of the
token's own expiry, which is when Claude Code refreshes it and rewrites the
item through `/usr/bin/security`; after the rewrite Temple is off the
item's access list and `security`, the writer, is still on it. Every launch
after a rewrite starts the same way. And each click cost two dialogs: the
click's read was allowed (a one-time "Allow" is spent by that read), the
next poll seconds later read the Keychain again and was refused, and the
user clicked again.

**Decisions.**

- **Unattended polls reuse the token the last lookup found** until it is
  within five minutes of its own expiry or the endpoint says 401. A 401 on a
  reused token reads the store at once (the CLI has usually refreshed it);
  a token the store still holds after a 401 is not sent again, and a refused
  token is never kept, so a new sign-in is still seen by the next poll. The
  token lives in memory only, and is never logged.
- **A token with no recorded expiry is kept for an hour at most.** Claude
  Code always writes one; without it nothing else says the token went
  stale, and an hour bounds how long an account change can go unseen by the
  polls, at the cost of one Keychain read an hour.
- **The click never reuses, and replaces what was kept.** It is the user
  asking for now, and a new sign-in must not wait out the old token's
  lifetime. What it reads is kept; a click that reads nothing (denied, no
  credentials) leaves nothing kept, so a token from before an account change
  does not carry on in the polls behind a click that could not find the new
  one.

What this does not fix: Claude Code's rewrite still drops Temple from the
item, so after a token refresh the next read can still need a prompt. It
now needs one at most once per refresh, not twice per click, and not on
every poll after a one-time "Allow". Why the rewrite drops Temple is not
established: Apple's `security` source calls `SecKeychainItemSetAccess` on
`add-generic-password -U` only when `-T` or `-A` is given, and Claude Code
passes neither. The timing in the log is the evidence.

**Considered and rejected: reading through `/usr/bin/security` where the
item already trusts it.** The item always trusts the tool that writes it,
so running `security find-generic-password -w` when the access list let it
decrypt and the keychain was unlocked would have read without Temple
needing a grant. Two reasons against, from review:

- It cannot be made prompt-free. The access-list and lock checks and the
  child's read are separate operations; the keychain can lock or the item
  be rewritten between them, and the process-wide interaction switch that
  keeps Temple's own reads silent does not reach into the child — so an
  unattended poll could still raise a dialog, attributed to `security`,
  and a deadline only bounds how long Temple waits once it is up. (Also
  found: matching trusted applications by path drops the code requirement
  the entry actually stores.)
- It sidesteps the user's choice. A Keychain approval is consent given to
  the app that asks; reading through the tool Claude Code trusted for
  itself takes the secret without that consent. Temple reads with its own
  identity, silently where it has been allowed, and asks only on the click.

---

## ADR-036 — Sessions on another machine, through the user's own ssh
**Date:** 2026-10-16 · **Status:** Accepted; amends ADR-010, ADR-029 and ADR-034; revised 2026-10-18 (close a wrong link as any tab, with no undo; Discard never stops; Remove asks; the launch notice after a quit); shipped in v0.6.0; revised 2026-10-26 after the remote audit (a restored chip's close asks; an archived active tab restores inert; the command line's open reconnects; notices take turns; ⌘T keeps the tmux rule; a failed connection is reattached on Temple's own); revised 2026-12-01 (a new tab takes the host's environment as it is now); amended by ADR-061 (`temple sessions new --host` starts a session on a host; a tab's ssh runs with `EscapeChar=none`, so a pasted `~.` can't end it, and `~?`/`~.` no longer reach ssh; `close --force` on a working host tab detaches it whether or not its connection is up). Detail, review history and the as-built notes: [designs/remote-ssh.md](./designs/remote-ssh.md); amended by ADR-068 (a host that restarted ended its sessions; one that isn't answering is asked for as long as it is enabled)

The owner's goal, verbatim: "I have a remote machine that runs Claude and
Codex. I want to connect to it and run from that machine." What matters is
creating and working in sessions on a host, and reopening the ones Temple
created there; finding sessions Temple did not start is not a requirement.
The hosts are Linux boxes behind `~/.ssh/config` aliases. Remote is an
experiment: everything it adds must be deletable without touching core
rows ("Removing remote", below).

**Decisions.**

- **The user's own ssh, never a credential.** A tab runs the user's `ssh`
  with a PTY. Every other question to the host is a short non-interactive
  query (`BatchMode`, a deadline). Only a tab or Test connection creates a
  ControlMaster. An ordinary query (`.query`) rides the master when one is
  up and otherwise makes its own `BatchMode` connection, which can never
  ask anything; a query that must use the exact connection a tab was
  planned on (`.overMaster`: staging a launch, the Test connection's checks)
  rides that master or fails, and never connects on its own. The master's
  socket lives under the state directory, keyed by the state directory and
  the connection as `ssh -G` resolves it. Temple never sends `-O exit`;
  masters expire through `ControlPersist`.
  Hosts come from `~/.ssh/config` (read-only, enabled per alias) or are
  added in Settings as `-o` options on the command line, never a generated
  config file (`-F` would drop the system config). Temple never writes ssh
  config, and never passes a password, `-i`, `StrictHostKeyChecking`,
  `UserKnownHostsFile` or `IdentitiesOnly`; an identity file is a path the
  user typed. Test connection is a terminal sheet where ssh asks what it
  asks, then checks by execution: `claude`, `codex`, the exact tmux chain
  the launch sends (run detached, on a throwaway socket), and logind's
  `KillUserProcesses`. An attached client under Temple's `TERM` is proven
  by the Linux acceptance, not by the sheet. Every command line is
  a short fixed bootstrap; programs travel on stdin and launches are staged
  on the host first (macOS ssh's mux fails requests near multiples of
  8 KiB).
- **One remote environment.** One bounded query reads the login shell's
  `PATH`, `CLAUDE_CONFIG_DIR` and `CODEX_HOME`, framed so rc output is
  discarded; the probe, the launch, tmux, the pane and every transcript
  read use it, and the pane is told each value explicitly. The login
  environment is cached in memory per connection and never persisted;
  what a pane actually ran with (its config root, its Codex home) is run
  evidence and is persisted with the run.
- **A new tab takes the host's environment as it is now** (revised
  2026-12-01). tmux gives a pane its server's global environment, a copy
  of whatever the server started with, possibly weeks earlier; a revoked
  `CLAUDE_CODE_OAUTH_TOKEN` exported by a host's `.zshenv` reached every
  new tab that way. So each creation asks the login shell for all its
  exports (the same bounded query), applies them to the tmux client
  (keeping the launch's PATH), sets `update-environment '*'` and unsets
  every global name in the queue before `new-session`: a new pane has
  exactly the creating client's environment. A login shell that does not
  answer in time leaves the tab with ssh's environment. Rejected:
  restarting Temple's tmux server (it would end every running session),
  and refreshing a list of known names (it misses the next variable). A
  running pane keeps its environment; nothing outside a process can
  change it, so a tab started with a stale value is stopped and resumed.
- **The keep-alive is a hidden tmux server of Temple's own, `tmux -L
  temple`.** tmux 3.2 or newer; configured in the same command queue that
  creates the session, with `-f /dev/null`: no status line, no prefix,
  mouse on, 50,000 lines of history. The first open of a run creates its
  session (`new-session`, never `-A`); every later open only attaches. The
  pane enters the folder, records `ok` with its canonical folder (`pwd -P`),
  its pid and start time and the server it runs on, then `exec`s the agent,
  so evidence comes only from a created pane and pins the server every
  later query asks. Temple never touches the user's own tmux server, never
  `kill-server`s its own, and `kill-session`s only a name built from one of
  its handles. Scrollback belongs to tmux: the wheel scrolls tmux's
  history, the first key returns to the prompt, and `⌘F` stays libghostty's
  (ADR-016) over what the tab has shown since it connected, as the find bar
  says. shpool is the runner-up behind the module's `KeepAlive` protocol.
- **The row is still the session; the run is remote-only.** A run is one
  agent process under one tmux session, keyed by a handle Temple mints,
  in remote-owned storage. A Claude run joins its row before it spawns
  (Temple mints the id, ADR-008). Nothing remote-specific enters
  `session_state`: the row id stays the CLI's id, and `host` (ADR-029) is
  the only host-aware column.
- **Only a positive absence ends a run.** Liveness is `has-session` on the
  pinned socket. Only tmux's own `can't find session: <name>` for that name
  is absence; no server, a missing socket, a transport failure or a deadline
  are unknown. From unknown every open only attaches, and the way out is an
  explicit button, **Resume anyway** (or **Start a new session** for a Codex
  session with no id yet), whose copy says the original may still be
  running and how to stop it on the host. Repairing a lost socket is
  deferred until it is seen in practice.
  A connection that failed is reattached on Temple's own (revised
  2026-10-26: the tab had waited for a click). A recorded ssh status of
  255 makes the tab eligible; it does not name the cause (a transport
  failure, the master gone and an escape such as `~.` can all give it, and
  a sleep or a network change may leave the client connected), and a tmux
  detach exits cleanly and stays Disconnected for the person. Eligible,
  the host's answer decides. "Present" reattaches at once. "Unknown" (the
  host unreachable, or its server gone, as after a reboot) is checked
  again on a bounded schedule of about 34 minutes plus query time; a wake
  or a usable network path restarts it (watched only while a host is
  enabled), at most once every 30 seconds; when it ends the tab stays
  Unknown with Reconnect and Resume anyway, and is never resumed on its
  own. "Absent" ends the run under the exit rules above. A reattach that
  finds the run already ended, an automatic attach that finds it absent
  within the early-exit grace, or a later check that finds it absent
  closes an identified session's tab and says so in the sidebar ("Temple
  closed the tab for <session> because it is no longer running on
  <host>."), one line per host merged as sessions come; one session's line
  has Open session (the session's ordinary open) while its row is there,
  several have Dismiss alone, and a session opened again is taken out. An
  agent that finishes later closes its tab as before, with no line.
  Temple's own attach is bound to the run the tab was in (`reattach`, a
  reservation of that handle alone: never a creation, a resume or a newer
  run; a run that ended meanwhile is that same end, one dismissed or no
  longer tracked leaves the tab Unknown, saying Temple no longer tracks
  it, with no reattach on its own) and is not a person's open (nothing
  unarchives, no `last_opened_at`, no touch); a pending Codex tab
  identified meanwhile is joined and reattached the same way. A person's
  Reconnect is bound to the run too (their open, with its activation):
  from the band's Reconnect, the sidebar or the command line alike: it
  attaches, or a run proven ended takes the ordinary open (which may
  resume), or a run no longer tracked leaves the tab Unknown; it never
  creates while the run is not proven ended (Resume anyway is the way
  out). Temple stops trying on its own when an automatic client ends
  before any sign of life, or when three in a row each lived under a
  minute; a person's Reconnect clears that. A Stop out for the run owns
  the tab from the moment it is chosen (an open or a verdict that answers
  later changes nothing); a person's open, a close, retiring the host
  (nothing reattaches through a host's replacement) and the quit end the
  schedule. The status itself: the terminal reports `login`'s exit, not
  ssh's, so the tab's command is the user's ssh behind a fixed `sh` line
  that writes ssh's status to `<state dir>/ssh/exit-<handle>-<attachment>`
  (one file per client, cleared when the client is planned, consumed by
  the one read at its end). A client Temple ended itself never authorizes
  a reattach, and no recorded status means none either.
- **Close means what it means locally; nothing is stopped later.** The
  tab's activity gate decides, as for a local tab, plus an early rest rule
  for tabs on a host only (⌘W and the CLI take a running tab there as at
  rest when its agent has received nothing since it started and its title
  is quiet; a local tab keeps the settle timer's reading, as before
  remote). Idle: Stop, at once and without a
  prompt. Working: "<agent> is running on <host>." with Detach (the
  default), Stop and Cancel. To stop, Temple first ends its own tmux client
  on this Mac (the tab's ssh) and waits briefly for the session's attached
  count to reach zero; then one tmux command queue on the host checks that
  the session exists and that no client is attached, and kills it in the
  same queue, or prints `temple-not-killed`. A successful answer without
  the marker is the end evidence; the marker means another terminal is
  attached; no answer means unconfirmed. A stop Temple could not carry out
  and confirm at that moment leaves the session **left running**: the tab
  closes with one notice (an explicit Stop from the working prompt keeps
  the tab, saying why in its band, until it is closed again), the reason
  is on the run, and a row waits in
  **Running sessions on <host>**
  with Open (or Show tab) and Stop, and Dismiss on a flagged row (it clears
  the flag; the session keeps running either way); the sidebar's "N
  sessions you closed are still running on <host>." line shows once per
  flag, one line at a time: a line that arrives while another shows (a
  second host answering at launch) waits its turn, and a line, shown or
  waiting, counts a run no more once its stop is confirmed or a tab here
  attaches to it (a line left with nothing goes). Stopping a working agent from that sheet or a row's menu asks
  first; one waiting for input stops at once. There is no deferred
  stop, sweep, lock or retry: two review rounds found that any kill decided
  after the fact needs idle evidence Temple cannot get remotely. Temple
  never stops anything without a live user action.
- **Quit stops nothing on a host and never waits on one.** The question in
  `windowShouldClose` counts local working agents ("An agent on this Mac
  is still working.") and adds "Sessions on <host> keep running; their tabs
  reconnect when you open them next launch." Inside the existing
  3 s drain every live client of a tab on a host is detached (no exit
  input, which tmux would deliver to the agent), working or idle (owner,
  round 2: an idle stop at quit could only be decided from the settle
  timer's reading, which can take a long, quiet tool call for idle). Every
  run, pending Codex ones included, is left as it is and comes back as a
  tab next launch, where closing it stops it: a chip not yet opened that
  run, of a session whose run is not Ended, asks first ("may still be
  working", since nothing has said), Detach leaving the run and Stop
  stopping it by row with no client attached; the command line refuses
  such a chip without `--force`, which removes the chip and stops nothing
  (revised 2026-10-26: closing the chip had removed it and left the run
  running, unlisted until the next launch). That stop, its lookup of the
  run included, is one owned stop from the moment it is asked for, so a
  quit lets it run inside its window. A creation the quit (or a Detach)
  catches before its launch reached the host is recorded failed, and one
  that may have run unproven, as a Cancel or Stop records it, so the next
  open creates again or attaches, never attaches for good to a session
  that never existed. Each run whose tab was
  connected is flagged `detached at quit` (a left-running reason in the
  remote store, no migration), so the next launch says once, for a host
  that answers, how many sessions from before the quit still run there and
  are not open in a tab (cleared by attaching, Running sessions… or ×). Only a stop a close started
  before the quit runs inside the window; one unacknowledged at the
  deadline is left running (`quit deadline`). Remote store writes share
  the engine barrier's 2 s. So agents on hosts outlive Temple, by design.
- **Temple never discovers or stops a session it did not start.**
  Sessions on <host> lists the runs Temple tracks, each asked about on its
  own pinned server; the private server is never listed. There is no remote
  catalog: History's on-disk lane lists nothing for a host, and nothing on
  a host can be imported.
- **Codex identity: the pane's own process, else the user's word.** Codex
  mints its id, so a new Codex session on a host is pending (a tab or a chip,
  reopenable and restorable by handle, never a fabricated row) until
  identified. Temple adopts on its own only when the process the launch
  `exec`ed (pid and start time verified, tmux's `#{pane_pid}` agreeing)
  holds exactly one rollout open for writing under the run's Codex home,
  whose header id is its file name's and whose `cwd` is the run's folder.
  Any other writer (a child, a launcher's native binary, Codex's shared app
  server, which writes every rollout by default) proves nothing. Then the
  candidates by folder and time on the host's clock decide. Exactly one,
  for a connected tab that was typed into and never asked about: Temple
  says yes on its own (owner, round 2), through the yes's exact path
  (`confirm`, a claim `how: .automatic`, the same recheck, uniqueness and
  core join; a run that ended meanwhile concludes as a yes does). The only
  addition is a display-only note in the tab, "Linked this tab to
  “<first prompt>”, the only Codex session started in this folder since
  the tab opened.", and a wrong one is closed as any tab is (owner's
  decision, 2026-10-18: no undo in the tab; the row, a real session on the
  host, stays until a person archives it; feedback decides whether an undo
  returns). "Asked" is the question shown this launch, or any declined
  candidate for the run, which the claim's own transaction checks, so a
  decline holds across relaunches. Nor while another new Codex session
  Temple started on the host in the same folder is still unidentified and
  running (its window overlaps; the lone candidate may be the other's; a
  folder not yet resolved counts as the same, resolved ones compare by
  bytes), checked again in the claim's transaction over every run on the
  host.
  Two or more, an ended tab, or once asked: the tab asks, **Yes, that's it** or **Not this one**, declined
  ones never offered again. A
  claim is unique per host before the core join, and core's refusal
  (`hostConflict`, `agentConflict`) is shown. Temple passes no
  `--no-daemon` (AGENTS.md: no opinion on how a CLI runs); the Hosts card
  says that with it in Codex's arguments, Temple identifies the session on
  its own.
  A host without `/proc` is question-only. A pending session's own
  lifecycle: closing it while idle checks its identity once more, then
  stops it; identified, the tab closes (at once, while the stop is still
  out: it never becomes a resumable tab a save, or the quit's, could
  restore and resume after the stop); unidentified and typed into, the
  tab stays with "Codex ended on <host> before Temple learned which session
  this was." and
  the question, **Start a new session here** and **Remove from Temple**
  (Discard: one meaning, a session that is not running; it never stops
  anything, and its link says whether the row is removed or archived);
  never typed into,
  Temple stops tracking it. Quit treats pending runs like any: detached,
  left running, back as chips next launch. A saved tab whose row is
  archived (a link to an archived row keeps the archive) restores inert
  even when it was the active one: the launch opens it for nobody, since
  an open is what brings an archived row back. Saying yes to an ended session
  records which session it was and closes the tab, as a local exit does;
  its row is the way back, and nothing launches until asked.
  Claims are made unique per host by a partial unique index on claimed
  runs (`runs_claim`), so a session's later resumes may share its id.
- **Enrichment by known id; a transport failure is never absence.**
  `RemoteSessionSource` locates a row's transcript by id under the root its
  latest run's pane recorded (the login environment's for a row with no
  run), and reads it framed and budgeted, through the engine and
  `FactPersister` like any host. Its listing is never complete, it has no
  change stream, folder evidence is unknown, `proveAbsent` is unproven,
  `adopt` is inconclusive (identity is the run store's) and `catalog` is not
  offered. After three transport failures a breaker spawns nothing for ten
  minutes; an explicit open gets through once. So a remote row is never
  `confirmedAbsent`, dimmed, tagged "No transcript" or archived by Temple
  (ADR-030 applies unchanged and never fires); only a person archives one.
- **Paths: byte-exact at the remote boundaries, `String` in core.** Every
  comparison of remote paths in `TempleRemoteHost` (roots, listed files,
  hints and their stats, store containment, Codex homes, the identity
  check's folders, declined and seen rollouts, suggestions) is on
  `RemotePath`, equal by UTF-8 bytes, because a Linux host keeps
  precomposed and decomposed spellings apart. Fields stored as text in the
  run store keep their bytes and are compared as `RemotePath` when read. Core's `TranscriptLocator` and `TranscriptCandidates.assign` keep
  `String` equality: APFS folds the spellings (measured), and locally one
  file reaches core from enumeration, FSEvents and stored hints, where byte
  equality would split it. On a host the residue is one candidate where a
  session's file sits in two spellings of a folder neither agent writes
  (Claude's folder names are ASCII); it is read by its own bytes and
  identity verification decides, so the cost is at most a missed fill.
- **remote-state.sqlite, and no core schema change.** `TempleRemoteHost`
  owns `remote-state.sqlite` in the state directory, with its own migrator
  (`r1-runs` to `r5-input`): `runs`, `declined_candidates`,
  `remote_project_state` (a host's project archive and order). A run
  persists its evidence: the pane's folder, pid and start time, the pinned
  socket path and server, the config root and Codex home it ran with. The
  host list is the user layer, `temple.settings.remoteHosts`, through
  `TempleState.settingsDefaults`. Memory only: test results, the login
  environment, `ssh -G` resolutions and the breaker. On this Mac the
  masters' socket files live in `<state dir>/ssh/` (or a short fallback
  under `$TMPDIR` or `/tmp`). On a host Temple writes `~/.temple/launch/`
  (records and staged launches, checked private before every use), the
  `-L temple` socket, and short-lived `umask 077` temporary files under
  `$TMPDIR` for the environment query and transcript reads
  (`temple-env.*`, `temple-read.*`, removed on exit); Test connection's
  tmux check uses a throwaway socket it kills. Core migrations
  still end at `v12-archive-provenance`. A restored tab's host is its row's
  host (ids are globally unique), a pending Codex tab restores from `runs`,
  and `open_tabs` positions are numbered per path across hosts, so
  `v13-project-host` is not needed: it stays reserved and unused. The two
  files are not one transaction; a remote archive mask left out of step by
  a crash is rewritten by the next Restore or Undo (accepted).
- **One module, one import, no flag.** `TempleUI` imports
  `TempleRemoteHost` only in `Sources/TempleUI/Hosts/RemoteHost.swift`
  (`ModuleBoundaryTests`), and the remote tab logic is
  `RemoteTabController`, behind thin seams in `OpenSessionsModel`. Remote
  is invisible until a host is enabled (owner, round 2; the
  `temple.feature.remoteHosts` flag it replaced is ignored): with none the
  registry holds this Mac only, no ssh config is read until Settings'
  Hosts card is shown, nothing is spawned, no remote store is created, and
  no remote UI appears but that card. Remote UI appears for an enabled host
  only, and nothing remote changes a local tab's behaviour or looks.

**Amends ADR-010 for remote hosts:** *an agent on another machine is not
Temple's child process. Closing its tab still ends it when it is idle, as
locally; an agent that is working is detached, not killed, unless the user
chooses Stop; and an end Temple could not carry out and confirm at that
moment is recorded as left running and listed for the user, never performed
later on Temple's own initiative; quitting Temple stops no agent there,
working or idle.* The tab's ssh is a tmux client, and its exit proves
nothing about the agent. "Quit never orphans an agent" holds for this Mac
only.

**Amends ADR-029:** its "What remote needs" no longer includes
`v13-project-host`; the interim rule that a restored chip takes its host from
its row is the rule; a host's project archive and order persist in the
remote store, not in memory. The ssh launcher does relay the folder: the
pane's `ok` record is its `.directoryEstablished`, `tab`-sourced and
replacing what was there, so the pane's folder takes precedence. A
transcript on the host may still fill a row whose directory is NULL (an
imported row, or one from before its first pane report), through
`FactPersister` like any host's fill.

**Amends ADR-034:** `temple sessions close` on a session working on a host
is refused; `--force` detaches it and never stops it. `sessions new` starts
sessions on this Mac only; the command line lists, opens and closes remote
rows because it reads rows.

**Removing remote.** Code: the `TempleRemoteHost` module,
`Hosts/RemoteHost.swift`, the Hosts card and its Test connection sheet, the
host rows in `⌘N` and the launcher, `RemoteTabController`.
Storage: `remote-state.sqlite`, the `temple.settings.remoteHosts` key, and
the socket files in `<state dir>/ssh/` and the fallbacks for a long path,
`$TMPDIR/temple-ssh-<uid>/` and `/tmp/temple-ssh-<uid>/` (masters expire on
their own). Agents still on a
host are not stopped by removing anything, and must not be stopped silently:
Running sessions on <host> before an uninstall, per session Stop; or on the
host, `tmux -L temple ls`, `tmux -L temple kill-session -t temple-<handle>`,
`tmux -L temple attach -t temple-<handle>`. Core rows a user keeps stay
(History's In Temple, search, rename, archive) and open to "<name> is not
in Temple's hosts, so this session can't open. Add the host in Settings."
Removing a host asks first when sessions Temple started still run there:
leave them running (out of Temple's reach until the host is added again)
or stop them, then remove; a stop that fails keeps the host. `open_tabs` and `project_state` never changed, so nothing
migrates back. What stays in core by design: `host` in `session_state`,
`HostID`, `ProjectKey`, and the `HostSessionSource`/`HostLauncher` seams.

**Out of v1, said so:** a host without tmux 3.2 (Test connection says so,
and, one rule everywhere, it leaves the launcher and ⌘N, is greyed in the
`+` menu, the folder sheet won't start and ⌘T starts nothing there); tmux before 3.3 has no OSC 52 passthrough and
no colour reports (Codex there uses its default palette); importing or
listing sessions Temple did not start; per-host arguments (Settings'
arguments apply on hosts too, `--dangerously-skip-permissions` included, as
the Hosts card says); the usage meter and Reveal in Finder; routing `⌘F` to
tmux; non-Linux hosts beyond a tested BSD fallback. Known gaps: Claude on a host must be logged in there (the per-box status
is the design doc's acceptance checklist, optional coverage, not a gate);
every unarchived remote row with a transcript costs one read at startup.

**Rejected:** sshfs (ADR-030 cannot prove anything on a network volume), a
bundled ssh library, a generated ssh config, a Temple-shipped helper daemon,
dtach and abduco (no screen on reattach), mosh, and screen; adopting a Codex
rollout by folder and time, or by uniqueness of a match, without saying so
(Temple's own yes to a lone candidate is said in the tab);
deferred stops of any kind; stopping anything at quit; listing the private server's sessions as "Not in Temple";
`open_tabs.host`; Temple passing `--no-daemon`; a byte-exact core locator.

---

## ADR-037 — Keyboard shortcuts follow the Mac apps people come from
**Date:** 2026-10-19 · **Status:** Accepted

Temple is for developers, so its keys should be the best of the two places
they come from: the browser (Chrome) and the editor (Cursor, VS Code). An
audit of every binding against Safari, Chrome, Terminal, Xcode, Finder,
Cursor, VS Code and Ghostty (`ghostty +list-keybinds --default`, the terminal Temple
is built on) found Temple alone in using `⌘⇧[` / `⌘⇧]` for something other
than tabs, with no key at all that steps through tabs in order. The keys a
user leans on daily (`⌃⇥`, `⌘P`, `⌘T`, `⌘W`, `⌘⇧T`, `⌘K`) already matched
and are unchanged.

**Decisions.**

- **`⌥` means "the other agent".** `⌥⌘T` starts the non-default agent in
  the active project, `⌥⌘N` opens the picker for it (was `⌘⇧N`). `⌘⇧T` is
  Reopen Closed Tab in every browser, so the T variant could only take `⌥`,
  and one modifier for one idea beats `⇧` on N and `⌥` on T. `⌥` is also
  macOS's own alternate-command modifier (`⌥⌘W` Close All, `⌥⌘H` Hide
  Others). With no active project, `⌥⌘T` opens that picker: `⌘T` falls back
  to the launcher, which starts only the default agent.
- **`⌘⇧[` / `⌘⇧]` step through tabs**, the strip's chips in the order shown,
  wrapping; projects move to `⌥⌘[` / `⌥⌘]`. `⌃⇥` stays the most-recent
  switcher (VS Code's reading of it), so tabs have both an order key and a
  recency key.
- **`⌘9` is the last session tab**, as in Safari, Chrome and Ghostty;
  `⌘1`–`⌘8` are positional. Both count the active project's session tabs
  only, as before; the bracket walk includes History and Settings, because
  it follows the strip as drawn.
- **`⌘⇧P` also opens the palette**, Cursor's and VS Code's command palette
  key, beside `⌘K`. `⌘P` stays the project switcher, the editors' "go to"
  key. It is not Print: Temple has nothing to print.
- **Every global binding checks `⌃` and `⌥` itself.** `charactersIgnoringModifiers`
  drops both, so the key monitor answered `⌃⌘F` (the system's Enter Full
  Screen) with the terminal's find bar, and would have answered `⌥⌘T` as
  `⌘T`; `⌃⇥` likewise answered `⌃⌥⇥` and `⌃⌘⇥`. No `⌃⌘` chord is
  Temple's; the only `⌥⌘` chords are the ones above. A switcher that is
  up owns every key until it closes, which is focus, not a binding.
  Caps lock without `⇧` is the plain key. The bracket chords match the
  character the layout gives, as the menu's key equivalents do, not the US
  key position (on a German layout that key is `+`).

**The agents' keys come first.** Audited 2026-10-19 against Claude Code
2.1.304 ([interactive mode](https://code.claude.com/docs/en/interactive-mode),
[keybindings](https://code.claude.com/docs/en/keybindings),
[fullscreen](https://code.claude.com/docs/en/fullscreen#clear-the-conversation))
and Codex 0.163.0 (built-in defaults in
[`codex-rs/tui/src/keymap.rs` at 0910087](https://github.com/openai/codex/blob/0910087/codex-rs/tui/src/keymap.rs)).
By default they bind `⌃` letters (`⌃R` history search, `⌃T`, `⌃O`, `⌃G`, `⌃L`,
`⌃K` / `⌃Y` kill and yank, `⌃B`, `⌃S`, `⌃/`, `⌃]`), plain `⌥` (Claude Code
`⌥P` model, `⌥T` thinking, `⌥O` fast mode; Codex `⌥R`, `⌥,` / `⌥.` effort,
`⌥B` / `⌥F` / `⌥D` words), Esc and Esc Esc, `⇧⇥` (Claude Code's permission
modes) and `F2`, `F3`, `F4`, `F8`, `F9` (Codex). Their only `⌘` keys are `⌘K` (Claude Code:
clear, the same as `⌃L`), `⌘C` / `⌘V`, and `⌘←` / `⌘→` / `⌘⌫` (Codex; the
terminal turns those into `⌃A` / `⌃E` / `⌃U`, which both honor). Neither
binds `⌃⇥`. So while a terminal has the keyboard Temple's global shortcuts
are `⌘` chords and `⌃⇥` / `⌃⇧⇥`, and nothing else. That avoids every
audited default except one deliberate override: `⌘K` stays the palette, and
inside an agent `⌃L` does the job (Claude Code: a full redraw keeping input
and conversation; Codex: `clear_terminal`). It cannot rule out a clash
with a default added later, or a user's own `cmd` binding in Claude Code's
`keybindings.json` (honored only where the terminal reports ⌘); keeping
Temple off plain `⌃` and `⌥` keeps that surface to `⌘`.

**The left `⌥` is Meta.** Temple's terminal config set no
`macos-option-as-alt`, so `⌥P` typed `π` and the agents' Meta shortcuts
were unavailable (Claude Code's `⌥T` is documented to work without Meta;
`⌥P` is documented to need it). `macos-option-as-alt = left` makes the left `⌥` the
terminal's Alt and keeps the right one for `⌥`-characters, which non-US
layouts type with it. In an embedder the line alone does nothing:
`GhosttySurfaceView.keyDown` now asks the core which modifiers shape the
text (`ghostty_surface_key_translation_mods`) and composes from an event
without the `⌥` it takes, and `NSEvent.ghosttyMods` sends the side bits
(`GHOSTTY_MODS_ALT_RIGHT` and kin), without which both `⌥` keys are
"left". A key that ends a composition (a dead key, an IME preedit) now
sends the committed text bare, with no key or modifiers, so a right-`⌥`
dead key finished with the left `⌥` gives "é", not Alt-E. All three are
ported from Ghostty's macOS app. Not a setting yet: the
shipped default until someone needs the other one.

The menu bar and the `⌘/` card follow: Window ▸ Show Previous / Next Tab,
File's other-agent items, Refresh retitled on Settings (where `⌘R`
already worked under a greyed item), and a History section on the card for
the keys that page owns. A cold read (docs/copy-review.md) then named both
agents in File's items and on the card, where "New Session" beside "New
Codex Session" and "the other agent" left the default to be inferred, and
named what ⌘R checks on Settings ("Check for Claude Code and Codex Again"):
"Check Agents Again" read as the running sessions.

---

## ADR-038 — A row that was never a session is dropped, not archived
**Date:** 2026-10-26 · **Status:** Accepted; amends ADR-030

Six rows archived over a week with "6 sessions archived: no transcript on
disk". Each was a ⌘T closed before anything was typed: Temple had joined
the minted id as `created`, Claude Code writes a transcript only on the
first message, and the close that should have dropped the row never did.
The path that drops it (the tab's close, a fresh completed absence from the
owning engine, then `discardUnstartedCreation`) ran only for a tab that
was new *this run*: a tab that outlived a relaunch (three installs that
week) came back as a restored chip (`isResume`), and a chip's close was
not that path. The sweep then found a row idle a week with no transcript
and did what ADR-030 says: archived it and told.

**Decisions.**

- **The row decides eligibility; the tab only says nothing was sent this
  run.** `startedNothing` no longer requires a tab started this run. Its
  handler asks the row: Temple created it (`joined_via = created`) and no
  transcript was ever recorded for it (`transcript_path IS NULL`). Only
  then is the engine asked for a fresh completed absence, and only on
  that is the row dropped. A row with a transcript on record is never
  asked about, so a History open or a restored chip of a real session
  needs no transcript lookup when closed unused.
- **One boundary for both drops, named by membership.** The tab's close
  and the sweep delete through the same statement
  (`TempleDB.discardNeverStarted`): Temple created the row, no transcript
  was ever recorded for it, it carries none of a person's marks as they
  stand now (pin, name, colour, an open from History, a keep, an archive),
  and it is in no restorable tab; the sweep adds its idle cutoff. Both
  name the membership (`id, host, incarnation`) the absence was confirmed
  for: a row that left and joined again during the check is another
  session.
- **The close decides on durable state, and writes nothing that could
  change it meanwhile.** Closing or ending a tab the person never used
  this run — nothing submitted, and no terminal input (a key, committed
  text, a paste, a click delivered to the program) since its latest spawn:
  `unusedThisRun`, local and remote exits alike — touches nothing: no
  recency bump, because a touch dated after a person's restore would
  spend the keep, and such a close is not the person using the session.
  Input without Return keeps the touch (it may be the only record of that
  use) and protects nothing else. The handler writes this process's
  pending activity for the row, then reads the row from the database
  rather than from the overlay, whose view another process on the same
  file (the installed Temple beside a dev build) does not update; the
  whole boundary is read there and rechecked in the statement. The engine
  confirms absence for a `MembershipRef`, re-reading the row first, so a
  membership it still holds from before a leave and rejoin answers
  neither for the new one nor for itself (`confirmAbsence(_:)`; a row read
  that fails leaves the member as it was, which is why the statement's
  incarnation check stays). After the proof, a tab of the row open in
  this process (⌘⇧T while the check was out) keeps it, since another
  process saving its tab set replaces this one's rows in `open_tabs`.
- **The sweep drops what was never a session, with no notice.** Of the
  rows ADR-030's sweep would archive for a missing transcript, those that
  match the boundary above are deleted instead; the notice counts the
  rest, and folder-only evidence still archives. ADR-030 counted "ids
  that never got a file" among what it archives, so this is a change to
  it, not a gap in it: its "only reversibly" is for sessions, and there
  was nothing to restore here — Restore would have launched a resume of an
  id the CLI never wrote a conversation for, and ⌘W already dropped the
  same rows outright. The predicate is provenance plus the absence of a
  record, not proof that no conversation happened: `transcript_path IS
  NULL` says Temple never recorded a locator. The accepted edge is a
  `created` session typed into whose file was gone before Temple ever read
  it (Temple not running for the month the CLI's retention waits, or a
  deletion in between); its row held an id, a title and a folder, and
  nothing on disk to resume, and it is dropped rather than archived. No
  "input was submitted" marker is persisted to veto that case; the case is
  accepted.
- **Hosts.** A session on a host is never dropped today: `RemoteSessionSource`
  supplies no completed absence (ADR-036). A host that one day does must
  first settle live-run ownership — a remote tab's close or detach leaves
  its agent running, able to write the transcript after the drop — and
  "the tab's process is gone by now" is a local fact, not a general one.

**Amends ADR-030:** "archived, labelled, and come back when a person
restores them" gains "a row that was never a session is dropped instead,
and not counted in the notice".

## ADR-039 — A host's own Temple, and any session by id
**Date:** 2026-11-01 · **Status:** Accepted; amends ADR-036's "no discovery"

On this Mac, History is the door to every session: one Temple never saw is
imported or resumed from there. On a host there was no door at all: ADR-036
put discovery of sessions Temple did not start out of v1, so the owner's
everyday case (two Macs, each running Temple, each the other's host) was
still done by hand, with ssh, tmux and `claude --resume <id>`. Design and its
three review rounds: [docs/designs/open-existing-sessions.md](./designs/open-existing-sessions.md).

**Decisions.**

- **A host that runs Temple is read from Temple's own database, not from
  its session files.** History's page menu (**This Mac**, then each enabled
  host by name) reads that host's `temple.sqlite` once when the host is
  chosen and on Refresh: one ssh exec, `sqlite3` read-only, one
  transaction, a host-side watchdog at 2 s (under the other Temple's 5 s
  busy timeout), the answer written to a private file and sent only after
  the transaction ended. No session file is listed for it. This Mac's page
  is History as it was and contacts no host.
- **The other Temple's rows are evidence, never this Temple's decisions.**
  They are a third origin in History's projection, beside catalog rows and
  members: no transcript evidence, no absence, no catalog completion.
  `RemoteSessionSource.catalog` and `complete` are unchanged. Only its own
  sessions (`host = ''`) are listed; one it runs on a third host is
  reachable by id only.
- **Import brings the other Temple's name and colour, and Undo still
  works.** The join writes them only when it makes the row, in the same
  transaction, and returns a receipt; `TempleDB.leave` compares against the
  receipt's marks instead of requiring none. No title, folder, pin or
  archive is copied. An Undo earned survives the host being edited or
  removed; its Redo, which imports from the host again, does not.
- **What was read is bound to the host's configuration.** A host edited,
  removed, or removed and added again drops its listing and every pending
  action taken from it.
- **Open a session by id**, on This Mac or a host: id and host, then Open.
  The agent and folder come from a lookup of that one id
  (`HostSessionSource.lookup`), confirmed by a read; the agent is asked only
  when both agents have the id, the folder only when the transcript records
  none. "No session" is said only when every store was listed to the end;
  a host that didn't answer, or a store that couldn't be listed, is never
  "not found". Entry points (owner, after trying it): File ▸ **Open Session
  by ID…**, the same link on History's page for This Mac and for each host
  and on its problem lines, and a whole id pasted into `⌘K`. **Host**
  defaults to This Mac (a host's page presets that host) and is hidden with
  no host connected; one machine is asked at a time, never every host at
  once. Not in the launcher or `⌘N`.
- **Nothing launches that Temple couldn't record.** Both doors hand a
  `ResumeRequest` to the tab model; a member's own folder wins, and any
  launch, these and the existing ones, needs a join that succeeded (a
  failed write used to slip past the conflict-only check).
- **Two places at once is allowed.** "In a tab on <host>" says the other
  Temple has a saved tab; opening it here says so once in the tab, and is
  never refused.

**Rejected.** Listing a host's session files over `find` (a remote catalog,
still out); reading the other Temple through its `temple` CLI (needs the CLI
on a non-interactive PATH, and the database is additive by rule, so a fixed
column projection from v10 reads every later build); copying the other
Temple's title (a NULL-only fill would freeze it); probing hosts to decide
which to list in the menu.

## ADR-040 — A zoom resizes the terminal once, when the window lands
**Date:** 2026-11-14 · **Status:** Accepted

Zooming the window with Claude Code open looked jarring: the text was
rewritten under the animation. Measured: `performZoom` is a synchronous
live resize of about 350 ms that hands the terminal view 21 sizes, each
went to `ghostty_surface_set_size`, and libghostty resizes the pty at most
every 25 ms, so the agent got about ten SIGWINCHes and redrew its whole
screen on each. Fill is a live resize too, asynchronous, of 42 sizes.

**Decisions.**

- **A live resize the window animates by itself holds the grid.** Decided
  when it starts, from the event that started it: a single-click drag of an
  edge follows the pointer and reflows live, as every Mac terminal does;
  anything else (a double-click on the title bar or an edge, Window ▸ Zoom,
  Fill, a window button, and tiling, which is not measured) is an animation, and the surface keeps its
  grid until the resize ends, then takes the landed size once, a run-loop
  turn later because SwiftUI lays the view out again after it ends.
- **Nothing extra is drawn meanwhile.** libghostty sizes each frame from its
  layer's bounds, not the grid, so a held grid draws pinned top-left over
  the terminal's own background as the window opens around it.
- **The hold is gated on the window's `inLiveResize`**, so a resize whose
  end the view never heard (it left the window mid-animation, which also
  releases the hold) can't hold the next size.

**Rejected.** Debouncing every size change (it lags a sidebar toggle and a
drag alike, and still passes the first frame of a zoom through); holding
edge drags too (the terminal would stop following the pointer); bracketing
only Temple's own double-click handler (Window ▸ Zoom, Fill and tiling
animate the same way).

**Note (Antigravity CLI, 2026-12-09).** Resizing an Antigravity (`agy`) tab
(including toggling the sidebar) briefly flashes blank before re-rendering at
the new width. Measured in a standalone PTY on a single resize: ~170 ms after
`SIGWINCH`, `agy` writes `\x1b[2J\x1b[3J\x1b[H` (clear screen + scrollback) as
an unsynchronized write without DEC Synchronized Output (`\x1b[?2026h`…`l`)
and then replays the conversation. Claude Code rewrites lines in place
(`\x1b[2K`) without wiping. Not a Temple/libghostty bug; the fix belongs in
`agy` wrapping its resize clear+replay in `?2026h`/`?2026l`.

## ADR-041 — A session is its id on a host
**Date:** 2026-11-15 · **Status:** Accepted; supersedes ADR-036's "session ids stay globally unique"

The owner copied a Claude Code transcript from one Mac to another with
rsync, and `claude --resume <id>` worked on the second. Temple refused to
open it there: `session_state` was keyed by the id alone (remote-ssh.md
section 8), the id already had a row on the first Mac, and Open Session by
ID said "Temple here already has this session, on this Mac". Archiving
did not help (the row stays), and nothing moved a row to another host.
The owner's rule: a session id is unique only on one machine. Design and
its review: [docs/designs/session-host-key.md](./designs/session-host-key.md).

**Decisions.**

- **A session is `(id, host)`, everywhere.** `SessionKey` names it in the
  database API (every read and write takes the host; none defaults it),
  observers, the merged engine snapshot (`SessionsSnapshot`), the fact
  committer, the app's rows (`Session.id`), tabs (`SessionTab.sessionKey`),
  saved tabs, History's projection, the archive sweep, notifications and
  the `temple` command. Engines stay one per host with their own ids.
- **The same id on two hosts is two sessions.** Two rows, two members,
  two tabs that can be open at once; marks (name, colour, pin, archive)
  are per row. Only another agent on the same host is a conflict.
  `hostConflict`, the merge's "owner of an id" and Open by ID's
  "elsewhere" state are gone.
- **`v14-session-host-key` rebuilds two tables.** `session_state` is keyed
  by `(id, host)`, every column and incarnation kept and the trigger
  recreated; `open_tabs` gains `host` (part of its keys, backfilled from
  each tab's row, copied in restore order); `process_registry` gains
  `host`. Not additive, approved by the owner: every build with the
  newer-schema guard then says "Update Temple".
- **The migration waits for every other Temple to quit.** An older Temple
  still running on the file would keep writing by id alone into rows keyed
  by host. Before a migration in `soleAccessMigrations` runs, Temple asks
  the kernel which processes have the file open (by device and inode,
  `FileHolders`); if another Temple process does, it opens nothing and
  says which to quit. Non-Temple readers (a backup) don't count.
- **The command line means this Mac unless told otherwise** (owner,
  2026-11-15: "assume when --host is not passed, it always means local").
  `temple sessions get|open|close` and `temple history get` act on this
  Mac's session with the id; `--host NAME` names one on another machine, and
  one Temple has no row of there is looked up on that host. A host Temple
  doesn't have is said as that. Control protocol 2: requests may carry
  `host`, sessions always say theirs.
- **A notification from an older build** carries the id alone; its click
  opens the session only when exactly one host has the id.
- **Each History page is one machine's sessions** (owner, on Show in
  History listing both copies). This Mac's page used to list Temple's
  sessions on hosts too; now it lists this Mac's, each host's page lists
  that host's, and Show in History, Show only a project and a host
  project's links open the session's own machine's page. The "Archived
  just now" chip names exact memberships and shows them on any page.
  Amends ADR-039's "This Mac's page is History as it was".

**Accepted limits.** A host is its configured name: two aliases for one
machine are two namespaces. Another Temple's saved tabs (ADR-039's "In a
tab on <host>") are still matched by id alone, because the fixed
projection has to read files from before v14 too; at worst that note
shows for the other Temple's copy of an id that is open there on a third
machine. Marks are not copied with a transcript.

**Rejected.** A "Move to <host>" action on the old key (it keeps one
session per id, so both copies can't be in Temple); encoding the host into
the id (every transcript and CLI boundary would translate); keeping a
unique id with a second table of copies (two places to keep in step for
every write).

## ADR-042 — The sidebar shows what is open, then what is recent
**Date:** 2026-11-15 · **Status:** Accepted; amends ADR-017 (manual project order is one sort among three) and ADR-036 (hosts are managed in their own sheet)

The owner's UX pass (docs/designs/ux-pass-2026-11.md) found that the
sidebar could not answer "which sessions are open" or "what did I close
yesterday": each project listed six sessions in an order frozen at launch,
open and closed mixed, closed rows a tone dimmer that dark mode all but
erased, and no age anywhere. The switchers, the home page and Settings'
Hosts list had problems of their own, decided with it.

**Decisions.**

- **Open first, then recent, then the rest.** A project lists its open
  sessions in tab order inside one outlined box, then closed sessions
  active in the last week (fixed), in the session sort, up to six rows in
  all; Show N older reveals the rest. A closed row shows its age where an
  open row shows its dot. The box is an outline drawn behind the rows, so
  spacing stays even (an 8 pt gap was tried first and read as inconsistent
  spacing; owner, round 2) and a one-row box is not the selected row's
  shape (a filled box was).
- **Live order, held under the pointer.** The launch freeze is gone as a
  rule for the whole run. A tab opening or closing, or activity (gathered,
  1.5 s), takes the order again, except while the pointer is over the
  rail or a project is being dragged: then the move waits and lands when
  it leaves. A session first seen while the order is held goes where it
  belongs (a new session lands on top), so the hold never hides a new row.
- **View Options** sort projects (Recent Activity, Custom, Name) and,
  separately, a project's closed sessions (Recent Activity, Name, Date
  Started, Custom by drag, stored per project in `UIStateStore`); Show Open
  Sessions Only (a search still finds everything); with a host enabled
  Group by Host, whose headings fold. Date Started is `started_at`
  (`v15-session-started-at`, additive), filled NULL-only from the
  transcript's first entry like every core fact. Window chrome, so `UIStateStore`, one key
  each, written only when chosen. With no sort stored, someone who has a
  dragged order starts on Custom: the shipped default reading their
  data, never a value written for them. Dragging a heading switches the
  project sort to Custom, a session the session sort. Round 1's cold read
  replaced "Group By: Project / Machine" and "Recent Means"; the owner
  then dropped the recent-window choice ("Open and Last Week" read as
  noise) and named the dragged order "Custom".
- **A project is named, and its machine tagged, separately.**
  `ProjectNameLabel` puts a `HostTag` (a computer symbol, then the host's
  name) beside or under the name, each truncating on its own and the
  host first; `ProjectKey.displayName` ("temple @box") is for
  sentences and the control API's project name, which the `temple` CLI
  prints, so it keeps its shipped form. One string cut from the middle lost both halves. The
  tag was `@host` until cold reads took the "@" for a user handle
  (2026-11-29), and a bare host name, or "on host", beside a project for
  a branch or part of its name (2026-12-04); the computer says what the
  name is. ⌘P's tiles keep the bare name on its own line, beside "This
  Mac" on this Mac's tiles.
- **The two hold-a-key switchers are one family.** ⌃⇥ is a centred panel
  of cards like ⌘P, not a ⌘K twin; colour marks are a slim bar, never a
  wash.
- **The home page is Start and Continue.** Start rows say where they start
  and one row opens the ⌘N picker for every other project and machine (no
  row per host); Continue lists recent sessions to resume. Other screens
  are a line of key hints.
- **Hosts have a manager of their own,** a sheet (list, details, + and −)
  opened from Settings, the app menu and host headings. A sheet, not a
  window: Temple is single-window and closing its window quits. With no
  host enabled, Settings' Hosts section is still the one remote surface.

**Rejected.** Labels over each project's groups ("Open", "Recent": clutter
at this density, and the dots and ages already say it); a fill on open
rows (tried before, four open rows read as four selections); live order
with no hold (rows move under the click); a separate Hosts window (the
quit-on-close logic is written for one window).

**Revised 2026-11-16 (owner, round 3).** Open sessions come first in the
session sort, not in tab order: the sidebar's order and the tab strip's are
different things. Sessions reorder by an in-app drag (the tab strip's
mechanism: the row follows the pointer, neighbours slide aside, one write
on release, Escape cancels), open among open and closed among closed,
replacing a system drag-and-drop that needed a declared pasteboard type,
handed its preview to the system and redrew the rail on every move (it
lagged, and missed every drop in any copy of Temple that hadn't declared
the type). The design came from astra's review of six rounds of fixes to
the first approach.

**Revised 2026-11-16 (design audit).** Five reviewers audited the app by
area (docs/designs/design-audit-2026-11.md); the owner chose what to act
on. A session with no name of its own reads "Untitled Session" everywhere
(the placeholder and the terminal's "claude: storefront" named nothing).
History has two tabs, All and Archived, with In Temple and Not in Temple
in Filter, no counts, Refresh and Open Session by ID in a "…" menu, and a
mark only on rows that are exceptions. `⌘K` lists a session on `⌃⇥`'s
one-line row, and `⌘K`, the picker and `⌃⇥` share one selection (an inset
rounded fill, hover fainter). Open and closed sidebar rows differ in
weight as well as tone. Settings opens with Appearance. A failed launch's
command is behind Show Command unless the command is what failed. Kept as
they were, by the owner: the tab strip beside the sidebar, `⌘P`'s tiles
(a list read like the search bar), the hosts manager, the shortcuts card
and the home page. A folder's name is taken from the path's text, never
through `URL(fileURLWithPath:)`, which asks the disk and was called for
every row and heading on every redraw.

**Revised 2026-12-03 (owner).** Only a project with something open or
active in the last week fills the eight-project cap under Recent Activity
and Name. A screenshot of a quiet morning showed six projects across
three machines, each a heading over a lone "Show N older": nine rows of
chrome and no session, shown only because no machine had eight recent
projects to fill with. The owner asked what such a heading is for, and
nothing it offers (the `+`, a drag handle, the older sessions) is missing
elsewhere: ⌘N's picker, History, and N MORE PROJECTS, where a quiet
project now waits. Under Custom the person placed the project, so their
order still fills. "Recent" is the held reading (`inSidebarRecent`), so a
project going quiet under the pointer stays until it leaves. Rejected:
folding a quiet project's heading and moving Show N older onto its
chevron (still a row that says nothing is there), and a count on the
heading (headings carry no counts).

---

## ADR-043 — Antigravity's CLI is a third agent, identified by the lock its process holds
**Date:** 2026-11-24 · **Status:** Accepted. Amends ADR-008 (a third way to learn a new session's id). Its "this Mac only" decision is superseded by ADR-044

The owner wants Gemini models in Temple. Google ships them in two terminal
tools: the open-source Gemini CLI and the Antigravity CLI, `agy`, the
terminal side of the Antigravity app. Temple hosts terminal agents, so the
app itself is out; `agy` is what the owner installed and uses. Its store was
measured on 1.5.15–1.5.16 ([SESSION-FORMATS](./SESSION-FORMATS.md),
"Antigravity CLI"), and it differs from both existing agents in the two
places Temple leans on hardest: how a new session's id is learned, and the
transcript's format. The design was reviewed by gpt-6.2-astra before it was
built and the build by gpt-6.2-sol and gpt-6.2-astra; their findings are
folded in.

**Decisions.**

- **One more `Agent` case: `antigravity`.** Shown as "Antigravity", run as
  `agy`, resumed with `agy --conversation <id>`, placeholder "New
  Antigravity session", `--cli antigravity` on the `temple` command line
  (ADR-034), its own Settings keys (`antigravityPath`,
  `antigravityExtraArgs`, shipped `--dangerously-skip-permissions`). The raw
  value names the product, not the model family: `agy` runs whatever model
  its settings pick, and Gemini CLI, if it comes, is another store and
  another case. Older Temples read an unknown raw value as Claude in places
  (`TabPersistence`, `RemoteStateStore`); the owner accepted that
  (2026-11-24) rather than guard it.
- **This Mac only, for now** (superseded by ADR-044, which runs it on
  hosts and removed `Agent.remoteAgents`). `Agent.remoteAgents` (Claude, Codex) was what
  a host runs: a host's launcher reports Antigravity unavailable, the
  project menu, the home page and the `⌘N` picker offer it on this Mac's
  projects only (`AppModel.agents(on:)`), `⌘T` with an Antigravity default
  on a host's project starts the host's first agent, and a host's lookup by
  id asks only its agents (`SessionLookup.asked`). Every way onto a host
  refuses it as well: `RemoteSessions.open`, a remote tab's open (which
  would otherwise take an id-less tab for a pending Codex run), and opening
  another Temple's row from History. A host needs SQLite and the process
  walk `CodexIdentity` does before this can change.
- **⌘T and ⌥⌘T start the first two agents a project's host runs**
  (`AppModel.keyedAgents(on:)`, default first); a third has no key and is
  in the menus, which show each key only on the row it starts.
- **A new session's id comes from its process, not from folder and time.**
  `agy` cannot be given an id (ADR-008's Claude rule) and creates none at
  launch, only at the first prompt, which may come minutes later or never,
  so Codex's ±5 s launch window does not fit. A running `agy` holds exactly
  one file under `presence/` open: `<id>.lock` for the conversation it has
  loaded, from launch on a resume and from the first prompt on a new one,
  and the new id's after `/clear`.
  - *The pid.* libghostty spawns through `login` and a shell and does not
    hand the pid back (`GhosttyTerminalSurface` reports 0). The local
    launch wrapper writes `ok<TAB>$$` to its marker before `exec "$@"`; every
    step from the terminal's shell to the agent is an `exec`, so that is
    the agent's pid (`LaunchWrapperShellTests` runs the real chain and
    compares; a real `agy` run through the wrapper held its lock under that
    pid). It arrives as `LaunchEvent.agentProcess`.
  - *The check.* `HostSessionSource.identifyProcess` (`.unsupported` but on
    this Mac; `ProcessLocks`): the process's start time, its open files by
    pid, its start time again. Exactly one open lock directly under the
    store's `presence/` names the session; none is "not yet"; several, or a
    read that failed, is inconclusive; a changed start time or a gone
    process is ended. A descriptor whose path the kernel won't give (closed,
    revoked) is skipped. Only the process itself counts, never a child.
  - *The asking.* `OpenSessionsModel.watchProcess`, once the launch reports
    the pid, asks the tab's host at once and then every second (through
    `CodexAdopting`, whose Codex half is unchanged). The first answer's
    start time pins every later ask to that process. It stops at a session,
    the process's end (its exit cancels it too), or the tab's launch going
    away. A launch with no marker reports no pid, and the tab stays
    provisional. Codex's reconciler is now started for Codex tabs only.
  - *What it joined.* A lock names the conversation loaded, not one
    created: one `agy`'s own `/resume` loaded, older than the launch (by its
    database's birth time, 2 s of slack), joins as `opened`, and so does one
    whose creation can't be told. `adopt` names the tab's agent (it
    hardcoded Codex) and binds only a provisional tab. An Antigravity tab
    binds only once its join was written, and asks again otherwise; Codex's
    one-shot reconciler binds as it always did, since nothing would deliver
    its id twice. A closing tab's watcher is cancelled with the close.
  - A provisional Antigravity tab does not say "(starting…)": `agy` is
    ready, it just has no conversation until the first prompt.
- **`/clear` is not followed yet** (on this Mac it is since ADR-050). The lock moves with it, so following is
  possible, unlike Claude's (ADR-029's known limitation); until it is done,
  titles and activity after a `/clear` land on the tab's first row, as for
  Claude.
- **The store is read with SQLite, in `TempleLocalHost`.**
  `AntigravitySessionStore` queries the conversation's database
  (`trajectory_meta.cascade_id` for identity, the first `step_type` 14
  row's payload) and its `conversation_summaries` row, and hands one JSON
  record (`AntigravityFormat.Record`, the columns as stored) to the pure
  `AntigravityFormat`, which decides everything: the id (the database's
  name), the folder (exactly one `workspace_uris` entry, else none), the
  title, the first prompt (protobuf field 19.2), the times. A remote store
  that ran the same queries could hand it the same record.
- **Reading a WAL database Temple does not own** (`ReadOnlySQLite`): `mode=ro`
  in one transaction. On the system SQLite (3.54.0, the one GRDB links) that
  fails with `SQLITE_CANTOPEN` only when there is neither `-wal` nor `-shm`,
  that is, when no `agy` has the file open and the last one checkpointed;
  with a `-wal` left behind it opens and reads the log. For that error alone
  the read is made `immutable=1` as a checked snapshot: no `-wal`, and the
  same size, modification time and file number, before and after. Temple
  never opens either file read-write: the system SQLite then creates and
  keeps `-wal`/`-shm` in a store that is not Temple's.
- **The store's seams** (`IncrementalSessionStore`): `readTranscript`
  (identity then facts in one read; JSONL stores keep `StoreIO`'s),
  `signature` (the database and its `-wal` together, since a commit changes
  only the log), `transcriptURL(forEvent:)` (a write to `<id>.db-wal` is a
  write to the conversation; `-shm` is not: readers write it), and
  `keepsCatalogSummaries` (false here: History keeps nothing across reads,
  ADR-032, since the catalog's stamps see only the main file). The
  signature folds in the log's file number, so a replaced log is another
  version. A lock or a log in transition (`SQLITE_BUSY` and kin) is read
  again within the read's retry budget, never answered as unreadable.
- **The summaries file is a shared input.** Its row is written a moment
  after the database, and `agy`'s generated title can land in it alone. The
  file and its log move the agent's shared revision (`sharedFactURLs`), and
  the engine reads again every member still wanting a title (ADR-032's
  shared-facts path). Until a conversation's row exists, or while it is
  still as it was before the first prompt (no steps, no title), its first
  prompt is a display hint, not a title fact, so a NULL-only fill never
  keeps the prompt where `agy`'s name was coming. The prompt's payload is
  read up to 1 MiB; one cut short states no prompt.
- **Titles follow ADR-011: the CLI's own first.** `agy` names a conversation
  as its first prompt is sent, and `/rename` writes the same column, so the
  `title` column is `recordedTitle`; the first prompt is the fallback.
- **What is listed, and what is proven gone.** History does not list a
  subagent (a `parent_conversation_id`, ADR-024) or a conversation with no
  steps and no prompt (left by `/clear` or a slash command alone). Hiding is
  not absence: the candidate set is the `conversations/` folder enumerated
  under `ListingAudit`, and absence proofs work as for the other agents
  (ADR-030), with a missing folder a failed listing. A proof hears a
  database's `-wal` as its database, as a live read does.
- **A row with no agent recorded is Claude's or Codex's.** Such rows predate
  Temple recording the agent (ADR-029); "every agent's proof" for one, in
  the engine, the archive sweep and History's archived verdict, means those
  two (`Agent.agentlessRowAgents`). Counting Antigravity would leave every
  such row unprovable on a Mac without `agy` (the full suite caught it).
- **Detection as for the others (ADR-025):** `agy --version` prints the bare
  version and exits 0, and ignores unknown flags as `claude` does. It
  updates its own binary in place; ADR-025 retries only a failed probe, so
  after a successful one Temple may show a stale version. Accepted.
- **Demo and tests never read the real store.** `TEMPLE_ANTIGRAVITY_ROOT`
  joins the other roots in `make demo`, the UI-scenario recipe, the bench
  and bundle checks and `templectl`'s guard, and the demo seeds an
  Antigravity store. A reader override cannot move where a real `agy`
  writes, so a session started from the demo lands in the real store, as a
  Claude one does.
- **Keyboard: no clash.** `agy`'s keys are Ctrl, Alt (⌥ as Alt, already
  sent), Esc, Shift+Tab and F5/F6; it binds no ⌘ chord, and ⌃⇥ / ⌃⇧⇥ are
  not documented. Its Ctrl+K (approve a subagent's action) is not Temple's
  ⌘K.
- **No usage meter** for it; there is no documented quota endpoint.

**Known gaps, kept** (the second review round's, judged against their
cost): a member that already has a title is not read again when only its
summary row's folder arrives (a tab records its folder from the launch, an
import from the catalog); History verifies a conversation's identity and
reads its facts in two transactions (the recorded id never changes) and
drops one from a refresh on a transient lock; the first process sample can
pin a pid reused in the milliseconds between the wrapper's `exec` and that
sample; and `RemoteHostsTests`' no-host startup reads this Mac's real
stores, Antigravity's now as Claude's and Codex's before.

**Also fixed on the way.** `FileHolders` threw on a descriptor whose path
the kernel won't give: Codex's app server daemon holds a revoked one, and
every fresh database open (the v14 sole-access check) failed while it ran,
in tests and on a new install alike. Such a descriptor is skipped.

**Rejected.** Folder-and-time adoption (Codex's rule): the conversation
appears at the first prompt, so the window would have to stay open
indefinitely, and any `agy` started outside Temple in the same folder would
be taken. `cache/last_conversations.json`: two tabs in one folder share an
entry, and it moves only at a prompt. `history.jsonl` for titles: a plain
prompt does not name its conversation. The full-text index in the summaries
file: it lags by seconds to turns. `agy -c`: it resumes whatever is newest.
An unchecked `immutable=1` read, and a read-write open: see above. Sharing
the summaries as facts (Codex's titles path): each read takes the row as it
is then, so only the revision is shared. A fixture `agy` for the demo: a
Claude or Codex session started from the demo writes the real store too.

**Note (Antigravity CLI bug, 2026-12-27; open as of agy 1.6.4).** The mouse
wheel goes dead in an Antigravity tab after switching conversations in Agent
View. Not a Temple or libghostty bug: measured in plain tmux. On the way back
to the inline view `agy` writes `\x1b[?1049l` but not `\x1b[?1002l`,
`\x1b[?1003l` and `\x1b[?1006l`, so mouse reporting stays on, the terminal
hands it the wheel, and inline it ignores it (3 of 3 times). Closed without
switching, it writes all four (4 of 4).

- **To get scrolling back:** left `⌥[`, then `⌥]` until the list is gone,
  without switching conversation.
- **To check a newer `agy`:** in an Antigravity tab whose conversation is
  longer than the screen, with `Rendering Mode` left at its inline default,
  press left `⌥[`, then `n` (a new conversation), then `⌥[` and pick the long
  one again with Return, then `⌥]` until the list is gone. If the wheel
  scrolls, the bug is fixed: say so here, with the version. For proof, do the
  same under tmux: `#{mouse_all_flag}` must be 0 once the list is gone.
- **Temple does not work around it.** Turning mouse reporting off whenever a
  program leaves the full screen would break one that wants the mouse inline.

## ADR-044 — Antigravity on hosts, as Claude and Codex run there

**Date:** 2026-11-25 · **Status:** Accepted. Supersedes ADR-043's "this Mac only"

v0.10.0 shipped Antigravity for this Mac only and refused it on every way
onto a host. That scope was decided without the owner, who expected the
feature whole (2026-11-25). His direction for this one: macOS hosts first,
Linux second, and "follow how we support Claude; don't invent new
things". So Antigravity on a host is the existing host machinery with
Antigravity's store and id plugged in, and nothing beside it.

**Decisions.**

- **A host runs every agent.** `Agent.remoteAgents` is gone; whether `agy`
  is installed there is the launcher's `availability`, from the host test,
  as for Claude and Codex. The host test checks `agy --version`; `agy` is
  optional, so a missing one is information (its row and the greyed menu
  say "No agy command on PATH."), never an orange host.
- **A new tab is a pending run, as a new Codex tab is.** `agy`, like Codex,
  makes its own id, so "is Codex" in the pending path became
  `Agent.mintsOwnID` (`RemoteRun.isPending`, the store's chips and its
  `contended` check, `RemoteSessions.openPending(agent:)`,
  `RemoteTabController.isPending`, restored chips, the launch's join of an
  unjoined claim, Running sessions' Open, a pending tab's neighbour check
  by agent). The pending-tab copy names the tab's agent.
- **Its id is the lock its pane's own process holds**, ADR-043's rule run
  on the host (`AntigravityRemote.identityScript`, on Codex's schedule: 2,
  5, 15, 60 s after `ok`, each minute while attached, and at the tab's
  exit and close). tmux must name the pid as the session's live pane
  before and after; the process's start time must not change while its
  descriptors are read: from `/proc` on Linux (and match the pane's
  recorded start), from `ps -o lstart=` and `lsof` (numbered descriptors
  only) where there is none, as on a Mac host. Exactly one `<uuid>.lock`
  directly under `$HOME/.gemini/antigravity-cli/presence/` is claimed
  `.verified` and joined `.created`, as a Codex claim is; none is "no
  conversation yet"; two, an unreadable descriptor, or another pane is
  inconclusive. There is no question for Antigravity: a tab that ends
  before its lock is seen stays unidentified, with Start a new session
  here and Remove from Temple, as Codex's band offers.
- **Its conversations are read with the host's `sqlite3`** (part of macOS),
  located by the same `find` as Claude's and Codex's transcripts
  (`<uuid>.db` and its `-wal` under `conversations`), and handed to
  `AntigravityFormat` as the record the local store builds. Every column
  travels hex-encoded and the answer is parsed strictly. A host without
  `sqlite3` reads nothing: the row keeps the tab's folder and title.
- **Nothing is created in `agy`'s store, here or on this Mac.** Measured
  2026-11-25 (sqlite3 3.46 and 3.53 on Linux, Apple's 3.54, Python's
  module): a `mode=ro` open creates `-wal` and `-shm` beside a WAL database
  that has neither (Linux), and `-shm` beside a log a crashed writer left
  without one (everywhere, v0.10.0's local reader included);
  `mode=ro&immutable=1` creates nothing. So both readers
  (`AntigravityRemote.sqlite`, `ReadOnlySQLite`) pick: no `-wal` is a
  checked `immutable` snapshot; a `-wal` and a `-shm` is a live writer,
  read `mode=ro`; a `-wal` without a `-shm` is a dead writer's, copied to a
  private folder (stats unchanged across the copy; a link is refused) and
  the copy read. A copy that fails or a file that moves starts the read
  over. One race is accepted: a last writer that closes, removing both
  files, between the check and a `mode=ro` open, which recreates them empty.
- **One version for lookup and read**: a conversation's version is its
  database and log combined, as on this Mac; the lookup lists the log
  beside the database (and a hint stats both), so the engine never
  discards a read while `agy` has the conversation open.

**Not done, on purpose** (the owner's direction; reviewed by gpt-6.2-sol
and gpt-6.2-astra, whose round-one findings on what remains are in): a
`python3` fallback and a reader check in the host test; a question for an
Antigravity tab that ended unidentified; an early check after the first
Return; Open by id calling Antigravity "not found" where its folder is
missing (it says "Not checked: Antigravity's sessions folder isn't there.",
as Claude's and Codex's do, here and on hosts); pinning the pane's start
time at launch on hosts without `/proc`; a claim taking over a
conversation an ended run held (`/resume` of one in a new tab: the claim
is `.taken` and the tab stays unidentified); joining a `/resume`d
conversation as opened rather than created.

**Tested.** `AntigravityRemoteTests` runs the scripts under `/bin/sh`
against real SQLite files (quiescent, a live writer's log, a dead writer's
log read from a copy with nothing created), a `/proc` fixture, and a real
process holding a lock read through `lsof`; `RemoteCodexIdentityTests`
covers a new Antigravity tab on a host through adoption and its chip's
restore. The scripts also passed in Debian (dash) and Alpine (busybox sh
with GNU findutils) containers during development. End to end on a real
Mac host (`mac-mini-work`, macOS 27.2, tmux 3.8, `agy` 1.5.x;
`LinuxAcceptanceTests.testAntigravityOnEachHost`, opt-in with
`TEMPLE_AGY_ACCEPTANCE=<alias>`): the pending run starts `agy`, the trust
question is answered, nothing is claimed before the first prompt, the lock
the pane's own process holds is adopted at the first check after it, and
the conversation is located and read with the host's `sqlite3` while `agy`
runs (lookup and read agree on its version) and after the stop (nothing
created beside the database). `agy` records the folder as the pane entered
it (`/tmp/…`, which the pane resolves to `/private/tmp/…`); the tab's
recorded folder wins over that fill. Not yet run on a Linux host.

**Known gaps.** `/clear` is still not followed on a host (ADR-043; this Mac's tabs follow it since ADR-050). A host whose
`find` is busybox's could not read any agent's transcripts (task 6482421f)
until 2026-12-04: the scripts now stat with `stat -c` where neither GNU
`find -printf` nor BSD `stat -f` answers, checked under busybox 1.38 in an
`alpine:3` container, and a busybox host's signatures carry whole seconds.

## ADR-045 — Files dropped on a tab on a host are copied there first

**Date:** 2026-11-26 · **Status:** Accepted

A drop has always typed the dropped file's path, and an image dragged from
a browser was written to a temporary file first. On a tab on a host that
path is this Mac's: the agent there reads its own disk and finds nothing.
Claude Code's own image paste (⌃V) reads the clipboard of the machine it
runs on, and a host under ssh and tmux has none of this Mac's. The owner's
use is dropping and pasting screenshots into sessions on hosts.

**Decisions.**

- **The terminal hands files over; the tab decides what to type.**
  `TerminalSurfaceDelegate.surface(_:pathsToType:)` (default: this Mac's
  paths) is asked for every drop of files and every `⌘V` of files or an
  image. A tab here answers this Mac's paths, as before; a tab on a host
  copies each file there and answers the host's paths. The view types the
  answer, in the order the drops were made.
- **`⌘V` of what has no text hands over a file.** An image with no text on
  the clipboard is written to `…/dropped-images/<uuid>/image.png`; a file
  copied in Finder is its path (Finder's text is only its name; Ghostty's
  app pastes the path too), but only when the clipboard's text is just
  the files' names (Finder's, with a hidden extension left out); other
  text is what the person meant. Clipboard text is an ordinary paste. Only
  a paste made with a key does this (libghostty asks for the clipboard
  while the key is handed to it, `GhosttyImagePasteTests`), so a program
  reading the clipboard (OSC 52) never starts a copy. The request is
  answered at once, empty, as handled: an unperformed paste binding would
  pass ⌘V on to the program too, under kitty's keyboard protocol. Files
  and web links dropped together are typed as they always were.
- **Each copy gets a folder of its own in the host's temporary folder,
  never the project.** `mktemp -d $TMPDIR/temple-<nonce>-XXXXXXXX`, else
  in `/tmp`. A temporary folder is trusted only when its resolved path is
  absolute, of plain characters, and every folder on it, from `/` down, is
  owned by root or the account and either writable by nobody else or
  sticky, with no ACL granting anything on macOS (review rounds 4 and 5: a
  private folder under one its group can write could be renamed away after
  the copy); otherwise `/tmp`, and if that fails too nothing is written and
  the tab says so.
  The copy's folder is entered and checked again (resolved path, owner,
  mode 0700, no ACL on macOS); every write is relative to it. Review
  rounds 1 and 2 each found a way around a shared per-account folder
  (another account preparing it, or swapping it for a link between a
  check and a `cd`), so there is no shared folder: `mktemp` makes a fresh
  one atomically, which nobody else can prepare. The file keeps its own
  name, its stem and extension made safe apart (letters, digits, `.`,
  `_`, `-`). Nothing lands in a repository, and the host cleans it as any
  temporary file; Temple deletes nothing there, since a resumed
  conversation may name the path again.
- **Over the tab's own connection.** The bytes ride a query's stdin (as a
  staged launch does) over the master of the connection that tab's client
  was planned over, kept for the run's newest attachment only
  (`RemoteSessions.runConnections`; an abandoned attach that stages late
  never replaces it), never a connection re-resolved since: an alias that now names
  another machine must not get the file while the tab is on the old one.
  The file is written as `.part`, its length checked, then renamed; a copy
  cut off is removed. The answer is believed only from a command that
  ended well, as an absolute path in this copy's own folder under its own
  name. The deadline is 15 s plus 1 s per 128 KiB.
- **Only whole files, only into the terminal they were dropped on.** On
  this Mac a link is copied as its target, only a regular file is read
  (a pipe would never end), into memory of its own (a mapped log truncated
  meanwhile would crash the read); folders and files over 100 MB are
  refused before anything is sent, and at most one byte past the limit is
  ever read. If any file of a drop fails, nothing is typed and the tab
  says why, in a sentence that names what to do (`FileHandoff.Reason`);
  failure notes queue, each staying until **OK**, so a later drop or
  failure does not hide one. Paths are typed only if the same terminal is still there
  with its client running; the tab's exit or close cancels its copies (their
  ssh is killed) and says nothing about them.
- **One queue per terminal.** Drops (text ones too) and handed-over pastes
  type in the order made, each after the one before has answered, as a
  paste (without touching an IME composition in progress), and only while
  the terminal's process runs. Web links dropped together with files keep
  their places and are typed as they are.
- **The copy is owned like any query.** It runs under `RemoteOperations`
  (a host change or the quit cancels it) and its answer passes the gate as
  `.fileCopyResult` before anything is typed; the "Copying…" line is the
  copy's own and goes whatever the gate says. It floats over the terminal's
  top-right corner (`FileCopyNote`), so a one-second copy does not resize
  the agent's screen twice, and names an image with no file of its own
  "the image", not Temple's name for it.

**Tested on real hosts.** `FileHandoffAcceptanceTests` on masterblaster-mentes
(Linux x86_64), jetson-mentes (Linux aarch64) and mac-mini-personal (macOS
27); the phase 1a lifecycle copies a screenshot over the tab's own master.
End to end in the bundled app on the Mini (2026-11-26): `⌘V` of a clipboard
image put `[Image #1]` in Claude Code's prompt on the host, the file there
byte-identical; the "Copying the image to …" note showed during a 25 MB
copy; a Finder-copied folder gave the failure note.

**Not done.** No upload progress bar: a screenshot copies in a second or
two, and the line with its spinner says it is under way. No removal of
copies: the host's temporary-file cleanup owns them.


---

## ADR-046 — The agent ⌥ starts is a setting

**Date:** 2026-12-04 · **Status:** Accepted

`⌥⌘T` and `⌥⌘N` start "the other agent" (ADR-037). With three agents
(ADR-043) that was the first agent after the default in `Agent.allCases`,
so with Claude as the default `⌥` always meant Codex, and Antigravity had
no key. The owner wants `⌥` to start Antigravity, and wants it to be a
choice.

**Decisions.**

- **Settings' Agents card has a Second agent row** under Default agent:
  the agents other than the default, the one `⌥` starts lit. It is stored
  in `temple.settings.secondAgent` only when chosen; absent means Temple
  picks the first other agent, which is what every build before this did.
- **The choice is never rewritten.** Making the chosen second agent the
  default does not move it or clear it: while the two are the same, `⌥`
  starts the first other agent, and switching the default back restores
  the choice (`SettingsStore.secondAgent`). Rewriting it would store
  Temple's guess where the user's decision lives, the mistake the
  settings layers exist to prevent.
- **One order for every surface.** `AppModel.agents(on:)` lists the
  default, then the second agent, then the rest, so the `+` menu, the
  menu bar, the shortcuts card and the key hints follow the setting
  together. It holds on hosts too: every host runs every agent.
- **Still two keys.** The third agent stays in the menus; a third chord
  would need a modifier ADR-037 has no room for.

---

## ADR-047 — Gemini usage comes from `agy usage`, not from agy's token

**Date:** 2026-12-04 · **Status:** Accepted

The owner wants his Gemini (Google AI plan) usage in the sidebar meter beside
Claude and Codex. ccmeter reads it two ways: Google's quota endpoint
(`retrieveUserQuotaSummary`) with agy's OAuth token from the Keychain, sent
under a User-Agent that starts with agy's, and, when that fails, agy's own
`/usage`. agy 1.5.22 added `agy usage --json`, which reads the quota without
starting a conversation, in a second or two.

**Decisions.**

- **Temple runs `agy usage --json` and nothing else.** agy reads its own
  sign-in, so Temple reads no other app's Keychain item (no prompt), holds no
  Google token, and does not pose as agy to an undocumented endpoint. It is
  the toolchain's rule (run the binary, report what it says), and the agy is
  the one Settings detects or names (`ToolchainModel.runnablePath`), never one
  known not to run. Only agy renews its sign-in: two programs renewing one
  login is how the Claude sign-in was revoked before.
- **It runs on every refresh, not only on a click.** The plan's quota is
  also spent on other machines (the Mac mini's agents), so a figure that
  moved only when this Mac's agy ran would be wrong without looking wrong.
  It runs beside the Claude and Codex reads on its own task, so a slow agy
  never holds those figures up.
- **Answers that repeat slow the polls to 30 minutes:** signed out, a
  sign-in with no windows, an agy that has no `usage` or does not start
  (`Outcome.unsupported`). A timeout or odd output (`.failed`) may not
  repeat and keeps the five-minute cadence. A click on the meter always
  asks, with its own floor and in-flight check, never Claude's; another agy
  (a new Command, a new detection) is asked at once, and an answer from an
  agy replaced while it ran is dropped: every change of agy, to none or back
  again, is counted, and an answer stands only if the count did not move. Figures whose agy is gone count
  their missed refreshes and go stale like any other.
- **No `-p /usage` fallback for agy before 1.5.22**, and no reading of the
  endpoint. An agy whose `--version` says it is older is never run for
  usage at all (what it makes of `usage --json` is unknown; it might take
  "usage" for a prompt); it shows no Gemini meter.
  The version is the toolchain's, from its last detection. An agy upgraded
  in place past 1.5.22 is found by the next detection: at launch, in
  Settings, or on a click on the usage readout, which detects again when
  the gate is what turned agy away. Polls never re-probe: that would cost
  a second process each time.
- **Every classification needs evidence.** `.unsupported` (slows polls) only
  for agy's help or an unknown command; `.noQuotaWindows` (drops figures)
  only for agy's "no quota summary" or well-formed groups that have no
  window; a SUCCESS reply only from a clean exit. Silence, broken JSON, a
  malformed group or window, a timeout: `.failed`, which keeps the figures
  and the five-minute cadence (review round 2).
- **No browser sign-in.** agy 1.5.24 says "Please sign in" and exits; older
  agy, and per ccmeter possibly agy outside ssh, open a Google sign-in in a
  browser and wait. agy opens URLs by running `open` (`xdg-open` on Linux)
  from its PATH (Go's pkg/browser, in the 1.5.24 binary), and `agy usage`
  has no reason to open anything, so stubs first on its PATH only record
  the attempt (the marker's path comes in the environment) and the runner
  stops the agy it launched: the first cut had the stub `kill $PPID`, which
  could kill Temple itself under an `exec open`, or only a shell in
  between. That reads as signed out. An agy that ran `/usr/bin/open` by
  path would get past it; none does today.
- **What shows.** Signed out keeps the last figures and says how to sign in
  (an Antigravity session signs agy in), in the card even with no figures
  yet, as Claude's advice does. A sign-in with no 5-hour or weekly
  windows (Google Workspace: per-model fractions only) is another account,
  so earlier figures are dropped and nothing shows. The Gemini group always
  has rows; another group (Claude and GPT models in Antigravity) only once
  used, as in ccmeter. The footer number is the highest shown window. The
  footer still shows numbers or nothing (no warning glyphs). The card's
  section is titled Antigravity, after the logo beside it, with each group
  a subheading ("Gemini models", "Claude and GPT models"): a cold read took
  a "Gemini" heading by the Antigravity mark for another app, and an
  unheaded Claude and GPT group for the Claude subscription.
- **A runner of its own, `SupervisedCommand`.** `CommandCapture` (the
  toolchain probes') is untouched. The new one reads the pipe non-blocking
  in the loop that watches the process, so nothing stays parked on a read
  when a helper holds the pipe (a thread and a descriptor per poll
  otherwise); ends on process exit plus a short grace, not on the pipe
  closing; stops at once on the output cap or the guard's marker; and tears
  down by waiting on the process, SIGTERM then SIGKILL, each bounded. The
  first cut's teardown waited on the reader's signal and could hang on a
  process that closed its output and ignored SIGTERM (review, 2026-12-04).
  It runs on a dispatch queue, off Swift's cooperative pool.
- **A demo never reads the real account:** with `TEMPLE_ANTIGRAVITY_ROOT`
  set, only an agy the demo's own settings name is asked.

## ADR-048 — A host's status follows Temple's own queries between tests

**Date:** 2026-12-04 · **Status:** Accepted

Until now the Hosts manager's dot and status line showed only the last
**Test connection**. A host Temple had been reaching all session long, for
its open tabs and its sidebar rows, read "Not tested since Temple started"
beside a hollow dot until the person ran a test (Mentes 5255d7f7, from the
owner's own complaint about the Settings list).

**Decisions.**

- **Every query records whether it reached the host.** `RemoteSessions`
  wraps the exec it makes for every query (`ReachabilityExec`): a query
  whose marker arrived reached the host; one where ssh, the master or the
  network failed first did not, with ssh's own line (its known-hosts
  warning skipped) as the reason. A cancelled query says nothing, nor does
  one that ran out of Temple's deadline (it may have reached the host and
  waited on its disk; ssh's own `ConnectTimeout` reports a host that never
  answered) or one whose ssh failed to start on this Mac. The
  record (`HostReachability`: last reached, failing since, last failure)
  is memory only, like a test's findings, and an edit or removal of the
  host forgets it. The connection test is untouched and records nothing
  here; the breaker in `RemoteTranscriptAccess` stays private.
- **The newer evidence wins, with one exception.** A failure after the
  last test makes the host red; a test after it decides again. A query
  that gets through after a failed test makes it green. A test's warning
  (a CLI or tmux unusable, the PATH unread, logind) stands until the next
  test, since a query proves the host answers, not what is installed. The
  recorder hears only queries, so its failing run can start before a test
  that got through; the model starts the run again at the first failure
  after that test.
- **Every fact says where it came from and when, newest first.** Four
  cold reads shaped the words. The first took "Connected" for a live
  connection and one "Last reached" time for the age of the test's tool
  list; the second took "Reached 4 min ago" for a test and could not tell
  whether Temple was still trying; the third read an older test's
  "Couldn't connect" above a newer success as the verdict. So each fact
  has a line of its own, newest first: the test's starts "Tested at
  10:02:" (or says no test ran), and Temple's own connections say when
  they last got through ("Temple last reached it 4 min ago, while
  updating your tabs and sessions from this host.") or since when they
  fail, the latest try and why. An earlier draft also said Temple tries
  again only when a tab or session needs the host; open tabs on a host
  recheck on their own schedule, so that sentence was false and was
  dropped.
  The dot's tooltip and Settings' label name the source and the time, and
  a warning by what it is ("Temple reached it 4 min ago", "Tested at
  10:02: Codex not found", "Couldn't reach it since 11:40"). The
  relative times tick every 30 seconds. A fourth read sorted "not found"
  from "won't start" and dropped "Failing", which sounded like retrying.
  "Not tested since Temple started"
  now says what a test finds out (whether Temple can log in, and what is
  installed).
- **No polling was added.** With no session on a host Temple makes no
  query there, so the time simply ages; a person who wants "right now"
  presses Test connection.

## ADR-049 — Restart is a stop and an ordinary open, in the same tab

**Date:** 2026-12-04 · **Status:** Accepted

A running agent keeps the environment it started with. Since v0.14.0 only a
new tab on a host gets the host's current login-shell environment, so a tab
started with a revoked `CLAUDE_CODE_OAUTH_TOKEN` stayed broken until it was
stopped and opened again by hand; Claude Code's `/restart` copies its own
environment and carries the old token over (Mentes 339281ee). The owner
chose both this Mac's tabs and hosts' tabs, and a warning when the agent has
child processes running, as Close warns for a working agent.

**Decisions.**

- **No new launch path.** On this Mac the agent is ended as Close ends it
  and, on its exit, the same tab lets go of its surface and goes through
  `ensureSurface`, as a restored chip does. On a host the run is stopped
  (the attached-checked stop, from the tab), then the tab opens as a
  person's Reconnect after a proven end does: a new run, staged with the
  host's login-shell environment. A session the person sent something to
  resumes (`isResume` becomes true); one that sent nothing starts again
  under its minted id. A tab still learning its id cannot restart.
- **What it would end is listed, not guessed at.** Agents run every command
  through a shell and their own helpers are not shells (Claude Code's
  `caffeinate -i -t 300`, measured under a live session; MCP servers;
  Codex's native binary under its npm launcher). So a command is a shell
  under the agent whose parent is not a shell, named by the first program
  it runs (`BackgroundCommands`, in TempleCore, one rule for both sides).
  This Mac reads its process table with `sysctl` (`ProcessTree`); a host
  answers `ps -A -o pid= -o ppid= -o args=` with the pane's pid, the same
  on Linux and macOS (`ProcessListing`). The question appears when the
  agent is working, has commands, or the host couldn't be asked; otherwise
  Restart acts at once. This Mac's check looks under the pid the launch
  reported for the agent (`SessionTab.agentPID`, from the launch wrapper's
  `.agentProcess`; libghostty reports a placeholder 0 for its child), and
  a tab with no pid, or a process table that couldn't be read, asks with
  that reason rather than restarting at once. A tab on a host reattached
  a moment ago asks as well ("may still be working", the reading Close
  uses), and Cancel is its default button, as when Temple couldn't look.
  A cold read of the dialog shaped the words: "attached" became
  "connected", the cut-off work is said to be lost and need asking again,
  and the unreachable-host case says the tab stays open. "May stop": a command started to outlive its shell
  survives, so the question doesn't promise. When the host couldn't be
  asked, Restart is not the default button: the restart needs that host
  too. The words say what each side really refreshes: this Mac's agent
  starts with Temple's own environment (only its login and settings are
  read anew); a host's gets the login-shell environment as it is now.
- **One restart at a time, and Close wins.** A tab whose restart waits for
  its agent to end, or whose command check is still out, cannot restart
  again; closing it meanwhile closes it.
- **An answer is about what was asked.** The question records the surface
  that ran and, on a host, the run; an answer, or a host's command check
  coming back, after a launch replaced either restarts nothing.
- **Resumed when there is a conversation.** A session the agent named
  itself (Codex, Antigravity: adopted from its own store) resumes even
  when nothing was sent from this tab; a Temple-minted id (Claude) resumes
  once something was sent. A Return that only answered Claude's
  folder-trust prompt counts too, so a Restart before the first prompt
  resumes a conversation that doesn't exist and, in a tab on this Mac,
  Claude says so; close the tab and open a new one. Left as is (Mentes 552d66f5, 2026-12-07): every
  fix tried could instead start a fresh session over a conversation that
  exists (a transcript Temple hadn't seen yet, a Claude config folder
  Temple doesn't scan), which is worse than a visible error. On a host,
  when the run's conversation was never confirmed and the check after the
  stop finds none (or can't tell), the tab asks whether to start a new
  session instead.
- **A host's login environment is read again** (Mentes 976a0614,
  2026-12-07): the PATH, Claude's config root and Codex's home were cached
  for the connection, so a CLI installed or moved since the first query
  wasn't found by Restart. The request belongs to the restarted tab
  (`RemoteTabState.freshEnvironment`, `OpenRequest.freshEnvironment`): it
  goes with that tab's opens, a decision's follow-up and a Reconnect
  included, until one of them creates a run and the tab's terminal for it
  starts, or an open is refused and the tab loses its remote state. An
  attach never spends it: a request left over only means the tab's next
  new run reads the login shell again, which costs a few seconds at most.
  Spending it on signs that the run had answered (a title, the pane's
  report) was tried and dropped in review: a shell's title can come before
  tmux attaches. A run it creates launches without the cache,
  its script asking the login shell for PATH and both roots, as a first
  launch does. A resume still starts against the root its conversation
  was found in; a login shell that doesn't answer in time leaves ssh's
  own environment, as for any launch. Two designs were dropped in review:
  dropping the cache let queries running at the same moment race the reset
  and fall back to ssh's default PATH (a healthy host looked broken), and
  a per-host "next launch is fresh" count could be spent by another tab's
  open while the restart's was still out.
- **The running-sessions list** restarts the session's tab when one is
  open here and shows that run; otherwise it opens the session in a tab,
  as Open does, and restarts it once attached to that same run, within a
  minute (`restartOnAttach`, spent on the first attach either way). A run
  that ended in between was created anew by that open, which is the
  restart already. A tab here showing another run of the session (kept by
  Resume anyway) is never restarted for this one, and the list offers no
  Restart for it.

## ADR-050 — An Antigravity tab on this Mac follows its process across `/clear`

**Date:** 2026-12-04 · **Status:** Accepted. Amends ADR-043 ("`/clear` is not followed yet")

After `/clear` (or `/new`) an `agy` process starts a new conversation and
keeps running; after its own `/resume` it loads another. Temple went on
crediting the tab's first conversation: its title and activity, and a
restored tab resumed it (Mentes 964cff8d). Claude has the same limitation
and nothing to follow it by (ADR-029). `agy` has: the one lock it holds
open names the conversation loaded, and it moves to the new id's
(SESSION-FORMATS, "Presence locks and processes").

**Decisions.**

- **Every Antigravity launch on this Mac is watched for its life.** The
  watch ADR-043 ran until a provisional tab adopted its id now starts for
  resumed tabs too and keeps running after an adoption, every 2 s instead of
  every second (`processFollowInterval`). It ends as before: at the
  process's end, a changed start time, or the tab letting go of its launch.
- **A move is a join, then a rebind of the tab's id.** The new conversation
  is joined first (`created` when it is newer than the launch, `opened`
  when `/resume` loaded an older one, as ADR-043 decides it); only a written
  join moves the tab, and a failed write is tried again at the next ask.
  Then the tab's id changes: its title, activity, process registration and
  saved tab follow, and the launch's folder is recorded on the new row as a
  tab-sourced fact. The tab's transcript hint becomes the new
  conversation's file, and marks carried from the old row are dropped. The old row is not touched: it is an ordinary row that
  no tab shows.
- **Not before something is asked in it.** `/clear` makes the new
  conversation's database and a 0-step summary row at once, and a lone
  slash command can leave one too (SESSION-FORMATS). A lock naming such a
  conversation is neither adopted nor followed until it parses as one (a
  prompt, or steps: `ProcessIdentity.session`'s `begun`, read with the
  store's own summary read, and only for a lock that isn't the tab's
  current conversation). Otherwise a `/clear` then another `/clear` would
  leave a row Temple made with nothing in it, which no proof of absence
  would ever remove (ADR-038). This also changes ADR-043's adoption: a new
  tab whose first input was a slash command stays provisional until a
  prompt.
- **Declined, not forced.** A conversation another agent holds on this host
  (the join's conflict), or that another tab here already shows, is not
  followed, and not asked about again while the process keeps it loaded;
  once the process loads another, coming back to it is asked afresh. The
  tab stays where it was. A new tab refused this way stays new and keeps
  watching, so a later conversation of its own is still adopted.
- **Nothing moves once quitting starts.** The watch stops and `follow`
  refuses, as the tab set is frozen for restore.
- **This Mac only, for now** (the watch starts only for a tab on this Mac;
  a host's launch reports no process anyway). A host's run is claimed once in
  `remote-state.sqlite` and its id is fixed from then on (ADR-044); moving
  a claim is a change to the remote store's rules, which several Temples
  may share, and is left for its own decision. Until then a host's
  Antigravity tab keeps ADR-043's limitation.

## ADR-051 — Ghostty v1.4.0, and what Temple changed for it

**Date:** 2026-12-04 · **Status:** Accepted

Temple pinned Ghostty v1.3.1 with one backported patch (ADR-026), and no Mac
could build that engine any more. v1.4.0 (2026-10-27) carries the patch,
builds with Zig 0.17.0 against the current SDK, and changes the embedding
API and some defaults. Mentes 0d183379.

**Workarounds removed.**

- Patch 0001 (upstream `14d9e600ac`): in the tag. v1.4.0 also stops the
  display link while a surface is hidden or idle and releases a hidden
  surface's GPU resources, the follow-up ADR-026 left out.
- The `xcrun` SDK shim and the `libtool` re-pack shim in `build-ghostty.sh`
  (Zig 0.15's arm64e and archive-alignment failures), and the workflow's
  `macos-15` engine job with its Xcode 16.4 SDK. The engine job now runs on
  the app's `xcode-27` runner and Xcode. The one new prerequisite is Xcode's
  Metal toolchain, which the script checks for.

**Kept, deliberately.** Focus is still reported as unfocused while a tab's
window is covered (`GhosttySurfaceView.syncRendererState`). v1.4.0 no
longer needs it for CPU, but with focus reporting on, agents read it to
decide whether to notify.

**Adapted to the API and defaults.**

- **The clipboard read API.** A read now names the MIME types it wants and
  returns a result (started, unavailable, unsupported); a confirmation
  passes typed contents with a length. Temple serves `text/plain` on the
  standard clipboard only, reads data by its length (it is not
  NUL-terminated), and keeps ⌘V of an image or a file as a handoff.
- **A program's clipboard read is denied.** Since the first scaffold, the
  confirm callback auto-confirmed every read, so any program in a tab, or
  any output it printed, could read the Mac clipboard with OSC 52 without
  anyone being asked. Now only the person's own paste (one paste protection
  stopped) is confirmed; OSC 52, kitty and listing reads are denied through
  `ghostty_surface_deny_clipboard_request`, which answers OSC 52 with empty
  contents so the program is not left waiting, an empty clipboard
  included (the read is answered with no text, so it still reaches the
  denial). Writes are unchanged (`clipboard-write = allow`: a host's tmux
  copies this way), under any of the names libghostty takes for plain text
  (`text/plain;charset=utf-8`, `UTF8_STRING`, …), not only `text/plain`.
  One read passes without Temple's say, by the kitty protocol's design: in
  its paste mode, the person's ⌘V sends the program a paste event carrying
  a one-time password, and the read that follows with it is that paste.
  Temple never grants more (`remember` is always false). A program that
  held the password and read later would get what was copied by then;
  kitty itself behaves the same, and the password is good for one read.
  A listing (that paste mode asking what the clipboard holds) names text
  only when there is some, and never takes the ⌘V file handoff, which
  would type the path beside the paste event.
- **`copy-on-select = clipboard` is pinned.** v1.4.0 made the macOS default
  `none`. Under v1.3.1 the default (`true`) fell back to the standard
  clipboard, since Temple has no selection clipboard, so selecting copied;
  pinned so it still does.
- **Input methods,** ported from upstream's macOS app: a lone control
  character while composing (the Return or Esc that ends a composition) is
  the input method's and is not sent (`a43cc02eb`); text an input method
  commits outside a key press (IME, dictation, the emoji picker) is sent as
  typed text, not pasted (`ecbeb60ca`), whole, as upstream sends it: the
  key-text filter would drop dictation's "\nnext paragraph". Drops still
  paste (`550151882`).
- `GhosttyRuntimeTests` now loads Temple's generated `ghostty.conf` and
  fails on any diagnostic, so a renamed or dropped key in a later bump is a
  test failure, not a silently ignored line.

**Considered, not taken.**

- `ghostty_surface_foreground_pid` in place of Temple's own agent pid
  (Restart, ADR-049). It reports the terminal's foreground process group,
  which is the agent only while nothing else is in the foreground; Temple's
  launch wrapper knows the agent's pid exactly.
- OSC 7501 agent status, the protocol Claude Code reports through. Now that
  the engine can carry it, it is its own decision: Mentes 4f6f0224, taken
  in ADR-052.

Unchanged and accepted: scrollback defaults to 50 MB per surface, compressed
(it was 10 MB); Temple sets no limit of its own.


## ADR-052 — Agents report their own state (OSC 7501), through a patch of Temple's own

**Date:** 2026-12-05 · **Status:** Accepted; amended by ADR-061 (the command line's `activity` and `wait` take a report's `blocked`, `working` and an `error` after a sent message from here, and turn ends from the transcript; the sidebar's heuristic decides neither)

Temple guesses a tab's state from what the terminal shows it (Item E): a
title change or Return means working, a bell or OSC 9/777 means stopped,
15 s of quiet means idle. Each is a guess about a program that knows its
own state. Claude Code, Codex and Antigravity report it with the program
status protocol (OSC 7501, revision 0.4); research in
docs/designs/program-status-osc7501.md. Mentes 4f6f0224.

**What stood in the way.** Ghostty v1.4.0 parses OSC 7501, but only
libghostty-vt hands reports to an embedder (its `program_status` effect).
The app runtime Temple embeds leaves `.program_status` unimplemented in
`termio/stream_handler.zig`: reports are dropped and `OSC 7501 ; ?` gets no
answer. Claude Code and Antigravity report only after that answer. Upstream
`main` is the same, with no PR or issue to change it.

**Decisions.**

- **Carry a patch of Temple's own:** `Patches/ghostty/0001-temple-forward-program-status.patch`,
  the one exception to ADR-026's upstream-only rule, approved by the owner.
  It is kept to the plumbing libghostty-vt already has: the stream handler
  answers the query with libghostty's own fixed reply (`query_reply`) and
  passes each valid report, copied, to the surface; the surface turns it
  into a new apprt action, `GHOSTTY_ACTION_PROGRAM_STATUS` (state, kind,
  progress, and the id, app, title and message text, decoded exactly as
  libghostty-vt's C API does). The action logs no text. It adds no parsing
  or policy: records, lifetime and display stay the embedder's, as the
  library intends. GTK lists it as unimplemented. Drop the patch when
  upstream forwards program status to the apprt, and move to its API.
- **The agent's root record decides the tab's activity** once one has
  arrived, for the rest of that spawn: `working` → running; `blocked` →
  needs attention in any tab, kept while you look at it (it can't go on
  without you) until the agent moves on; `done` and `error` → needs
  attention in a background tab, idle in the tab you're on; `idle` and a
  root `clear` → idle in the tab you're on. In a background tab, `idle`
  right after `working` is a turn that ended out of sight without saying
  done, so it needs attention too; attention a background tab already had
  is kept until you look (its work is still unseen), except a `blocked` you
  had looked at, which clears when the agent moves on. Temple remembers the
  last `blocked`, `done` or `error` report you looked at: the same report
  sent again with nothing between is not news (a seen `done` stays gray, a
  seen prompt stays seen), while a different report, or one after
  `working`, wants you again. A `clear` before any state report leaves the
  inference in charge.
- **The inference stands aside for that spawn**, as the specification asks
  a terminal to do for OSC 9;4: the settle timer doesn't decay it, a title
  doesn't promote it, Return doesn't mark it running, and a bell doesn't
  change it. A bell or OSC 9/777 still posts the notification the agent
  asked for; the reports post none themselves, so a turn that ends with
  both a report and a notification is announced once. A new spawn starts
  with no record and the inference back.
- **Only the root record counts.** Child records (Claude's subagents,
  Antigravity's background work) are ignored for now.
- **Tabs on a host are unchanged.** tmux drops the sequence, and a report
  that did arrive there is ignored, so remote tabs keep the inference.
- **The command line reports the record as sent:** `program_status`
  (`state`, `kind`, `progress`, `app`, `title`, `message`, `at`) on
  `sessions get/open/ls`, in memory only, like `last_notification`. No
  protocol bump: the field is optional both ways.
- **No new words in the window.** The dot and its tooltip are unchanged; a
  blocked agent's kind is on the record (and the command line) and could
  later say why a tab wants you.

**Measured.** Captured 2026-12-05 through a pty that answered the query:
Claude Code 2.1.337 probes, then sends `idle`, `working` (with a message),
`blocked kind=permission` ("approve Bash: …"), `idle` after Esc, ended
with BEL. Codex 0.174.0 reports without asking (ST-terminated) and sends
`clear` on exit. Antigravity 1.5.25 probes and reports `blocked` on its own
folder-trust prompt. All three end a finished turn with `working` → `done`.
The three captured sequences above are replayed byte for byte through the
real engine (`GhosttyProgramStatusTests`). The model tests
(`ProgramStatusTests`) cover representative transitions as reports:
Claude Code's turn and permission prompt, Antigravity's trust prompt and
finished turn, and the `working` → `done` turn all three share.

**Known limit.** Claude Code sends nothing while
the value of `CLAUDE_CODE_DISABLE_TERMINAL_TITLE` it ends up with (from
the environment and its settings files' `env`, which override one another)
is non-empty (a JavaScript truthiness test in 2.1.337, so `0` and `false`
count): its capability check treats tab writes as off, and the one switch
covers titles and reports.
Temple doesn't override a person's setting (AGENTS.md: a user override
wins); FEATURES.md ("Notifications & activity") tells the person how to
check a tab and what removing the variable costs.

**Accepted.** A report longer than 255 bytes travels to the app thread on
the heap, and Ghostty drops a message whose surface has closed without
freeing it (as it does `pwd_change` and clipboard writes): a few KB leak if
a tab closes with such a report still queued. Fixing it means patching
`App.zig` too. The spec's other lifetime ends (a new shell prompt, a full
reset) don't arise: a Temple tab is one agent process (ADR-010), and its
exit ends the record with the tab.

**Amends ADR-026:** its patches are upstream commits, except this one.

## ADR-053 — ⌘P's row scrolls at its edge, not around its middle

**Date:** 2026-12-08 · **Status:** Accepted

When more projects are open than the window shows, ⌘P's row of tiles
scrolls, cutting the last tile in half so it is plain there are more. It
used to hold the selection on the middle slot: the selection walked to
the middle, then the row slid under it, then the selection walked on at
the end. With an even number of whole tiles the middle was taken one
slot early (the 4th of 8½), so the row moved a tile before the selection
reached the middle (owner, 2026-12-08).

**Decision.** The row scrolls only when the selection would leave the
whole tiles, and by as little as that takes: the selection walks a still
row to the last whole tile, then the row moves one tile a tap, the half
tile beyond showing what comes next. Walking back, the row moves only
once the selection passes the leading edge. Wrapping (last to first, or
⌘⇧P from the first) jumps the row to the other end, flush there.

**Why.** This is how a Mac list follows its selection (Finder, Xcode's
navigator, menus), and it fits ⌘P's order: most recently used first, so
nearly every switch lands in the first few tiles, where the row now never
moves. Release-to-land is often done without reading the row; a row that
moves under you makes you find your place again. Centring keeps more
context on both sides deep in the row, which most-recent-first rarely
visits. Shrinking the tiles to fit, as ⌘⇥ does, was rejected: every tile
is the same folder, told apart by its name, which would not survive it.

`ProjectSwitcherHUD.firstVisible` holds the rule and
`ProjectSwitcherLayoutTests` pins it. `make demo DEMO_PROJECTS=16` opens a
tab in 16 demo projects, enough to see the row scroll at any window width.

## ADR-054 — Claude Code's "Claude Code" is not a name

**Date:** 2026-12-08 · **Status:** Accepted

When Claude Code sets its own terminal title (`CLAUDE_CODE_DISABLE_TERMINAL_TITLE`
unset), it titles the tab "Claude Code" (on some versions behind a status
glyph, "✳ Claude Code") until it names the session after its topic. It
names a session once, near its first prompt, and writes that name into the
transcript as `ai-title` records; a session started with titles off has no
name, and resuming it with titles on does not give it one (Claude Code
2.1.339; SESSION-FORMATS.md). Temple recorded every title a tab got as the
session's title, so the 0.18.1 upgrade, which relaunched every tab, saved
"Claude Code" over twelve real names (owner, 2026-12-08).

**Decision.**

- "Claude Code", with any leading run of non-letters, is a title that names
  nothing for a Claude session (`Agent.isGenericTitle`, part of
  `isPlaceholderTitle`). From a tab it is activity, as any title change, but
  it replaces neither the tab's title nor the row's.
- A row whose title names nothing is filled like a row with none: the
  transcript's title fact replaces it (`SessionState.titleIsMissing`, used by
  the engine's wanted fields and both fill statements). This is the one
  exception to "fills are NULL-only", and it is narrow: such a title is
  already shown as no title, and a recorded fact or the first prompt is never
  worse. A real title is never replaced by a fill, and a fact that names
  nothing itself (a first prompt of "Claude Code") fills nothing. The
  retitle went to `generated_title` too, and the open-time reconcile copies
  that column over `title`, so a fill that replaces such a title clears a
  `generated_title` that names nothing. A saved tab's title stands in for
  such a row title on restore and resume.
- A Claude `/rename` to exactly "Claude Code" reads as no name. Accepted:
  the words are the CLI's own default, and the tab's title, the first prompt
  or a rename in Temple still name the session.
- Claude's recorded title is now the last `custom-title` (a `/rename`), else
  the last `ai-title`, else the old `summary`. A session Claude named in
  another terminal, or one Temple first sees in History, takes that name.
  The facts version moves to 4, so summaries kept across launches are read
  again.

**Not done.** No "newest wins" between a tab's title and the file's: the
`ai-title` is the same words Claude sets on its tab, so they do not disagree.
A rename in Temple still wins over both. Codex and Antigravity have no
generic title known to Temple; none was found among the saved rows. The
twelve names lost were tab-titler's, which no transcript records; they come
back only from tab-titler's own cache.

**Why.** Claude Code's own titles are the default for everyone who does not
set the variable, so every Temple restart was erasing the names of every tab
not prompted since. Treating the words as "no name" reuses the rule rows
already follow for "claude: storefront", and reading `ai-title` gives Temple
the name in the one place Claude records it.

## ADR-055 — Antigravity's mark keeps its own colours

**Date:** 2026-12-08 · **Status:** Accepted

Temple drew Antigravity's mark as a one-colour arch tinted to the text, like
Codex's. It was also the wrong shape: Antigravity's own mark is a peaked
"A" whose legs flare out, not a round arch. Next to Claude Code's
terracotta star it did not read as Antigravity at all (owner: "making it
pure black doesn't look like its original logo"). Mentes 1eaf7235.

**Decisions.**

- **Redrawn, not copied.** `Resources/antigravity.svg` is Temple's own
  drawing of the shape, measured row by row from the app's icon: a blue
  body with a green, yellow, orange and red crown that fades into it. No
  artwork is taken from Antigravity's bundle.
- **Not a template.** `Agent.markIsTemplate` is true for Codex alone, so
  Antigravity's mark keeps its colours in every place a mark is drawn:
  tabs, the sidebar, `⌘K`, `⌃⇥`, History, the launcher, menus and
  Settings. An exited tab still greys it (`.grayscale`).
- **Two copies of the path, no `<use>`.** macOS's SVG renderer (CoreSVG)
  dropped the masked crown when it was drawn through `<use>`; the file
  repeats the path instead.

## ADR-056 — A working agent's mark moves, in that agent's manner

**Date:** 2026-12-08 · **Status:** Accepted

Claude Code animates its own star while it works; Temple showed a still
mark and a green dot. The owner asked for the mark to move in the tab and
the switchers, each agent in its own style, and chose the motions from
mockups (Mentes 5b758410). Rejected on the way: a mark that turns (not
noticeable at tab size), a spinner beside the mark (two icons), a spinner
in place of the mark (Codex and Antigravity looked alike), and a quick
sweep (too fast). Third-party animations were inspiration only; nothing of
theirs is shipped.

**Decisions.**

- **The motions.** Claude Code: its spinner's glyphs (· ✢ ✳ ✶ ✻ ✽ and
  back), about 120 ms each, in its terracotta, in place of the mark.
  Codex and Antigravity: the mark dimmed, with a band at full strength
  crossing it left to right every 1.4 s. Codex's mark is in the text
  colour, Antigravity's in its own (ADR-055). `WorkingMark`,
  `WorkingMotion`.
- **Only on the agent's report.** It moves while the tab's own OSC 7501
  root record says `working` (ADR-052) and the process is alive
  (`SessionTab.agentReportsWorking`), never on Temple's guesses (a title,
  Return, quiet): a mark still moving after the agent stopped is worse
  than one that never moved. Tabs on a host have no reports (tmux drops
  them), so they keep the still mark and the dot.
- **It replaces the green dot** while it moves; the dot says the same
  thing. Blocked, done and error are unchanged: the mark is still and the
  orange dot pulses as before.
- **Where:** the tab chip and the `⌃⇥` switcher, the two places a glance
  at running work happens. The sidebar, `⌘K` and History keep the still
  mark: a list that moves in several rows at once is noise.
- **When it holds still:** with Reduce Motion on the mark is still and the
  green dot is back. In a window that is fully covered or minimized
  (`NSWindow.occlusionState`) the motion pauses on its frame, since
  nothing on screen would change and redrawing would only cost power.
  A tab whose process has exited never moves: a report read after the
  exit is ignored altogether, so it no longer turns an exited tab green
  and hides its launch-failure header (an ADR-052 gap found in review).
- **Not done: pausing marks scrolled out of sight.** Chips beyond the tab
  strip's edge and switcher rows below its fold keep moving. They are a
  few small views at 30 frames a second at most; measuring each one's
  visibility costs more code than the power it would save.

## ADR-057 — Temple's icon shimmers in the Dock and ⌘⇥ while an agent works

**Date:** 2026-12-08 · **Status:** Accepted

The owner asked whether Temple's icon could say, quietly, that an agent is
working, in the macOS app switcher. An experiment app that set
`NSApp.applicationIconImage` every 0.15 s showed the switcher redraws the
icon **live while held open**, and the Dock with it. Four treatments were
then run side by side in the real switcher (a fading cursor, a blinking
cursor, a glow in the doorway, a light across the copper). The owner
picked the light across the copper as the most subtle: no other app's
icon moves there, so it must be easy to ignore. Mentes ed58e336.

**Decisions.**

- **One signal for the whole app.** `OpenSessionsModel.tabs` holds every
  tab of every project, so "an agent is working" is
  `tabs.contains(where: \.agentReportsWorking)`, the tab marks' own rule
  (ADR-056): the agent's OSC 7501 report, a live process, this Mac. The
  model does not republish a tab's changes, so `AgentsWorkingTracker`
  watches the list and each tab's report and state.
- **No flicker between turns.** It starts at once and stops two seconds
  after the last agent goes quiet, if none has started again. A `working`
  report restarts that hold the moment it arrives, even when `done`
  follows in the same run-loop turn.
- **Quitting stops it at once** (`AppModel.quitStarted`): the drain
  freezes the tab set, so the agents' exits never reach the tracker.
- **The motion.** A white light at 28% crosses the copper alone (a mask
  of the icon's own copper pixels, so the ground and the prompt never
  change) at 0.45 icon widths a second, then the icon rests until 4 s
  are up. The light fades to transparent white: fading to `.clear`
  (transparent black) left dark fringes.
- **Cost, measured.** Each icon set costs Temple and the Dock. Drawing
  each frame when set cost about 32% of a core; frames rendered once as
  256 px bitmaps, 6.5% for the app and 4.5% for the Dock at 10 frames a
  second without a rest. Crossing only the copper at 8 frames a second
  and resting for the remainder is what ships; nothing is set while it
  rests, or while no agent works.
- **Holds still** with Reduce Motion on, while the screens sleep, and
  while another user's session is in front, read at launch as well as
  on change. Stopping sets the icon back to `nil`, the bundle's own,
  once; the Dock shows the bundle's icon for an app that is not running.
- **Alerts and About show the bundle's icon.** AppKit gives an alert and
  the About panel the app's current icon, and the quit prompt ("an agent
  is still working") comes up exactly while the icon shimmers. The quit
  prompt and both About items pass the bundle's icon explicitly. Known
  and accepted: SwiftUI's `.alert`s (close a working tab, Restart?) take
  whatever frame is current when they open, at most a faint light on the
  copper of a small icon.
- **Both entry points.** `AppStartup` makes it, so the SwiftPM binary
  and the .app both have it. The bare SwiftPM binary has a generic icon
  with no copper, so there it does nothing.


## ADR-058 — ⌘P's tiles: one caption for every tile, and dots that keep up

**Date:** 2026-12-08 · **Status:** Accepted

**Context.** The cold read of 2026-11-29 replaced the current project's
"current" with "You're here · N tabs open". In the owner's row it was the
longest caption and was cut off ("You're here · 2 tabs…"), and he found it
verbose: the tile already says it is the current project with a filled
folder and an outline, and the macOS app switcher labels its current app
in no way at all. Separately, a tile's dot (green: an agent there is
running; orange: one wants you) was computed from the model, which does
not republish a tab's state, so it kept the state it opened with while
⌘ was held. The project menu on the folder button beside the tabs had
the same gap.

**Decision.** Every tile's caption is the count alone, "N tab(s) open"
(⌘P lists only projects with tabs open). The current tile keeps its
filled folder and outline. A project's dot is `ProjectActivityDot`, which
watches each of the project's tabs (`$activity`) and is used by the ⌘P
tiles and the project menu's rows. A tab that moves project when its
host reports its real folder (`applyLaunchDirectory`) now announces the
model's change, so a tile on screen regroups its tabs.

**Not done.** The dot stays a dot, not the moving agent mark of ADR-056:
a project can hold several agents of different kinds, and no one mark
stands for them all.

---

## ADR-059 — Usage comes from the agents' own CLIs

**Date:** 2026-12-08 · **Status:** Accepted (amends ADR-035; extends ADR-047 to Claude and Codex)

**Context.** ADR-035 left one prompt per token refresh, and in practice that
meant one on every launch: Claude Code rewrites its Keychain item when it
refreshes the token, the rewrite drops Temple from the item's access list,
and the meter showed nothing until the refresh control was clicked and the
Keychain password typed. The owner stopped using the meter over it and ran
ccmeter instead. Codex showed only the snapshot of the last Codex turn, and
its plan as a raw backend id ("Self_Serve_Business_Prolite").

Both CLIs will answer the question themselves (measured 2026-12-09, claude
2.1.340, codex 0.174.0). Claude Code's stream-json control channel has
`get_usage`, which returns the usage endpoint's own payload, read by the
CLI with its own sign-in; `initialize` says which sign-in that is. Codex's
app-server has `account/rateLimits/read`, the numbers `/status` shows,
fetched from OpenAI now. agy already works this way (ADR-047).

**Decisions.**

- **Ask the CLI the sessions run** (`ToolchainModel.runnablePath`), with
  Temple's own environment, the one a new session gets. The figures are
  then those of the sign-in a new session would use, on any machine, with
  no comparison of accounts. (Within limits: the probe runs without a
  session's extra arguments and outside its project folder, so a provider
  chosen there is not seen.) Claude Code reads its own Keychain item, which
  trusts the tool it writes with, and refreshes an expired token itself:
  Temple needs no grant of its own, and on this route never holds the
  token. A locked login keychain could still ask, in the CLI's process, so
  no poll runs while the screen is locked. The probe runs `claude -p` in
  stream-json with hooks, MCP servers (claude.ai's included) and session
  saving off, in an empty folder, and sends the two control requests and
  no prompt; it costs nothing and takes about a second.
- **When `get_usage` has no windows, the account report decides.** Signed
  out (`tokenSource: none`): say so and keep polling, no breaker, since
  nothing can prompt. An API key, a gateway's bearer, or Bedrock/Vertex:
  there are no plan limits; say so, send nothing. A login that returned
  none this time: a transient failure (the last figures stay). A
  setup-token (`CLAUDE_CODE_OAUTH_TOKEN`) can run models but not read
  usage, so Temple sends one one-token request with it (ccmeter's and
  Claude Code's own quota check) and reads `anthropic-ratelimit-unified-*`
  from the reply's headers. The token is the environment's, which is the
  one Claude Code itself reported using; a Keychain login on the same Mac
  may be another account and is never substituted. That read is a small
  model request (a few input tokens, one output token), so the five-minute
  poll sends one at most every 15 minutes, counted from when the last was
  sent, whatever it answered.
- **The account report holds even when `get_usage` fails.** An older CLI
  that rejects `get_usage` after reporting a setup-token, an API key or no
  sign-in is answered by that report, not by the fallback. With no report
  at all, the fallback runs only when nothing in the environment points
  away from the Keychain login (`CLAUDE_CODE_OAUTH_TOKEN`,
  `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `CLAUDE_CODE_USE_BEDROCK` /
  `_VERTEX` / `_FOUNDRY`).
- **Codex: its background server, then a short-lived app-server, then the
  snapshot.** When Codex's managed server is running for the session's
  `CODEX_HOME`, Temple talks to its unix socket (WebSocket frames, as
  ccmeter does), which starts nothing. Otherwise it runs `codex app-server`
  for the one request; Codex exits on end of input before answering, so
  stdin stays open until the answer is in (`SupervisedCommand`'s
  `input`/`answered`). The socket, and the process answering on it, must
  belong to this user, and the upgrade must answer the request's key.
  The request is account-wide (no thread), so it reports the account
  Codex is signed in with. Signed out, an API key, a provider without plan
  limits, and a spend-only provider each say so and clear the figures, and
  that stands through failed reads until Codex says otherwise. Any other
  failure falls back to the rollout-log snapshot under the same
  `CODEX_HOME`, with its "As of the last Codex turn" line; a live reading
  on screen is kept over an older snapshot, with "Couldn't refresh" after
  three misses. Only five-hour and weekly windows are shown: Codex has
  others (a month, two hours) the card has no words for.
- **The in-process read stays as the fallback** for when the CLI can't be
  asked (none detected, too old for `get_usage`, timed out). It is the one
  path that can need a Keychain prompt, and ADR-035's rules still hold for
  it, except that its breaker now holds back only the fallback: the CLI is
  still asked on every poll. At launch Claude waits for the first
  toolchain detection instead of falling back while `claude` is merely not
  known yet. A demo never runs the fallback.
- **Each provider shows its answer when it has it**: a slow Codex read
  does not hold Claude's figures, nor a Keychain prompt Codex's.
- **Codex plans use Codex's own names** (`codex-rs/tui/src/subscription.rs`):
  Pro 200, Pro 100, Business, Business Premium, Enterprise, Edu,
  Academic Researchers…; an id it does not list drops `self_serve_` and
  reads as words. Claude's badge is unchanged.
- **Polls nobody can see are skipped.** Each poll now starts a process, so
  the five-minute timer does nothing while Temple is hidden or the screen
  is locked (asked of the session when the timer fires, so a launch into a
  locked session counts); unlocking reads at once, as activation does. A
  hidden or paced poll never counts toward "Couldn't refresh"; one skipped
  by the breaker does, as before.
- A demo asks only a `claude` or `codex` its own settings name, as for agy.

**Considered and rejected.**

- *This is ADR-035's rejected `security` route again.* It is not. That
  route would have had Temple take the secret through a tool the user
  trusted for Claude Code. Here Temple never sees the token: it asks the
  user's own CLI, the one it runs in every Claude tab, a question the CLI
  answers to any caller (as its `/usage` does).
- *Compare the setup-token's account with the Keychain login's.* Worked on
  this laptop, but it guesses what a machine's sessions use. The CLI's own
  account report says it.
- *Strip `CLAUDE_CODE_OAUTH_TOKEN` from the probe to force the login.* That
  would show a different account from the one the sessions use whenever
  the two differ.
- *Always use the quota headers.* Costs a token per read for every user
  when the free `get_usage` answers for most.

**Not done.** A reply in flight when a Command changes in Settings can
still land once; the next poll corrects it. A Command that is a wrapper
setting its own `CLAUDE_CODE_OAUTH_TOKEN` is reported by name only, so the
paid read uses Temple's environment's token. A message with no figures
anywhere (a Claude-only user who signs out) has no footer to open the card
from: the footer shows numbers or nothing (ADR-035), as before. A socket this user deliberately
forwards (ssh) into Codex's own private socket folder passes the checks
and would be asked; nothing short of Codex's server identifying itself
could tell it apart. With `CLAUDE_CONFIG_DIR` set, Claude's fallback is
off, since the in-process reader cannot tell that profile's sign-in from
the default's.

**Risks.** `get_usage` is marked experimental, and the app-server method
and the background server's socket are Codex's internals. Each failure
is a fallback to what shipped before, never an error, and usage.log says
which path answered. CLI error text is not logged, only what kind of
failure it was.

---

## ADR-060 — The UX audit of 2026-12: panels over a dimmed page, columns that hold

**Date:** 2026-12-09 · **Status:** Accepted

**Context.** An independent read of every surface, from screenshots and the
code, found defects visible in the pixels. In dark mode a floating panel
was the page's own colour (`windowBackgroundColor`), its shadow invisible
on near-black, and nothing dimmed what was beside it: the launcher's
banner button read as part of `⌘K`. `⌘K`, `⌃⇥` and the launcher's
Continue rows cut titles off ~130–200 pt short of the project name,
because a `.frame(maxWidth: cap)` on the name is flexible up to its cap
and the stack hands it the cap; History had already found and fixed this
with a measured column. History's project names jumped 66 pt on every
row whose status slot was empty: a `.frame(width:)` around a
`@ViewBuilder` that draws nothing is dropped with it (`⌘K` had already
found and fixed this with a clear fill). `⌘/` and `⌘P` were centred on
the window, so beside the sidebar they sat off to its side, and `⌘P`,
sized to the window, crossed the sidebar's edge. The shell-PATH warning
("may not find your tools") wore the red octagon of a blocker.

**Decisions.**

- **Shared parts, so a fix found once holds everywhere.** `FixedSlot`
  (a slot that keeps its width when empty) and `TitleMetaLayout` (the
  title gets every point the label doesn't need; the label takes its
  natural width, up to a cap only while the title needs the room) live in
  `Theme.swift`. `TitleMetaLayout` measures only its two leaves and
  answers for exactly the width it is offered, which is why the launcher,
  a detail-pane page, may use it (AGENTS.md's measuring-modifier rule);
  `SidebarTitlebarInsetTests` and `TitleBandHeightTests` pass with it.
- **Floating overlays (`⌘K`, `⌘N`, `⌘/`, `⌃⇥`, `⌘P`) leave the window
  undimmed**, matching Spotlight, Raycast, and the macOS app switcher (a scrim
  plus a separate `0.14 s` tab-strip opacity fade created an uneven two-step
  flash on `⌘K`/`⌘N`; removed 2026-12-09). Clicking anywhere outside a panel
  dismisses it; for the three modal panels (`⌘K`, `⌘N`, `⌘/`), clicks on the
  tab strip also route to the backdrop so they dismiss instead of mutating tabs.
  Every opaque panel's and popover's dark surface is one step above the page
  (`Palette.floatingSurface`) with a shadow that shows on it, while `⌘P` uses
  native macOS 26+ Liquid Glass (`.hudGlassChrome()`, `.glassEffect(.regular)`
  with `NSVisualEffectView` fallback on macOS 14–15) to match macOS's `⌘⇥` app
  switcher. Panels use opacity fade only (a 98% `.scaleEffect` entrance inside
  `NSHostingView` shifted embedded `NSScrollView` origins by +4 pt and caused a
  visible jerk on the first `⌃⇥` step; removed 2026-12-09).
- **Every floating overlay (`⌘K`, `⌘N`, `⌃⇥`, `⌘P`, `⌘/`) centres
  horizontally over the detail pane** (`PaneLayout`, fed by the sidebar's
  measured width, published apart from `AppModel` so a sidebar drag redraws
  only an open overlay, and re-centring on the full window when the sidebar
  hides). Fixed-width panels (`⌘K`, `⌘N`, `⌃⇥`, `⌘/`) fall back toward the
  window's centre as far as their margins need; `⌘P` is bounded horizontally
  by the pane and uses the window only when the pane is too narrow for a tile
  and a half. Vertically, search/list panels (`⌘K`, `⌘N`, `⌃⇥`) anchor their
  top edge so results never bounce while filtering, adapting to window height
  (Spotlight-high at 15% on laptop-sized windows `<= 960 pt`, smoothly
  blending to vertically centred on tall monitor windows `>= 1260 pt`), while
  `⌘P` (like macOS `⌘⇥`) and `⌘/` stay vertically centred.
- **`⌘P`'s current tile is its filled folder alone,** dimmed to ~34–38% alpha
  when another tile is selected so a solid dark silhouette never steals focus
  from the destination tile (amends ADR-058's "filled folder and outline"). The
  tile row is symmetrically centred inside a `36 pt`-radius Liquid Glass pill
  (`22 pt` vertical margin, `20 pt` concentric focus plate) with the switching
  hint tucked into the bottom margin at `Palette.quietText`.
- **Browser-style figure-ground polarity on the tab strip.** When tabs are open,
  the detail titlebar carries a muted trough (`Palette.tabStripBackground`) with
  a `1 pt` bottom hairline behind the titlebar accessory; the active tab lifts
  onto `Palette.activeTabSurface` (`#FFFFFF` light / `#1C1C1F` Adwaita Dark)
  inside an attached silhouette (`AttachedTabShape`: `12 pt` top corners, `6 pt`
  concave bottom flares, open bottom edge) so it covers the divider under it and
  merges seamlessly into the terminal below. Session colour marks use a curated
  adaptive 7-colour sRGB palette (`TabColorMark`) rather than raw `.system*`
  colours, and active coloured tabs share the same quiet neutral `Palette.hairline`
  outline as uncoloured tabs. Full taste guide and rejected alternatives live in
  `docs/DESIGN.md`.
- **`⌘K` and `⌘N` say their keys at their foot,** as the switchers'
  "Release ⌃ to switch" does. No "Open" / "Recent" sections in `⌘K`: its
  empty-query list is open sessions only, so a header would only name the
  whole list.
- **`⌘N` shows the agent it starts** where `⌘K` has its magnifier; a click
  on it or `⇥` / `⇧⇥` changes it. Not a bare `⌥`: in the field, `⌥`
  composes accented letters, and `⌥⌘N` already retargets the open picker.
- **The shell-PATH warning is a warning** (orange triangle). A card that
  holds a blocker is tinted red, so icon and card agree.
- **Smaller consistency fixes:** Settings' cards fill History's title/text
  column (the titles keep their shared edge; the form was 720 pt, left-aligned,
  while History's row backgrounds still extend 12 pt past its text edges);
  section headers sit on the card's edge; one corner-radius scale
  (`Radius`: panel 16, card 12, control 8, row 7, nested shapes
  concentric, `.continuous` squircles everywhere); small trailing text (ages, times, key hints, panel footers)
  at `Palette.quietText` instead of `.tertiary` (~2.3:1 on the dark page);
  ages in `⌘N` as the sidebar shows them ("5m"); `⌘/`'s keycaps in SF Pro
  as a menu draws them, `↩` for Return; the launcher's masthead in the
  app's face, not the rounded design used nowhere else; action labels in
  title case ("Choose Folder…", "New Session in Another Project…"); the
  usage meter's tooltip names the winning limit (including Antigravity's model
  group when multiple groups are shown); the empty Hosts
  sheet is one pane; the sidebar's list fades out above a notice.

**Not done.** The selected tab chip still fills the title band's height:
full-height chips are the strip's design since it was built (bcca22c,
"Chips fill the band's full height"), not drift. `⌘P`'s tiles carry no
colour: colour marks are a session's, and projects have none.

## ADR-061 — Agents drive Temple sessions: new with a prompt, send, wait, read

**Date:** 2026-12-17 · **Status:** Accepted · **Design:** [docs/designs/agent-sessions.md](./designs/agent-sessions.md)

**Context.** The owner's goal: "any agents to work with any agents using
Temple as interface", so skills can have agents orchestrate other agents.
The command line (ADR-034) could list, open and close sessions; an agent
could start one but not give it work, know when it was done, or read what
it said. Each CLI has its own way in (`claude-msg`, `agy-msg`; Codex has
none for a running interactive session), so building on them would make a
skill speak three dialects.

**Decision.** Five building blocks on `temple sessions`, the same for
Claude Code, Codex and Antigravity, on this Mac and on hosts, open to every
caller (the owner: no access rules and no limits):

- **Handles.** `new` answers with a handle, `t-` and the tab's id, valid
  wherever an id is, so a session without an id yet (Codex, `agy`) can be
  waited on and talked to at once.
- **The first prompt goes on the agent's command line** at the spawn that
  creates the session, never typed: `claude -- <p>`, `codex -- <p>`,
  `agy --prompt-interactive=<p>` (a leading `-` works in all three this way,
  measured). On a host it travels in the staged launch, is written to a
  private file beside the launch record, and the pane appends it to the
  agent's argv and deletes it, so it never counts against tmux's command
  size. It is spent at that spawn: a restart resumes without it.
- **`send` types, then presses Return**, through the terminal's hand-off
  queue (a paste, 150 ms, then a Return key event), asking again at the
  hand-off and before Return whether the agent began to ask something (a
  Return would answer it) or the tab moved to another session. What Return does is the
  CLI's own default: Claude and Codex take a message into a running turn,
  `agy` queues it. No modes, no interrupt, no queue of Temple's. It refuses
  where Return would answer something else or reach nothing (`blocked`,
  `exited`, `not_launched`, `not_connected`). Control characters are
  removed, including C1, so no message can end the paste early. Host tab
  ssh gets `EscapeChar=none`, so a pasted `~.` cannot end the connection.
- **`wait` reads the transcript, the same rule everywhere**: the awaited
  message must be in the transcript after the mark (where the transcript
  ended when the first message not yet seen was sent; 0 for a launch
  prompt or a message sent before the transcript existed), found by its
  text among the messages it is owed (Antigravity joins two messages typed
  close together into one, accepted only when that one holds each text in
  order; counting is the fallback), and pinned where first seen; then the first turn end after it answers it (Claude `turn_duration` or an
  interrupted-request record, Codex `task_complete`/`turn_aborted`; `agy`
  has none, so its summary's `status` idle after a reply, or after a run
  seen once the message was in its conversation, since agy queues a
  message behind the running turn). A read that begins past the mark
  counts only if an earlier read saw the message. What is awaited is
  recorded as Return is pressed, so a send refused at the hand-off leaves
  nothing behind. Live reports (ADR-052) add `blocked` (a sign-in, `auth`,
  once it has stood four seconds: Antigravity reports one for the moment it
  signs itself in at launch), and `failed` for an `error` reported after the message,
  on this Mac. A tab that moves to another session (`/clear`, an in-agent
  resume) ends a wait as `closed` and drops what was awaited. Each session is read on its own, so a slow host holds up
  neither another session's answer nor the deadline. One request waits at
  most 120 s, under the socket's handler deadline; the command line asks
  again until its own `--timeout`. What is not knowable is not guessed: a
  session whose transcript exists but can't be read is not "stopped", and
  `send` refuses it (`transcript_unavailable`) rather than take a mark it
  can't place.
- **`read`** returns messages and replies from the same reader, bounded to
  256 KiB; `--screen` adds what the terminal shows.
- **`activity`** on `ls` and `get` (`working`, `stopped`, `blocked`,
  `exited`) comes from the agent's reports, a sent message not yet
  answered, then the transcript's last turn boundary whatever was awaited
  (a turn the agent began by itself after the answer is work), never the
  title heuristic; `close` refuses a working agent by the same facts, and
  on a host, where there are no live reports, treats a run that may be
  live with no evidence of rest as working (`--force` detaches it).

Refusals carry a stable `reason`, `--json` prints them as JSON on stdout,
and exit status 3 means a wait timed out. Protocol 6; abra moves with it,
and a protocol-5 `sessions.focused` (abra 0.3.1, released) is still
answered: it is unchanged but for added fields.

**Consequences.** The transcript is now a source of turn ends, read on
demand only while someone waits (`HostSessionSource.conversation`, local
and remote), never watched. A wait is reliable for one session given one
message at a time: a person typing into the same session meanwhile makes
the last message theirs. Handles live with their tab (a restart or a close
ends them; ids and `--host` remain). The command line's screen and input
reach any open tab, this Mac's or a host's (ADR-034 kept `send` for later
and screens to the focused tab; the owner: access is open, by design).
Codex writes its rollout at the first message, so a tab's first Return
asks for its id again (ADR-008's note). On a host there are no live reports, so a
dialog shows as a wait that times out (`read --screen` shows it). A folder
an agent has never trusted stops a new session at its trust question:
`wait` answers `blocked` and nothing in Temple answers it. Two new Codex
sessions in one folder start one after another, since Codex is matched to
its rollout by start time. Interrupt, choosing queue or steer, lineage and
`blocked` on hosts are later (the design's "Later").

## ADR-062 — An untitled row on a host is read again on a short schedule

**Date:** 2026-12-19 · **Status:** Accepted · **Design:** [docs/designs/remote-ssh.md](./designs/remote-ssh.md) ("Phase 2 as built")

**Context.** A new Antigravity tab on a host often stayed "Untitled
Session" until it was opened again. A remote source has no change stream
(ADR-036), so the engine reads a member only when something asks: the
tab's link, an open, a launch. That one read often comes before the agent
has named the session. `agy` writes its title to
`conversation_summaries.db`, a file the conversation's version doesn't
cover; a tab links at the first prompt, before `agy` has written the rows
that title it. A Codex rollout can likewise be read before its first prompt
lands. On this Mac the summaries file is watched (ADR-043) and every change
is an event. Claude and Codex tabs mostly hid the gap: their terminal title
names the tab and the row.

**Decision.** On a source without `.liveChanges`, a row that wants a title
is read again 2, 5, 15 and 60 s after each read that gave no title the fill
would write (`SessionEngine.titleRecheckDelays`; judged by
`SessionState.fillsTitle`, so a placeholder is no title). A recheck, once
due, forces a facts read past the parse backoff and past a cached
`.incomplete`. The pass that settles after it spends it, whether it read or
not; a pass that is dropped or listed again keeps it; a usable title, or
the row being titled another way, cancels it. After the fourth the row
waits until something else asks; an explicit open resets the count, as it
resets the parse budget. The engine still never writes the database: the
title arrives as ordinary authorized facts.

**Rejected.**
- *Poll the host's summaries file.* An ssh exec per host on a timer, for
  every host, forever, to serve a few seconds after each new session. It
  also fixes only Antigravity.
- *Make the summaries file part of the conversation's version.* Nothing
  remote asks whether a version changed, so nothing would notice.
- *Re-request the tab's session from the UI after each turn.* It only
  covers open tabs, and it puts engine scheduling in the window.

**Costs.** A remote row with no title anywhere costs four more listings
and reads after each launch or reconnect. A host that keeps dropping and
coming back gets four rechecks per reconnect for each untitled row. Review
declined that bound as acceptable: the retries during the outage are the
engine's existing transport backoff.

## ADR-063 — Programs in a tab can ask for the microphone

**Date:** 2026-12-21 · **Status:** Accepted

**Context.** Claude Code has a voice mode, and its binary carries the
audio-input entitlement. macOS judges a command-line program by the app
responsible for it, which in a tab is Temple (as with Full Disk Access,
ADR-020). Temple had neither a microphone usage description nor the
entitlement its hardened runtime needs, so macOS had nothing to ask with and
Temple never appeared in the Microphone list for a person to allow.

**Decision.** The app declares both: `NSMicrophoneUsageDescription` in
`App/Info.plist` and `com.apple.security.device.audio-input` in
`App/Temple.entitlements`. Temple records nothing and asks for nothing
itself; the prompt comes when a program in a tab first tries.
`Scripts/check-microphone.sh` reads both from the built, signed `.app` in
every release, since the demo runs another binary and cannot show either
missing.

**Costs.** The grant is Temple's, not one program's: once allowed, anything
run in a tab on this Mac can use the microphone, as in any terminal. Only the
microphone is declared; the camera and the rest of Ghostty's list wait for a
use. A session on a host is not covered, since ssh carries no audio. A
recorder that detaches from the tab may be judged by macOS as its own app
rather than Temple; ordinary foreground sessions are not.

## ADR-064 — ⌃Z brings the agent back, since a tab has no shell

**Date:** 2026-12-23 · **Status:** Accepted

**Context.** Pressing ⌃Z in a Claude Code tab left "Claude Code is suspended.
Run `fg` to bring it back" and a terminal that only echoed what was typed. A
tab runs the agent directly, so nothing there understands `fg`; closing the
tab was the only way out. Measured with Claude Code 2.1.357, under the chain a
tab launches (login, the wrapper, `exec`): it puts the terminal back in line
mode, sends itself SIGTSTP and draws again on SIGCONT. The stop never happens:
the system drops SIGTSTP for a process group with no parent in its session to
continue it, so the agent runs on, waiting. Ignoring SIGTSTP in the wrapper
changes nothing. Antigravity does the same. Codex 0.179 redraws by itself.

**Decision.** Temple sends the signal `fg` would. The key still goes to the
agent (ADR-037: Temple takes no ⌃ key), and for two seconds after each press
(⌃⇧Z too, on which Claude Code also suspends) Temple looks at the agent's
terminal every 0.1 s; whenever it is in line mode and the agent's process
group has its foreground, that group gets SIGCONT (`SuspendedAgent`). It looks
more than once because the agent takes a moment to let go, and a signal that
arrives before its handler is lost. An agent being closed or restarted is left
alone. On a host the launch chain binds the key in Temple's own tmux server to
the same check, so nothing depends on the connection; tmux before 3.5 cannot
pass ⌃⇧Z on reliably, so there it is dropped.

**Rejected.** Swallowing ⌃Z breaks ADR-037 and takes the key from whatever
else runs in the tab. Running the agent under an interactive shell would make
`fg` work, but puts a shell between Temple and the agent's pid, exit status
and folder (ADR-029, ADR-043), and leaves people at a prompt Temple doesn't
otherwise have. Signalling only the agent's pid would spare a program it is
running, but leaves the tab stuck when the command is a script that runs the
agent.

**Costs.** ⌃Z cannot be used to suspend an agent. The screen flickers once as
it redraws. An editor the agent opened, itself running a line-mode command,
may redraw early if ⌃Z is pressed then. Someone who moves an agent's suspend to another key gets the old
behaviour there. A tmux server already running on a host has the binding only
once another session is created on it. The host half was measured on tmux
3.2a, 3.6 and 3.8, with and without the binding
(`testAnAgentSuspendedByControlZComesBackOnEachHost`).

## ADR-065 — Temple opens links itself, and decides which

**Date:** 2026-12-24 · **Status:** Accepted

**Context.** ⌘-click on a link did nothing. Ghostty 1.4 (ADR-051, first in
v0.17.0) no longer opens a clicked link on macOS: it asks the app to, and
refuses if the app doesn't. Temple didn't answer that request, so the click
was dropped with only a line in the engine's log. Separately, while a program
has the mouse, Ghostty finds links only with ⇧ held as well. That is every tab
on a host (Temple's tmux has the mouse) and every full-screen agent, so ⌘-click
would have stayed dead there. Temple also ignored the pointer shape, so
nothing showed that text was a link.

**Decision.** `TerminalLink` decides from the address alone and `LinkOpener`
acts:

- Web and mail addresses open. Files on this Mac open in their app, except
  anything that would run (apps, scripts, anything executable, and aliases and
  location files, which can point at one), which is shown in Finder: a program chooses the text on screen, so one click must not run
  it. Any other scheme names the app and asks.
- On a tab on a host, a file path or a loopback address is refused with a note
  naming the machine. Opened here it would find nothing, or the wrong thing.
- An address with invisible or direction-changing characters is refused.
- While a program has the mouse, Temple asks the engine for the link under the
  pointer as if ⇧ were held, and opens it on mouse-up. The program is not told
  of that click. Every other click reaches it as before.
- Where no program has the mouse, Temple has the engine look for the link again
  as ⌘-click goes down. The engine opens the link it last saw with ⌘ held, and
  a window behind another app (the browser the last link opened) isn't told
  that ⌘ went down.

**Rejected.** Letting Ghostty's `link-url` handling decide would leave files
and apps to `open`, with no say about hosts. Fetching a file from the host, or
forwarding a port for `localhost`, is a feature of its own.

**Costs.** A program that has the mouse no longer sees a ⌘-click on a link
(it still sees one anywhere else). There, a press that
moves more than 8 points is a drag and opens nothing; where no program has the
mouse, the click is Ghostty's own. A path with a line number opens the file
without going to the line. Links hidden behind words need tmux 3.4 on a host.
A relative path is looked up in the tab's folder, so one printed by a program
that changed folder may not be found; the note shows where Temple looked.

**Also found.** The same comparison with Ghostty's own Mac app, 2026-12-24,
turned up more. Measured in the real engine: a right-click on a local tab
selects the word under it and copies it over the clipboard, with no menu to
show for it (fixed in ADR-066); an input method's candidate window is placed by the whole
terminal, not the cursor; the back and forward mouse buttons reach a program
as a middle click; a middle click pastes nothing. Read from the code: Edit ▸
Copy, Paste and Select All are off in a terminal (the keys work); VoiceOver and
macOS services can't read it; no scrollbar, no Look Up on a force click, no
secure keyboard entry at a password prompt, no OSC 9;4 progress; and the
engine is not told which display a window is on. None is part of this
decision.

## ADR-066 — A right-click in a terminal does nothing of Temple's

**Date:** 2026-12-24 · **Status:** Accepted

**Context.** Ghostty selects the word under a right-click so its own menu can
act on it. Temple shows no menu, but it copies every selection
(`copy-on-select`, ADR-051), so on a tab whose agent doesn't have the mouse a
right-click silently replaced the clipboard with one word.

**Decision.** `right-click-action = ignore`. A program that has the mouse
still gets the click.

**Rejected.** Turning off `copy-on-select` changes something people rely on.
A menu (Copy, Paste, Open Link) is a feature to decide on its own; it would
set this back.

## ADR-067 — Temple reads the rollouts Codex compresses

**Date:** 2026-12-23 · **Status:** Accepted; amends ADR-030 and ADR-032

**Context.** Since 0.173 Codex compresses each rollout a week after its last
write: `rollout-….jsonl` becomes `rollout-….jsonl.zst`, the same JSONL inside
([SESSION-FORMATS.md](./SESSION-FORMATS.md#codex)). Temple looked for `.jsonl`
only, so Codex sessions older than a week left History, search and Open by ID,
and stopped filling their rows.

Worse, the archive sweep took the rename for a deletion. A `.zst` was an
ordinary file to the listing, which stayed exhaustive, and named no session,
so `proveAbsent` proved the session gone. The two guards that bound the sweep
did not help: the rename happens at seven days idle, which is when the sweep
starts to look. On the Mac this was built on, all 13 Codex rows the sweep had
ever archived as "transcript missing" have their rollout on disk, compressed.

**Decision.**

- **A compressed rollout is the session's file.** One rule says what a rollout
  is called (`CodexFormat.isRollout`), used by the listing, the event filter,
  the absence proof and the remote source, so none can know a form another
  doesn't. The plain file wins while both are there; the compressed one stays
  a candidate behind it, for a plain file that goes between the listing and
  the read.
- **A listing that meets a rollout it can't place proves nothing.** Any other
  file named `rollout-*` makes the listing not exhaustive (ADR-032's rule, one
  more row), except the two forms known to hold no session Temple could list:
  `.json` (before 2026) and `.tmp` (unfinished). The next format Codex invents
  will hide sessions until Temple learns it, but not archive them.
- **Decoded on this Mac by libzstd**, streaming: Codex's files are tens of MB
  decoded and a read wants their two ends. macOS ships no zstd, neither in
  Compression nor as a command. The package is `facebook/zstd`, pinned
  exactly, and not below 1.6.0: earlier streaming decoders could expose
  uninitialized memory on malformed data (CVE-2026-124851).
- **Decoded on a host by its own `zstd`.** Temple installs nothing on a host.
  Where there is none, the read fails with that reason; the session is still
  found, and never reported missing.
- **Cut short is an error, never a short transcript.** A read of a rollout's
  facts or conversation goes to the end of the frame before it is believed. It
  does not fall back to an older rollout, as for any unreadable selected file.
- **Positions are decoded positions**, so a place `temple sessions send` took
  in the plain file still holds in the other.

**Rejected.**
- *Run `zstd` on this Mac too.* It is there only with Homebrew, and the
  sessions would vanish again for everyone else.
- *Read Codex's `state_5.sqlite` instead.* It is Codex's private, versioned
  store, and it still says `.jsonl` for a file that is `.jsonl.zst`.
- *Bring back the rows the sweep archived.* ADR-030 decided against automatic
  un-archiving, and a row archived for this can't be told from one a person has
  since been content to leave. Restore in History brings each back.

**Costs.** One dependency, in C. Reading a compressed rollout costs a decode
of all of it, where a plain one costs two 64 KB reads; History keeps what it
read (ADR-032), so each file costs that once, and the first History after this
update reads every one. Measured 2026-12-23, release build, History's own
catalog read with nothing kept:

| Mac | rollouts | decoded | whole read | first 200 rows | read again |
|---|---|---|---|---|---|
| M6, 12 cores | 1,695 compressed | 1.65 GB | 1.3 s | 0.2 s | 0.05 s |
| the same, stored plain | 1,695 plain | 1.65 GB | 1.1 s | | |
| M2, 8 cores | 5,304 compressed, 84 plain | about 5.8 GB | 10.4 to 11.0 s | 0.7 s | 0.3 s |

So decoding is about 15% of it. The rest is the parse any transcript gets, for
sessions History could not see before. A read on a host decodes the file up to three times
rather than write its contents to the host's disk. The question
a pending Codex tab on a host asks still looks at plain rollouts only: it
wants one begun with the tab.

## ADR-068 — A restarted host and a silent one are told apart

**Date:** 2026-12-23 · **Status:** Accepted (Mentes 551ca408)

**Context.** Two different things looked the same to Temple (both seen
2026-12-20). A host rebooted, and Temple's tmux server went with it; tmux
then says "no server running", which is not proof on its own, since tmux can
lose its socket while its server lives. And a host stopped answering for 48
minutes with its agents alive. Both left every tab saying Temple couldn't
tell whether the agent was running, with Resume anyway beside it. After the
reboot that was a needless question; on the silent host it would have put a
second agent on a live conversation. Temple also stopped asking the silent
host after about 34 minutes, so its tabs stayed disconnected once it was back.

**Decision: a restart is proven by the host's boot.** Record which boot an
agent runs under, and read it again when tmux can't answer. An agent never
outlives its boot, so the same machine on another boot proves the agent ended.

- **Two halves, both required** (`HostBoot`). The machine: `/etc/machine-id`
  with the node name on Linux (a cloned disk keeps the id), `IOPlatformUUID`
  on macOS. The boot: `/proc/sys/kernel/random/boot_id`, or
  `kern.bootsessionuuid`. Another machine behind the same name (an alias
  pointed elsewhere, login nodes that share a home) is another boot too, and
  the agent may be running where it was, so that stays unknown.
- **Recorded by the pane** in its launch record, before the agent starts, and
  kept with the run (`machine_id`, `boot_id`; migration `r6-boot`). A run
  from before this takes its boot from the next check that finds its session
  there, read after that answer, so a reboot in between can only record a
  later boot, which proves nothing.
- **Asked only when tmux can't say.** tmux naming the session wins over
  anything the boot says. Half an identity, an unreadable one, or no answer
  leaves the run unknown, as before.
- **The run is Ended** (`end_evidence = restarted`), for the tab's checks, a
  Stop, Running sessions and the launch's contact alike.
- **The tab stays.** Nobody ended the session, and closing every tab of a
  host because it rebooted would lose the person's place. The tab says
  "<host> restarted, so this session's agent stopped. Resume continues the
  conversation." with Resume; opening it from the sidebar or the command line resumes it too. An attach that finds the
  restart as it opens resumes at once, as it does when tmux says the session
  is gone. Temple resumes nothing nobody opened.

**Decision: a host that isn't answering is waited for.** "Unreachable" (ssh
failed, or the question ran out of time) is a different answer from "the host
answered and can't say", and so is an attach that failed on the way.

- **The tab waits** (`Phase.waiting`): "Lost the connection to <host>.
  This session may still be running there. Temple keeps trying to
  reconnect.", ssh's own reason beneath it, and Reconnect Now.
  There is no Resume anyway and no Start a new session: silence says nothing
  about the agent, and the person can't know either. Resume anyway stays for
  a host that answered and couldn't say, where the sheet gives the command
  that stops the original.
- **It is asked for as long as the host is enabled.** The schedule of ADR-036
  (5 s to 15 minutes apart, about 34 minutes) runs first, then a question
  every 5 minutes. A wake or a usable network path asks at once and starts
  the schedule over. A connection that kept dropping (three short clients in
  a row) is asked only at the 5 minute interval. Removing or turning off the
  host, a close, a person's open and the quit end it.
- **What the answer does is unchanged**: present reattaches to that run and
  nothing else, absent or restarted ends it, "can't say" is Unknown.

This amends ADR-036's "bounded schedule" for a host that isn't answering; one
that answers and can't say is still asked to the end of the schedule only.

**Rejected.** Offering Resume anyway after some long silence: 48 minutes was a
closed laptop, and a weekend is too. Asking at the fast interval forever: each
question is an ssh connection attempt, and a wake or a network change already
covers the common ways a host comes back.

**Rejected for the boot.** `kern.boottime`, `btime` and the record's own clock all move
when a host's clock is set, which would read as a restart. Comparing the tmux
server's pid and start time needs `/proc`, and says nothing on a Mac.

**Costs.** A run started by an older Temple and not checked before the reboot
still can't tell. A host with no machine id (some minimal Linux images) never
proves a restart. A new launch reads one or two more files on the host
(about 20 ms on a Mac), and a check that tmux can't answer asks one more
question. A pending Codex or Antigravity tab has no id to resume, so it ends
as it does today.

## ADR-069 — Before resuming a session, Temple looks whether it is already running

**Date:** 2026-12-23 · **Status:** Accepted (Mentes 2ab8cce1)

**Context.** A session was open and idle in the work laptop's own Temple.
Opening it there from another Mac would have started a second
`claude --resume` on the same transcript with no warning: this Temple's run
store knows only its own runs. Two copies fork the conversation and edit the
same folder. A session resumed in a plain terminal is the same case, on a
host and on this Mac.

**Decision.** Just before Temple starts an agent that resumes a session, it
looks for one that already runs it, on the machine it is about to start on.

- **What counts as running** (`RunningFacts`, one judgement for this Mac and
  hosts). The agent's own program, by the path it was started as, and one of:
  - Claude Code: its process file (`sessions/<pid>.json`), which names the
    conversation the process is in now and follows `/clear`, `/resume` and
    `/restart`. It beats the command line. A process without one is judged by
    its command line (`--resume <id>`, `--session-id <id>`).
  - Codex and Antigravity: the rollout or presence lock the process has open,
    else its command line, unless it has another session's file open.
  - Not Codex's shared background server: a new `codex resume` joins it.
- **How it is read.** On a host, one script over the ssh connection already
  there: the process files, the open files (`/proc` or `lsof`), then `ps`. On
  this Mac, the kernel and the same files, in process. Nothing is written, and
  no Temple talks to another.
- **There are three answers, and "not running" isn't one of them**: nothing
  seen, running (and where), or couldn't check (and why). Only the first
  starts an agent. A silent host, a folder that can't be read, a Claude Code
  process whose file can't be read, or an answer cut short is "couldn't
  check".
- **The tab asks.** "This session is already running in Temple on
  mac-work. Opening it in this tab too starts a second agent on the same
  conversation and files.", or "Temple couldn't check whether this session is already
  running on mac-work." with the reason. Check again looks again (so does
  opening the tab), Open anyway starts it, Close Tab leaves it alone. Where it
  runs is read from the process's parents: another tab of this Temple, another
  Temple (or Temple's own tmux server there), an app by name, tmux, ssh.
- **`temple sessions open` refuses** with the same words (reason
  `already_running`) and leaves the tab asking; if a host has not decided
  within the wait, it refuses with reason `opening` rather than claiming the
  session is open, leaving the tab opening in Temple. `--force` passes
  `evenIfRunning` to the launch from the start (for that one open only), so no
  check runs and no question is asked however slow the host is. This is how
  the incident would have happened: an agent asked for the open.
- **On a host, after the run is reserved**, so of two opens from this Mac only
  one gets that far; the reservation is let go when nothing is started. An
  attach to Temple's own run starts nothing and is not checked, nor is a new
  session. Resume anyway already says the original may be running, so it is
  not asked twice.
- **Temple's own agents are not a second copy.** On this Mac an agent in an
  open tab counts by what it is in now, never by its command line, and the
  question then says "in another tab of this Temple"; one whose tab was closed
  is on its way out and doesn't count. On a host, a run Temple ended in the
  last 15 seconds may still be exiting, so what is found then is looked at
  twice more, 1.5 s apart.

**Rejected.** Asking the other Temple: it needs one running there, of a
version that answers, and says nothing of a terminal. A lock file of Temple's
own: the copy in a terminal would not hold it. Refusing outright: the person
may know the other copy is dead weight.

**Costs.** A resume on a host takes one more question (about 0.1 to 0.3 s on a
live connection). A host that needs a password or a code for each connection
can't be asked before its tab connects, so the first resume there asks "couldn't
check". A Claude Code too old to keep process files is seen only by its command
line, so one that was started plainly and then resumed the session inside is
missed. It is a look, not a lock: a copy started elsewhere a moment later is
not seen.

## ADR-070 — A Claude tab on a host follows its process across `/clear` and `/restart`

**Date:** 2026-12-23 · **Status:** Proposed (Mentes 551ca408, part 3). No code yet: it changes a rule of the run store (ADR-044)

**Context.** Temple starts a Claude Code session on a host under an id it
mints, and keeps that id for the run's life. Claude Code can leave it: `/clear`
starts a new conversation, `/restart` can continue under a new id, `/resume`
loads another. A tab started with id `b97f70a6`, and 19 seconds later,
before the first message, the person typed `/restart`. Claude went on as
`9ea4bbac` for five days and 1,931 lines. Temple's run stayed on the first
id, unconfirmed, and after the host rebooted the tab said the session had
stopped before it had a conversation and there was nothing to resume. The
transcript was on the host the whole time.

ADR-050 follows Antigravity on this Mac and left Claude out because there was
"nothing to follow it by". There is: `~/.claude/sessions/<pid>.json`, one per
live process, names the conversation the process is in now
(SESSION-FORMATS.md), and ADR-069 already reads it. The run records its pane's
pid. What is missing is a rule for moving a run to another session.

**Why this is a decision and not a fix.** A run's `session_id` is what every
reattach, stop, chip and "is it live" question is asked by, and ADR-044 fixes
it once it is set. `remote-state.sqlite` is also shared by every Temple on this
Mac, some older than this change. Moving the id under them could make one of
them see the old session as free, or the new one as unclaimed, and start a
second agent.

**Proposed.**

- **The evidence.** The process file of the run's own pane process, on the same
  boot: tmux names the pid as the session's live pane before and after the
  read, and the process's start time is the one the pane recorded, as ADR-044's
  check for Antigravity does. The file must parse and name a session. Anything
  else changes nothing.
- **When.** On the identity schedule pending runs have (2, 5, 15, 60 s after
  the launch, then each minute while attached), and once at the tab's exit and
  close, before the end is written. In the incident the first check after the
  first message would have moved the tab.
- **Only once the new conversation has begun**: its transcript is on the host
  with a prompt in it (ADR-050's rule), so a `/clear` followed by another
  leaves no empty rows.
- **The run keeps its id, and gains the one it is in.** A new column,
  `current_session_id`, null until a move; `session_id` stays the id the run
  was started with. A migration adds it, and a unique index allows one live run
  per current session on a host. Reads that ask "which run serves this session"
  use the current id when there is one; the history of a run uses the first.
- **A move is a join, then the column, then the tab**, in ADR-050's order: the
  new session's row is joined first (`created`, or `opened` when it is older
  than the launch), the column is written in one transaction that refuses an id
  another live run holds, and only then do the tab's id, title and saved tab
  follow. The first session's row stays, with no tab. A refused move leaves the
  tab where it was.
- **An older Temple on the same store** ignores the column. It still sees the
  run as serving the first id, so opening that one attaches to the live agent,
  which is right. Opening the new one finds no run, and ADR-069's look is what
  stops the second agent; a Temple older than that has no such look. That
  window closes once the installed Temple has both.

**The other way: rewrite `session_id`.** One column and no new index, and every
query is already right. But an older Temple would see the first session as never
run or ended and resume it, and the run's record would no longer say what it was
started with. Rejected for the first reason.

**To decide before building.**

1. Is `current_session_id` beside a fixed `session_id` acceptable, against
   ADR-044's one fixed id? Recommended: yes.
2. Should the first session's row stay in the sidebar after a move when it never
   had a conversation (the incident's)? Recommended: let it go, as a tab closed
   unused does.
3. Should Claude tabs on this Mac follow too, by the same file? Recommended: yes,
   as a separate change; nothing in the run store is involved.

**Until then.** ADR-069 finds such a process by its own word, so opening the new
session from History, or the old one after `/clear`, no longer starts a second
agent or refuses a free one. A tab whose Claude moved still names the first
session. After its agent ends, the conversation is opened by its new id (File ▸
Open Session by ID).

## ADR-071 — The Board: the column is the person's, the dot is the agent's

**Date:** 2026-12-28 · **Status:** Accepted; a page of its own for now, not Home

**Context.** With forty-odd tabs, the sidebar says which sessions exist and the
strip which are open, but nothing says which ones you are on, which wait for
someone else and which you put off. The owner asked for a board to organise
sessions and projects on, to open tabs from and go back to.

**Decision.**

- **Two facts, never mixed.** The column says what the person decided; the dot
  on the card says what the agent is doing. Agent activity does not move cards:
  a board that rearranges itself can't be learned. One exception: submitting work
  to a session in Needs Reply, Later or Done takes it out, or it would be lost there.
- **Five columns: In Progress, Needs Reply, Blocked, Later, Done.** The first set
  (Backlog, Working On, Waiting, Done) described a team's queue. The owner keeps
  tabs open so that nothing is lost, hardly ever archives, and colours the few that
  matter; most users keep the columns they are given, so they have to suit that. Many
  of his tabs were quiet, and many of those ended on a question to him. So quiet tabs
  leave In Progress by themselves, and those left with a question are apart from the rest. "Now" and
  "Next" said less than In Progress and Later. Blocked is only ever a person's
  choice: nothing Temple can read says a session waits on someone else.
- **Unplaced sessions follow their tab and last use.** Open and used within three days
  (Friday's work is there on Monday), or coloured: In Progress. Quiet: Needs Reply
  if the last reply ends by asking (`BoardModel.asks`, a few phrases and a question
  mark near the end), else Later. The answer is saved (`asking`), so
  cards don't change columns while transcripts are read at launch. Reordering
  within a column is not placing.
- **Done is not the archive.** It was, first: the owner doesn't archive, because
  there may be something to come back to, so Done would have stayed empty. Now a
  closed tab is what done means, from the Board or the tab strip, and Done holds a
  week of them (`done_at`). A session closed out of Later or Needs Reply stays
  there: closing many quiet tabs should be safe. What a person archived in the last
  week is in Done too, and moving it out unarchives it.
- **A stuck agent is not done.** Moving to Done shows the card there while its agent
  ends; if it won't, the card goes back and the page says so. Undo in that moment wins.
- **Cards not started are the Board's own.** They are text, a project and an
  agent; no `session_state` row exists until the agent runs, so a plan is never
  mistaken for a session. The card is kept until the agent has taken its first
  message, so a launch that fails loses nothing.
- **Stored as one `ui_state` value** (`board`, snake_case JSON). No migration, so
  an older Temple on the same file is unaffected and the page can be dropped.
  A value that can't be read is kept under `board_unreadable`, never overwritten:
  it holds text the person wrote.
- **Columns are shared by projects**, with a filter and a grouped layout. Grouped,
  a project is one section across every column, under a bar that folds all of it.
  Headings inside each column came first, since most of the owner's tabs are in
  one project and its section is tall. The owner rejected them: a project had to be
  folded once per column, and a heading looked like less than the column's. The
  bar stays at the top while its cards scroll, which answers the tall section.
- **Grouped by project is how it opens.** The owner thinks in projects; every
  project's cards together (**Combined**) is what he switches to. Each project is a
  block of its own with space around it: bars across whole columns still read as
  one table. The columns' names stay above the blocks, on the page itself: on a
  surface in the columns' colour they looked like a piece of the first project,
  cut off by its bar. A thin line between columns runs through them and, at the same place, through every
  project (`ColumnLines`): with cuts in the names alone, an empty stretch of a
  project belonged to no column.
- **One way to make a session: say what it should do.** The page's header had a New
  Session button and a project's bar a +, which opened an empty session in a tab,
  beside a column's +, which wrote a card. The owner found two ways in one place
  confusing and the empty session useless, and liked typing the work and running it
  there. So only a column's + is left, always in sight, and **Start** runs the agent
  in the background: several can be started without opening a terminal. An empty
  session is still the tab strip's + and `⌘T`.
- **The filter is a row of projects, not a menu.** Which projects there are, which
  are shown and which one needs you are read without opening anything. The layout
  is a two-part switch at the right, apart from the filter: one says what is
  shown, the other how.
- **A hidden column leaves the grid.** It was a narrow strip in its place, folded
  with a down-pointing chevron. Grouped, the strip cut an empty lane through
  every project, and the chevron said the wrong direction. Then all of them were
  tabs in a strip at the edge, with Add Column: it held a place all the time for
  what is seldom used, and a tab that opened its column on a click surprised the
  owner. Now they are only in Display, with a switch each, and **Add Column** is in
  the top bar, always in sight. One state, `collapsed`.
- **A scheduled message is sent at most once.** Its time (`sends_at`) comes off, and
  is saved, before its agent starts, so an agent that can't run leaves a draft, not a
  loop. The app looks once a minute while anything is scheduled instead of setting a
  timer for the hour, which is late after a sleep or a clock change. One more
  than ten minutes late is not sent at all: an agent starting days later on an old
  message is a surprise. It is a draft again, its lost time saved (`missed_at`)
  until the owner has answered the bar that says so.
- **Only the transcript says a message arrived.** A started agent is
  not one that took its message: with a login that ran out it ends with nothing
  written, and the card, already a session, took the only copy with it. Nor is a
  transcript file: Codex writes its header first (GPT Sol's two reviews,
  2026-12-28). So the text is kept as `sent` until something said in the session is
  read there. With the agent gone and nothing said, or the host's proof that there is
  no transcript, it is a draft again. A transcript that can't be read now is asked
  again; with none found and no proof, it is a draft and the page says it may not
  have been sent. Never sent again by itself. A tab whose agent never started gives
  up its copy, so that only the draft can send it.
- **Undo puts back what the change changed, not the whole Board.** It was a snapshot,
  so undoing a renamed column also removed a draft written since. A card goes back part
  by part too: undoing a move must not bring back old words, and a time comes back
  only with the words it was set for. Undo and redo of Done check again, at that
  moment, what is open and working, and an answer covers only the agents it named.
- **What redraws, and when.** With a hundred sessions, `⌘B` stopped the window for up to
  0.3 s: whether the sidebar shows was published by `AppModel`, which every row and
  tab watches. It is its own object now (`SidebarColumn`), and the Board lays its
  cards out once the width stands still. The slide is better, not yet smooth on the
  Board; building only the cards in sight is the next step.
- **A project is a folder on one machine**, as everywhere in Temple (`ProjectKey`). The same
  repository on two Macs is two blocks: folders with one name are not always
  one project, and a wrong match mixes unrelated work.
- **A column is a surface, and its name is the top of it.** The names were small
  text over floating panels, then a tall row between hairlines; the owner could
  not see the first and found the second outside the board. An outside review
  (GPT Astra, 2026-12-28) said why: the row had the toolbar's background and a line
  under it, so the page read as a table with cards in its cells, and a bigger row
  made that worse. The name is in the sidebar's heading
  capitals, with a smaller, quieter count, since at one size and case it looked like
  a card's title. Both are centred, the same room kept at both ends
  so that buttons shown on hover never move them.
- **Columns scroll by themselves; grouped, the page scrolls as one.** The owner
  asked for both. Scrolled apart, a project's cards would leave its bar, and a
  scrolling box per project and column would be twenty of them. So the layouts
  differ, and choosing one project gives its columns their own scrolling.
- **It looks like the rest of Temple.** Neutral `Palette` surfaces; a card is the
  sidebar's row with more room (the agent's mark, the title, the activity dot).
  An earlier round gave each project a hue, with tinted sections, status rings
  and an orange card for a question. The owner rejected all of it: no other page
  of the app looks like that. Colour stays with agents and the marks a person
  gives sessions.
- **A click selects; opening takes a double-click, Return or the menu.** The
  prototype's click opened a popover with buttons, and the owner rejected it.
  The preview is a tooltip with nothing to press, on Space alone: on hover it came
  up unasked while he scrolled, over cards it was not about.

**Rejected.** Replacing Home (the owner wants to live with it first). A board per
project (a second place to look for what needs you). Moving cards from agent
status (see above).

---

## ADR-072 — The page is a rounded panel on the window's own surface

**Date:** 2026-12-28 · **Status:** Proposed; in the demo, not released

**Context.** The Board's columns made it plain that the page met the sidebar with
nothing between them. The owner asked for the frame other apps have, on every page:
terminals, Settings, History, Home and the Board.

**Decision.**

- **One surface, one panel** (`PageFrame` in MainContentView). The sidebar and the
  tab strip share `Palette.tabStripBackground`; the page sits on it with 12 pt
  corners, 8 pt from the window's edges and 4 pt from the sidebar. The sidebar
  gives up its translucent material for this.
- **The active tab still joins the page.** The panel's top line is drawn 1 pt up in
  the title band, where the strip's opaque tab covers it. With no tabs and the
  sidebar open, the panel rises into the empty band.
- **Corners are painted, not masked.** A mask over a terminal would have each of its
  frames composed again.
- **The system's line beside the sidebar is made transparent** by its view's class
  name, as there is no setting; if that name changes the line is back and
  `SidebarSpringLoadingTests` says so.

---

## ADR-073 — Only the terminal has a scroll bar

**Date:** 2026-12-28 · **Status:** Proposed; in the demo, not released

**Context.** On the Board a scroll bar ran down every column. Pages had thin bars of
our own drawing, a few had the system's, and lists and panels had none.

**Decision.** The owner drags the bar in a terminal, whose history is long, and
nowhere else. So the terminal keeps its bar and every other scrolling view hides
it. The thin scroller is deleted. `DesignRulesTests` fails on a scroll view that
doesn't hide its bar, and the rule is in `docs/DESIGN.md` with the owner's others.

**Accepted.** In a long page of History nothing shows how far down you are.

---

## ADR-074 — `temple skill`: the command line explains itself to agents

**Date:** 2026-12-28 · **Status:** Accepted

**Context.** Agents drive Temple from the command line (ADR-061), and need more than
`--help`: how to wait for an answer, what to do when an agent asks something. The
owner kept that in a skill file of his own, which nobody else had and which could
fall behind the version installed.

**Decision.** `temple skill`, also `temple --skill`, prints a complete skill file, header
included, so its output can be read as it is or saved as `SKILL.md`. The text is in
the source beside the command (`Skill.swift`), and `TempleCLITests` parses every
command in it, so a verb or flag that changes fails there. It needs neither the app
nor a network.

**Rejected.** `temple skill install`, which writes into an agent's folder: each agent has
its own place and people keep theirs in repositories. A shell redirect does it.

## ADR-075 — A session that stopped on its host comes back without a question

**Date:** 2026-12-28 · **Status:** Accepted (Mentes 551ca408, 06a5c0d4). Amends ADR-036 and ADR-068

**Context.** After a host restart (2026-12-20) every tab showed "Disconnected
from <host>. Temple can't tell whether Claude Code is still running there" with
**Reconnect Now** and **Resume anyway…**, and Resume anyway opened a sheet with a
tmux command. ADR-068 then told a restart apart by the host's boot, but still
left the tab with a **Resume** button, and a waiting tab kept **Reconnect Now**
and ssh's reason ("Didn't answer within 5 seconds."). The owner's verdict: a
person can't know any better than Temple whether tmux is running on another
machine, so asking them is handing over Temple's problem. Temple decides.

**Decision: what Temple can settle, it settles, and the tab on screen acts.**

- **A session that stopped while nobody watched resumes when its tab is on
  screen**: at once for the tab being looked at, and for any other when it is
  switched to (`RemoteTabController.shown`, called on activation, when the
  verdict arrives, and when the window comes forward or back from the Dock).
  On screen means selected in a window that can be seen: a hidden or minimized
  window resumes nothing. "Nobody watched" is a host restart (ADR-068) or a tmux
  server gone while the connection was down (below). A resume goes through the
  ordinary open, so ADR-069's look runs first. Once per stretch of life
  (`autoResumed`, cleared with `resumedAfterAbsence` once an agent lives past
  the early-exit grace with a sign of life): a resume whose connection drops at
  once keeps its band, which says what happened, with **Resume**.
- **An end the person saw is theirs.** A client that was established (a
  person's open, or Temple's own reattach that showed a sign of life) and ended
  cleanly, as after `/exit` of the server's last session, closes its tab as any
  finished agent's does, whatever the host answers then or on a later check
  (`endWatched`, kept for the rechecks).
- **A missing tmux server on the same machine is settled on the host**
  (`RemoteSessions.settleMissingServer`), when tmux says there is no server at
  the run's socket and the boot proves no restart. Only for a run with a boot
  and a server pid on record, on the machine the boot names: a run from before
  Temple kept boots, or another machine behind the name (an alias moved, login
  nodes sharing a home), stays unknown, as in ADR-068.
  1. If the recorded pid is still Temple's tmux server (this account's uid, a
     tmux, and on Linux the start time the record has; otherwise `-L temple` on
     its command line and a parent pid of 1, as a daemonized server has and no
     client does), it is sent `SIGUSR1`, tmux's documented way to make its
     socket again, and tmux is asked again: present or absent then is the
     answer, and anything else stays unknown (the repair ADR-036 deferred).
  2. If it is not, the server is gone, and ADR-069's look asks whether anything
     on the host runs the session: nothing seen is `serverGone` (end evidence
     `server_gone`). Asked again later, a run already ended that way answers
     the same, so a verdict a tab missed isn't lost.
- **A restart is asked about whenever tmux lacks the session**, "can't find
  session" included: after a reboot, the first tab resumed starts a new server
  at the same socket, and every other tab of the old boot must still hear
  "restarted", not an end it saw.
  A run whose server went under the person's eyes (the client ended cleanly, as
  after `/exit` of the server's last session) closes as a finished agent's tab
  does; one whose connection was down stays and resumes when shown.
- **A host that isn't answering is waited for with nothing to choose.** The band
  says "Reconnecting to <host>…" with no button. When waiting won't mend it (a
  refused key, a changed host key) it says "Can't sign in to <host>. Temple keeps
  trying." with ssh's reason under it; other reasons are in
  `remote.log`. While the tab is on screen the host is asked every 30 seconds
  past the schedule (`shownWaitingInterval`), and switching to the tab asks at
  once (one per 30 seconds).
- **What still can't be settled** (a host that answers with something else, or
  where a copy of the session is seen running) says "Can't tell if Claude Code
  is still running on <host>. If it is, Resume asks before starting a second one." with
  one button, **Resume**: a new run under ADR-069's look, which opens when
  nothing runs the session and is that ADR's question otherwise. No sheet, and
  no tmux command anywhere: Start a new session for a Codex or Antigravity tab
  Temple never learned the id of keeps its question, without the command.
  Resume anyway's open path now runs that look too. Rechecks run as before,
  and a present session reattaches.
- **The stopped bands** say "<host> restarted, so Claude Code stopped. Your
  conversation is saved." and "Claude Code stopped while Temple couldn't reach
  <host>. Your conversation is saved.", with **Resume**.
- **The usage meter stops repeating the Keychain prompt.** Its `claude -p`
  probe (ADR-059) reads Claude Code's sign-in through `security`; with the
  login Keychain locked, macOS asks for its password and the probe times out,
  and the five-minute poll put the prompt up again each time (seen on mac-work,
  2026-12-28). A probe that times out holds unattended probes back for an hour
  (`stalledProbeHold`); the in-process read, which never prompts, stands in, the
  refresh control runs the probe regardless, and only a probe that answers lifts
  the hold early. One prompt per hour can remain while the Keychain stays
  locked; this amends ADR-059.

**Rejected.** Resuming tabs that aren't on screen: a host with ten tabs would
start ten agents for a person who may only want one. Resuming from "can't tell"
on Temple's own: the old tests and the reasons behind ADR-036 still hold for
answers Temple can't read, and with restarts and lost servers settled those
are rare. Removing Resume from every band: when Temple's own resume didn't
hold, a person's retry is the honest way on.

**Costs.** A same-boot check that tmux can't answer asks up to two more
questions of the host (the signal, ADR-069's look). A Linux server with no start
time on record, reparented to a user-session reaper, is not signalled; the look
still guards it. ADR-069's look has its known blind spots
and a race window, and "nothing seen" now ends a run whose server is proven
gone: a session ended on purpose from another terminal while the connection was
down looks like one that stopped unseen, and resumes when shown. Two Temples
(two Macs) showing the same tab when a host comes back can both resume it: the
look on the host runs before either agent starts. A Claude Code that moved to
another session id (`/clear`, `/restart`) is not seen running by the first id;
ADR-070 (Proposed) would close that, and until it is built such a tab is taken
as gone. A selected tab resumes when its window is seen, whether or not the
person meant to return to that conversation (closing a neighbour selects it).
