# Temple — Product

What Temple is, what it does today, and what remains to build. Architectural
rationale lives in [DECISIONS.md](./DECISIONS.md); session-store details live in
[SESSION-FORMATS.md](./SESSION-FORMATS.md).

## What Temple is

> A session manager for your CLI coding agents. Every Claude Code, Codex or
> Antigravity session is a resumable piece of work, grouped by project and searchable. Open
> one and Temple resumes it in a real terminal tab. One home for everything you
> are working on across agents and repositories.

Temple has three primitives:

- **Agent** — Claude Code, Codex, Antigravity (Google's `agy`, for Gemini
  models), or another CLI coding agent.
- **Project** — the working directory in which an agent runs.
- **Session** — one resumable agent run, titled from its first human prompt when
  no CLI summary is available.

Temple is a native macOS session manager. It reads the agents' own on-disk
session stores, presents them as a project-grouped index, and hosts each open
agent in an embedded libghostty terminal. The terminal remains the source of
truth; Temple supplies the index, navigation, lifecycle, and attention layer.

### Explicit non-goals

- Temple is not a general terminal emulator intended to replace Ghostty or
  iTerm. It hosts terminals for agent sessions.
- Temple is not a chat renderer. It does not turn terminal output into message
  bubbles or add a prompt composer.
- Temple is not a git or filesystem tool. It never runs git, creates branches or
  worktrees, or edits project files; those operations belong to the agent in its
  terminal ([ADR-012](./DECISIONS.md#adr-012--scope-boundary-agent-sessions-only--not-git-not-the-filesystem)).
- Temple has no cloud account, sync, or multi-machine service. It is local-first.
  A session on another machine runs over your own ssh, from this Mac to that
  host and nothing in between ([Sessions on a host](#sessions-on-a-host)).
- Windows is out of scope while libghostty supports macOS and Linux only
  ([ADR-004](./DECISIONS.md#adr-004--platforms-macos-first-linux-later-not-windows)).

## Sidebar & session index

The sidebar is the browse index; it is not the set of running processes. Temple
discovers Claude Code sessions under `~/.claude`, Codex sessions under
`~/.codex` and Antigravity CLI conversations under `~/.gemini/antigravity-cli`,
reads their true working directories, and groups them by project.
Session titles prefer the title an agent gives itself in its tab; Temple
records that title, so it survives the session closing. A session with no such
title yet takes the name its agent recorded in the session's files: Claude
Code's own name for it (or a `/rename` made in Claude Code) and Antigravity's
title (Codex: below). So a session Claude Code named while you ran it in
another terminal shows that name. Otherwise it falls back to the first human prompt
([ADR-007](./DECISIONS.md#adr-007--session-index-is-built-from-the-clis-on-disk-stores),
[ADR-011](./DECISIONS.md#adr-011--title-source-first-human-prompt-cli-summaries-unreliable),
[ADR-054](./DECISIONS.md#adr-054--claude-codes-claude-code-is-not-a-name)).
A title that names nothing never replaces a session's name: Claude Code titles
a tab "Claude Code" (or "✳ Claude Code") until it names the session, and a
resumed session it never named stays that way, so after a restart its tabs
keep the names they had. A session already saved as "Claude Code" takes its
recorded name, else its first prompt. Claude Code names a session once, near
its first prompt, and does not rename it as the work moves on.

Temple browses only **its own sessions**: every session it has started,
opened in a tab, or that you have pinned, renamed, colored or archived. A
project appears when it holds one. Sessions run anywhere else are on no
surface but one: not the sidebar, `⌘K`, the launcher, or the `⌘N` picker,
and Temple does not watch them while it runs (ADR-027). The
History tab (`⌘Y`) reads the whole disk when it is shown, lists them beside
Temple's own, and is the door in: Import brings one in without running it, and
opening one makes it a Temple session for good. Temple records how
each session joined (started here, opened, or imported), for features that
will need to know. On upgrade, the sidebar starts with the sessions Temple had
already pinned, renamed, colored, archived or seen retitle in a tab, plus the
open tabs; any other session returns the next time it is opened
([ADR-023](./DECISIONS.md#adr-023--temple-browses-its-own-sessions-by-default)).

- **A session with no name of its own reads "Untitled Session"**, in the
  sidebar, tabs, `⌘K`, `⌃⇥` and History: one that has only the placeholder
  it started with, or the title an agent's terminal carries before it sets
  one (its command and folder, "claude: storefront", or Claude Code's
  "Claude Code"). Renaming it and
  saving without typing leaves it untitled.
- Inside each project, **open sessions come first**, in the session sort
  (not the tab strip's order: the two are separate), at full strength and
  medium weight, each with its activity dot and its badge in full colour; then the closed sessions active in the last week,
  in the session sort, in gray at regular weight with a faded badge, each with
  its age on the right ("2h", "1d", "3w") where an open row has its dot
  (hovering a closed row lifts it to full strength). Every row keeps the
  same 32 pt spacing; there is no box or gap between the two. Two tones
  only: a session whose transcript is gone (one you restored after Temple
  archived it) reads as any closed one, its badge faded, with a tooltip. A project lists every open
  session and fills up to six rows with recent ones; the rest wait behind
  **Show N older**. A project with nothing open and
  nothing recent (listed under Custom, or revealed by **N MORE PROJECTS**)
  shows its heading and **Show N older**
  ([ADR-042](./DECISIONS.md#adr-042--the-sidebar-shows-what-is-open-then-what-is-recent)).
- The order is live: a tab opening or closing moves its row into or out of
  the open group, and activity reorders projects and sessions a moment
  later. **Nothing moves while the pointer is over the sidebar**: moves wait
  and land when it leaves (Mail holds new messages the same way). Until
  0.8.5 the order was frozen at launch for the whole run.
- **View Options** (the filter button beside search in the sidebar's title
  bar) has two separate sorts. **Sort Projects By**: **Recent Activity**,
  **Name** or **Custom** (the order you dragged). **Sort Sessions By** (the
  sessions inside each project, the open ones and the closed ones each in
  it):
  **Recent Activity**, **Name**, **Date Started** (when the session began,
  from its transcript) or **Custom** (drag a session up or down: the row
  lifts and follows the pointer, the others slide aside to open its place,
  and it settles there on release; open sessions move among the open ones
  and closed among the closed, and the tabs keep their order; Escape, or letting go off the sidebar, puts it
  back; sessions you never placed
  stay on top, newest first). **Hide Closed Sessions** hides closed
  sessions and projects with nothing open (a search still finds
  everything). With a host enabled, **Group by Host** (on unless you turn
  it off; it shows once a project is on a host) puts each machine
  under a heading ("This Mac" first, then each host): the machine's name in
  semibold, its glyph where the project chevrons sit (so nothing moves
  right), its fold chevron at the right edge, a full-width rule above each
  host after the first, and its first project right under it. It folds and
  unfolds its projects like a project heading, the projects under it
  without their host tag. Choices are remembered; dragging a project
  heading switches the project sort to Custom, dragging a session the
  session sort. Someone who dragged projects before View Options existed
  starts on Custom. The dot on an open row says so on hover ("Open tab ·
  working").
- Each project is a section: an uppercase, letter-spaced label trailed by a
  hairline rule — the launcher's own section language — led by a chevron that
  folds the group. A folded group hides its rows inside its own box; nothing
  crosses the header. The `+` that starts a session in that project appears on
  hover at the rule's end. Session rows sit under the label at 32pt: agent
  badge, title, and the activity dot when the session has an open tab or its
  age when it has none. Open
  sessions read at full strength; the browsable history behind them steps
  back a tone, and its badges are faded until hovered.
- Projects reorder by drag: the header is the handle. A label set like the
  header follows the pointer and the whole group in hand dims. Dropping on another
  project's header lands above it; dropping anywhere in its body lands below it,
  and an insertion line shows where. A collapsed project has no body, so the
  lower half of its header means below it. The order persists. A manual order
  wins over recency (in Custom); projects nobody has placed stay above the placed ones, so a
  new project still surfaces at the top rather than under the eight-project cap.
- The initial view shows every project with a session open, then closed
  projects up to eight in all: the most recent ones, or under Custom the
  top of your order. Under Recent Activity and Name, only a project with a
  session active in the last week fills: a quiet one waits behind
  **N MORE PROJECTS**, so a machine whose projects are all quiet shows its
  heading and that row (the project you are in still shows, quiet or not). Under Custom your order decides, quiet or not.
  Grouped by host, each machine gets its own eight. The
  sort only orders what shows. Per project, it shows its open sessions and
  recent ones up to six rows.
  A row set like a project header, **N MORE PROJECTS**, ends the list (each
  machine's block, grouped by host); clicking it reveals the rest below the
  projects already shown, in the sort's order, so the projects already
  shown stay where they are, and **SHOW FEWER PROJECTS** under them folds
  them back. Dragging and the arrow keys follow that same on-screen order. Within a
  project, **Show N more** names how many are folded away and reveals ten at
  a time, and **Show fewer** folds the list back.
- Filesystem watching, an index cache, and retries for files caught mid-write
  keep the index current without blocking launch.
- Agent badges distinguish Claude Code, Codex and Antigravity: Claude Code's
  star in its terracotta, Antigravity's peaked mark in its own blue with its
  coloured crown, Codex's mark in the text colour (ADR-055). Ambient and
  automation noise is hidden by the default noise filter. Subagent transcripts
  of any CLI are
  never listed: they belong to the session that spawned them
  ([ADR-024](./DECISIONS.md#adr-024--subagent-transcripts-are-not-sessions)).
- Sessions can be renamed, pinned, and color-marked. Pinned sessions appear in a
  dedicated section and custom names become their displayed and searchable
  titles. A color mark set on a session's tab shows in the sidebar as a slim
  leading capsule, and as a wash over the session's row in the `⌘K` palette,
  the `⌃⇥` tab switcher, and History.
- A session-row context menu can open the session, rename it, pin or unpin it,
  copy its resume command or ID, reveal its session file in Finder, show it in
  History, restart or close its tab when open, archive it, and set its color
  mark. A session with
  an open tab cannot be archived until the tab is closed. A project header's
  menu reveals the folder in Finder, copies its path, shows the project in
  History (every session of it, archived ones one segment away), and archives
  the project. Archiving from either menu is
  one click and one `⌘Z` (Edit ▸ Undo Archive Session / Project) to take back; undo
  also returns the pin the archive dropped.
- Archiving hides a session everywhere the index is browsed; archiving a project
  from its header context menu hides the project and every session in it.
  Archiving a session clears its pin; archiving a project only hides the pins
  inside it, and they return with the project. Nothing archived appears in the
  sidebar; History is the way back: its **Archived** scope (`⌘⇧Y`) lists every
  archived session, and Restore brings one back
  ([ADR-031](./DECISIONS.md#adr-031--archive-is-a-scope-of-history)).
- Temple archives a session nobody can resume any more: its transcript is
  gone (the CLI removed it, as Claude Code's retention cleanup does) or the
  folder it ran in no longer exists. Only on proof (a completed listing of the
  agent's store, or the folder's own host saying it is missing; a drive that is
  not plugged in proves nothing) and only for a session that is not pinned, has
  no tab open or restored, and has seen no activity for seven days. The foot of
  the sidebar says so once, in two rows below the list: "3 sessions
  archived: no transcript on disk" (or "folder gone", or "transcript or
  folder gone") with a dismiss, then **View** (History's Archived scope,
  narrowed by an "Archived just now" chip to exactly those sessions) and
  **Undo**; it stays until Undo, the dismiss or the end of the run.
  It is not on `⌘Z`: the user did not do it. A session brought back by Undo or
  Restore is not archived again until it has seen new activity.
  A session Temple created that never started (a ⌘T closed before anything
  was sent; the CLI writes no transcript for it) is removed for good, not
  archived and not counted in that line: when its tab closes, or later by
  the same sweep. Only a row with nothing of a person's on it goes this
  way: pinned, named, coloured, opened from History or restored, it is
  archived like any other.
- A session on another machine ([Sessions on a host](#sessions-on-a-host))
  belongs to the project of its folder on that host. That project's heading
  is one line, like a local one, with the host after the name:
  `› TEMPLE-DEMO  🖥 masterblaster-mentes ───` (a computer symbol, then the host), the host lowercase as it is
  spelled and quieter than the name, giving way before the name on a narrow sidebar;
  hover it for `host:/path`. A session's missing title, folder or date fills from its
  transcript on the host, looked up by its id when Temple starts and when you
  open it. Temple never dims, tags or archives a session on a host because
  its transcript seems to be gone: over ssh it cannot prove that, so only
  you archive one. Codex compresses a session's file a week after its last
  message; Temple reads those with the host's own `zstd`, and where there is
  none it can't fill the session's title, folder or date from the file
  (Open by ID says why). History lists a host's sessions under In Temple and
  nothing more: Temple does not list a host's other sessions and cannot
  import them. A session Temple is tracking on a host adds **Stop on
  <host>** to its context menu.
- When sessions on a host were left running (see
  [Sessions on a host](#sessions-on-a-host)), the foot of the sidebar says so
  once when that host next answers, "2 sessions left running on <host>",
  with **Show** (Sessions on <host>) and a dismiss.
- The sidebar's actions live in the title bar, at the trailing edge of its
  section: search and the sidebar toggle — Temple's own button, in place of
  the system one, so the two behave as one group. When
  the sidebar is hidden they slide in beside the traffic lights and the
  working surface expands to the window edge; the tab strip measures where
  they end and starts after them. The macOS spring-loading that pops a
  collapsed sidebar open when a drag hovers its edge is turned off.
- The footer is one line: the subscription meters beside the settings gear,
  both on the right. It is the edge the list stops at. Each number is the
  most-used of that agent's limits; the meter's tooltip names which one
  ("Codex: 41% of the weekly limit used"). Over a notice at the foot of the
  list, the list's last row fades out rather than ending sliced on the
  notice's edge.

### Select versus open

Opening a session starts a real agent process, so browsing and opening are
separate actions. Arrow keys move the sidebar highlight without spawning
anything. Enter, double-click, or click opens the highlighted session; if it is
already open, Temple focuses its existing tab instead of creating a duplicate.
The sidebar highlight follows the active tab, and that tab's session as it
changes: a new Codex or Antigravity session highlights no row until Temple
learns its ID, then
its own; Settings and History leave the highlight where it was.

## Terminal tabs & the working surface

- **Every page is a rounded panel** (ADR-072): terminals, Home, Settings, History
  and the Board sit in one bordered frame, with the sidebar and the tab strip as
  the surface around it. The active tab opens into the panel.
- **Only the terminal has a scroll bar** (ADR-073).

The sidebar and tab bar form a two-part navigation model:

- The sidebar contains discovered sessions, whether open or closed.
- A tab represents an open terminal. The horizontal tab bar shows only the
  active project's open terminals, plus the project-agnostic Settings tab.
- Opening a session in another project switches the tab-bar context without
  stopping that project's off-screen processes
  ([ADR-010](./DECISIONS.md#adr-010--temple-owns-the-agent-processes-graceful-lifecycle)).
- A project switcher names the project the tabs belong to and lists every project
  with sessions open, each with its containing folder, its session count, and a
  dot when an agent there is running or waiting. Choosing one returns to the
  session last used in it.
- A project Temple has never seen is opened by choosing its folder: `⌘O`
  (File → Open Project Folder…), the switcher, the `⌘N` picker, or the home
  page. Not from the title bar: a folder button there sat one slip from the
  sidebar toggle and was hit by mistake. The switcher's
  control is a folder, never the `+` that starts a session inside a project you
  already have.
- `⌘P` is the keyboard route between projects, shaped like the macOS app switcher
  rather than like `⌘K`: hold `⌘` and tap `P` to walk the projects you have work
  open in, most recently used first, and release `⌘` to land — so one tap returns
  you to the project you were just in. Each tile says how many tabs the project
  has open; the project you are leaving has a filled folder at full
  strength, as the app switcher marks nothing in words (no outline: on a
  Mac an outline is keyboard focus, and read as a second selection). The
  row sits vertically centred over the detail pane, like macOS `⌘⇥`
  (horizontally bounded by the pane, falling back to the window only when
  the pane is too narrow for a tile and a half). A dot on a folder
  says an agent there is working (green) or wants you (orange), and keeps
  up while the switcher is open. Landing on a project returns you to the session you last used there.
  More projects than fit the window scroll sideways, the edge cutting a
  tile in half to say there are more; the row stands still while you walk
  the tiles it shows and moves one tile a tap past them (ADR-053).
  With ⌘ still held, a digit moves the highlight straight to a tile:
  1–9 are the nine tiles after the project you are in, drawn on each
  folder's face, except in a row of fewer than four tiles, where `P` is
  as quick; releasing `⌘` lands, as after `P`. A tenth tile on has
  no digit. `Esc` or a click outside cancels. **Known limit (2026-12-14):**
  on the owner's Mac `Esc` pressed with `⌘` still held never reaches
  Temple (logged: the key handler sees plain `Esc`, never `⌘Esc`), most
  likely a global hotkey; not macOS's own shortcut table, owner not
  found. Left as is: release on your own tile, or click outside. If it
  matters later, a second cancel chord (`⌘.`) is the candidate. Opened without `⌘` held, a digit lands at once.
  `⌥⌘[` / `⌥⌘]` cycle without showing the switcher. A project on another
  machine shows the machine's name on a line of its own under the name,
  so neither is cut to fit the other. Sessions get a search palette
  (`⌘K`); projects get a switcher, because you hold a handful of them in your head
  and search a hundred sessions.
- `⌃⇥` is the same gesture one level down: hold `⌃` and tap `⇥` to walk the open
  tabs **most recently visited first**, release `⌃` to land — so one tap bounces
  to the tab you were just on. A fresh tap of `⌃⇧⇥` is the same bounce (not a
  jump to the oldest tab), so alternating the two chords ping-pongs between two
  tabs; `⇧` steers direction only mid-walk, while `⌃` holds the switcher open.
  From the home page the bounce returns to the tab you left. It is a panel
  anchored high and centred over the detail pane, like `⌘K`, 560 pt wide with no search field:
  one line a tab, the agent's badge, the title, then the project (and machine) on the
  right (the title runs up to them, however short they are), with "Release
  ⌃ to switch" under them; up to nine lines, then it
  scrolls. The trail spans projects; landing elsewhere switches the strip.
  The tab you are leaving says "this tab", a dot flags tabs whose agent is
  running or waiting, and a colour mark is a slim bar on the line's edge. The positional routes
  are the browser's: `⌘⇧[` / `⌘⇧]` step to the previous / next chip in the
  strip, History and Settings included (wrapping); `⌘1`–`⌘8` pick a session
  tab in the active project, and `⌘9` its last session tab.

The active libghostty terminal fills the main content area. Temple launches the
agent directly in the session's working directory and sends keyboard input to
the terminal; there is no bottom composer and no intervening shell.

- While a terminal has the keyboard, Temple's global shortcuts are `⌘`
  chords and `⌃⇥` / `⌃⇧⇥`; every `⌃` letter, plain `⌥`, Esc, `⇧⇥` and
  function key reaches the agent. (A Temple panel that is open, such as
  the palette, a switcher or History, keeps its own arrows, Return and Esc.)
  The left `⌥` is Meta, so the agents' Meta shortcuts work (Claude Code's
  `⌥P` model picker, Codex's `⌥R`, `⌥B` / `⌥F` word moves); the right `⌥`
  still types `⌥`-characters (`π`, or `#` on a UK keyboard). `⌘K` is the
  palette, not the terminal's clear; inside an agent use its `⌃L` (a full
  redraw in Claude Code, clear-terminal in Codex). The map is in ADR-037.

- Zooming the window (a title-bar double-click, Window ▸ Zoom, Fill, tiling)
  resizes the terminal once, when the window has landed: the text holds still
  while the window grows or shrinks around it, and the agent redraws once
  instead of on every frame of the animation. Dragging a window edge still
  reflows the terminal as you drag (ADR-040).

- `⌘F` opens a find bar over the terminal's top-right corner; libghostty
  matches and highlights in the scrollback and the bar counts them ("3/12"). Return
  / `⌘G` walks forward, ⇧Return / `⌘⇧G` back; Esc closes it and returns the
  keyboard to the terminal. The search stays with its tab across tab switches.
- Files and images dropped onto a terminal are typed into it as shell-escaped
  paths, which is how an agent is handed a screenshot or a log. An image dragged
  from a browser or Preview carries no file, so Temple writes one and passes that.
  `⌘V` does the same for what has no text of its own: an image on the clipboard
  (a screenshot taken with `⌘⌃⇧4`) is written to a file and its path pasted, and
  a file copied in Finder pastes as its path. Clipboard text pastes as before.
  If the image can't be written to a file (this Mac's disk is full), Temple
  beeps, types nothing, and a note over the terminal says so until you click
  **OK**. Drops land in the order you made them.
  On a tab on a host, the files are copied there first (below).
- `⌘`-click opens a link in a terminal: a web or mail address in its app, a
  file on this Mac in the app that opens it. An app, script or anything else
  that would run is shown in Finder instead. With `⌘` held the pointer turns
  into a hand over a link. It works on addresses and paths an agent prints
  (`src/App.swift:42` opens the file, not the line) and on links hidden behind
  words, also while the agent has the mouse. Any other kind of link (`slack:`,
  `vscode:`) names the app and asks first. When a link can't open, a note over
  the terminal says why until you click **OK** or another link (ADR-065). On a tab on a host,
  see below.
- Selecting text in a terminal copies it to the Mac clipboard; a right-click
  selects nothing and leaves the clipboard alone (ADR-066). A program
  running in a tab can't read the clipboard: a request for it (OSC 52, or
  kitty's clipboard protocol) is answered empty, without asking. Only your
  own `⌘V` pastes it (ADR-051).
- Text from an input method (Japanese or Chinese input, dictation, the emoji
  picker) arrives as typing, not a paste, and Return or Esc pressed to
  finish a composition goes to the input method, not the agent (ADR-051).
- A tab you aren't looking at draws nothing and gives back its GPU memory;
  showing it again catches up at once (ADR-051).
- Each session chip shows its agent, title, activity dot, and close control.
  A working agent's mark moves in place of the dot (below, ADR-056).
  Double-clicking a chip renames the session in place: Enter commits, Esc
  cancels, and an emptied field reverts to the automatic title.
- A chip can carry one of seven fixed color marks (context menu → Color),
  Warp-style: the chip's fill and hairline take the tint, as does its drag
  preview; the sidebar row carries it as a leading capsule and the palette,
  switcher and history rows as a wash. Marks are keyed to the session, so they
  survive closing the tab and relaunching Temple.
- The trailing `+` menu starts a new Claude, Codex or Antigravity session in the active
  project. `⌘T` takes the default-agent fast path, `⌥⌘T` the second agent's (Settings).
- Tabs are drag-reorderable within their project. Temple persists each
  project's open-tab set and order.
- Open tabs restore lazily after relaunch as inert chips. No agent process starts
  until its chip is activated, and Temple restores the last-active project
  context. The one exception is the tab that was on screen when you quit: it is
  reactivated and its agent resumed, so relaunching puts you back where you were
  rather than on the launcher. Quit from the launcher (`⌘⇧H`) and you come back
  to the launcher.
- Closing the active tab goes back to the tab you were on before it, in any
  project, and switching to a project lands on the tab you were last on there.
  The order you visited tabs in survives a relaunch (an archived chip is left
  out of it), so both work the same after one, and `⌃⇥` and `⌘K` list tabs in
  that order. Going back or closing a tab never lands on a chip whose session
  or project is archived (that would bring it back). History or Settings
  opened from the launcher go back to the launcher when you leave or close
  them.
- Closing the window quits Temple. The window is the app, so the red button runs
  the same graceful shutdown as `⌘Q` — every agent drained, the tab set saved —
  instead of leaving a windowless process with agents running out of sight. If an
  agent is mid-task, Temple asks before quitting.
- The Settings chip is a singleton, sits inline with session chips, and can be
  reordered like them.
- Tab context menus share the same order and wording: rename, pin or unpin,
  move to front or end, copy the resume command or session ID, reveal the
  session file in Finder, show in History, restart or close, and set its color
  mark.
- `⌘⇧T` reopens the most recently user-closed tab, browser-style, resuming its
  session. Tabs whose agent exited on its own are not restacked — reopening is
  an undo for closes you performed.

## Session lifecycle

A live session tab and its agent process have the same lifetime. A session tab
never hosts a bare shell: a new tab starts a fresh Claude or Codex process, and
an existing-session tab starts that agent's resume command. Lazy restored chips
have not started yet, retained launch-failure chips have already exited, and the
Settings tab is the one agent-less exception.

- Closing a live tab gracefully ends its process. Temple asks the CLI to exit,
  terminates and reaps it, and force-kills only after a bounded timeout.
- **Restart <agent>** (the tab's menu and the sidebar row's menu; on a host
  also the running-sessions list) stops the agent and starts the same
  session again in the same tab, through the launch any open uses. On
  this Mac it reads its saved login and settings afresh (environment
  variables are not read again, so a change in your shell profile doesn't
  reach it); on a host it gets the host's login-shell environment as it
  is now (a changed `CLAUDE_CODE_OAUTH_TOKEN`, an updated PATH, read again
  at the restart, so a CLI installed or moved there since is found). A
  session you sent something to resumes from its transcript; a new one you
  sent nothing yet starts again under its id. It asks first
  ("Restart Claude Code in this tab?") when the agent is working, or has commands
  running that the restart may end, listed by name (a dev server, a
  watcher, a background task: any shell under the agent, never its own
  helpers such as `caffeinate` or an MCP server), or when Temple couldn't
  check, saying so (then Return doesn't restart; on a host the restart
  needs that host too). A tab on a host reattached a moment ago asks too,
  since Temple can't tell yet whether its agent is working, and there too
  Return doesn't restart. On a host the
  run is stopped, then a new one starts in the same tab; a stop that
  doesn't happen says so in the tab, as Stop does. In the running-sessions
  list, a session no tab here shows opens in a tab and restarts once
  attached to that run (asking first, as above); a session whose tab here
  shows another run of it offers no Restart for this one. A Codex or
  Antigravity session resumes even when nothing was sent from the tab,
  since the agent named it itself. A tab still learning its session id (a
  new Codex or Antigravity tab) can't restart until it has one.
- A spawned shell reports `TERM_PROGRAM=Temple` and `TERM_PROGRAM_VERSION`,
  not the terminal library underneath, so tools that ask which terminal they
  are in name the right app. The Ghostty resource variables and
  `TERM=xterm-ghostty` stay: shell integration and the terminfo depend on them.
- When a tab goes, its terminal surface is freed at a known point, the
  runtime's message queue is drained right after, and no new surface is
  created until that drain has finished — so, for a drain that runs to
  completion, a title queued by a closing terminal does not land on the tab
  spawned next
  ([ADR-021](./DECISIONS.md#adr-021--a-freed-surface-does-not-hand-its-messages-to-its-successor)).
- When a process exits on its own, Temple normally closes its tab. The session
  persists on disk and remains in the sidebar.
- Closing a tab asks for confirmation only while its agent is running. Return
  confirms; Esc cancels. Idle, attention, exited, inert, and Settings tabs close
  immediately. (A tab on a host has one more rule; see
  [Sessions on a host](#sessions-on-a-host).)
- A non-user-initiated exit within roughly five seconds of launch keeps the tab
  visible with a red exited dot so the failure output can be read.
- Quitting Temple gracefully shuts down all live agent processes on this Mac;
  Temple does not detach or orphan them. Agents on another machine are the
  exception: they all keep running ([Sessions on a host](#sessions-on-a-host)).
- `Ctrl+D` passes through unchanged. If the agent exits on EOF, Temple handles it
  as an ordinary process exit.
- `Ctrl+Z` passes through too. Claude Code and Antigravity suspend themselves on
  it and wait for a shell's `fg`, which a tab doesn't have, so Temple brings them
  straight back: the agent redraws and the session goes on. The same holds in a
  tab on a host, from the first session started there with this version. (Codex
  redraws by itself.)

New sessions are empty agent sessions, ready for terminal input. Temple can
start one from the launcher, a project-header `+` menu, the tab-bar `+` menu, or
`⌘T`. Both `+` menus name only the choice they offer — the agent, under a **New
session** heading, each row carrying that agent's own mark. The default agent
leads and shows `⌘T`, the other `⌥⌘T`, where that is true (the active
project only). An agent
Temple has proof it cannot launch is disabled there and says which kind of
proof; there is no tick for one that looks fine. **Choose Folder…** starts in a
directory that is not yet indexed. Claude
sessions receive a Temple-generated session ID; Codex creates its own ID, which
Temple adopts when the new rollout file appears
([ADR-008](./DECISIONS.md#adr-008--session-identity-id--cli-id-asymmetric-minting)).
Codex writes that file at the first message, though it dates it from the
launch, so a tab still without its id looks again after that first
Return. Codex names the file in this Mac's local time; Temple reads it so
(it used to read UTC, and a file written well after launch went unseen).
A Codex session's title, until Codex or you give it one, is its first typed
prompt, including for sessions Codex's shared app server writes; the
instructions block Codex injects for a folder's `AGENTS.md` is never taken
for a prompt.

**Antigravity** is Google's Antigravity CLI, `agy`, which runs Gemini models
([ADR-043](./DECISIONS.md#adr-043--antigravitys-cli-is-a-third-agent-identified-by-the-lock-its-process-holds)).
Temple finds `agy` on your PATH like the other agents and launches it in a
tab; a conversation is resumed with `agy --conversation <id>`. `agy` creates a
conversation only when you send its first prompt, so a new Antigravity tab
reads "New Antigravity session" until then, and Temple learns its ID from the
`agy` process itself: the conversation that process has loaded, never a guess
from the folder or the time. A conversation `agy` loads in the tab with its
own `/resume` is linked as opened, not created. On this Mac the tab keeps
following its process: once you've sent something in the new conversation
`/clear` started, or `/resume` loads another one, the tab becomes that
conversation's, and the one it showed before stays in the sidebar as it
was ([ADR-050](./DECISIONS.md#adr-050--an-antigravity-tab-on-this-mac-follows-its-process-across-clear)).
A tab on a host does not follow yet: titles and activity after a `/clear`
there still go to the conversation the tab started with. Titles are the
ones `agy`
writes (it names a conversation as you send the first prompt, and `/rename`
renames it), else the first prompt. On a host, where nothing tells Temple
when `agy` names a conversation, Temple looks for the title again a few times
over the next minute and a half
([ADR-062](./DECISIONS.md#adr-062--an-untitled-row-on-a-host-is-read-again-on-a-short-schedule)). Subagent conversations, and ones nothing
was ever asked in (left by `/clear`), are not listed. `agy` asks whether to
trust a folder the first time it runs there; answer it in the tab. It runs
on hosts too (below).

### Sessions on a host

Temple runs Claude Code, Codex and Antigravity on another machine you reach
with ssh, in a
tab that works like a local one
([ADR-036](./DECISIONS.md#adr-036--sessions-on-another-machine-through-the-users-own-ssh)).
Hosts are set up in the hosts manager (**Manage Hosts…**, in the Temple menu
and in Settings ▸ Hosts). Until one is, nothing here appears
anywhere else in Temple: no host rows in `⌘N`, no Group by Host, no
sidebar notices; local tabs behave exactly as they would without
it. What follows appears for an enabled host only.

- **Starting one.** `⌘N` lists **Choose Folder on <host>…** under **Choose
  Folder…** for each host (the home page's **New Session in Another
  Project or Host…** opens it), and a host project's `+`,
  `⌘T` and `⌥⌘T` start there. The folder sheet takes a path on the host (`~/…`
  works), checks it there and shows where it resolved; under the field,
  "Recent folders on this host. Click one to start there." lists the host's
  earlier folders. When the host does not answer, it offers **Test
  connection** (the host's own test, over the folder sheet; closing it comes
  back with the path as typed, and a test that passed checks the folder
  again, as advice: nothing starts until **Start**) and **Start without
  checking**. A host whose last test proved tmux
  missing or older than 3.2 is left out of the launcher and `⌘N`, greyed in
  the `+` menu, and the folder sheet says why and won't start, all with the
  same line. The project's heading shows in the sidebar at once, from the
  folder you typed, and moves to the folder the session reports it entered;
  only that one is recorded.
- **Continuing one that exists.** A host that runs Temple (another Mac) has
  its own page in History: the menu before the search field lists **This
  Mac** and each enabled host. Choosing one reads that host's Temple once
  (and again on Refresh) and lists its sessions, with its names and
  colours, beside the ones Temple here already has there; the scopes read
  **All · In Temple here · Archived here · Only there**. **Open** resumes it on
  the host in a tab here; **Import** brings it into the sidebar with its
  name and colour, with Undo. "In a tab on <host>" says that Temple has a
  saved tab for it; opening it anyway runs it in a second place and the
  tab says so once. A host without Temple, an unreadable or too-new
  database, or a host that didn't answer is said in a line above the rows,
  which never hides the sessions Temple has there. On This Mac, a search
  that finds little offers "Not here? Look on <host>"
  ([ADR-039](./DECISIONS.md#adr-039--a-hosts-own-temple-and-any-session-by-id)).
- **Open Session by ID.** File ▸ **Open Session by ID…**, the same link on
  History's page for This Mac or a host, or a session id pasted into `⌘K`
  (**Open session 3f2a1c…**): give the id, and with a host connected choose
  **Host** (This Mac unless you opened it from a host's page; only that one
  machine is asked). Any Claude Code, Codex or Antigravity session there opens, Temple's
  or not: Temple finds which agent it is and the folder it ran in, asking
  for either only when it can't tell. It says "No session … on <host>" only
  when it looked through every store there; a host that didn't answer is
  said as that.
- **A session is its id on one machine.** Copy a transcript to another
  machine (with rsync, say) and that machine has a second session with the
  same id: it opens, lists and imports there on its own, with its own name,
  colour, pin and archive, and nothing done to one touches the other. Both
  can be open in tabs at once, and both come back after a relaunch. Each
  History page (**This Mac** and each host) lists that machine's sessions
  only, and **Show in History** opens the session's own machine's page
  ([ADR-041](./DECISIONS.md#adr-041--a-session-is-its-id-on-a-host)).
- **Screenshots and files.** Dropping a file or an image on a tab on a host,
  or pasting a screenshot or a copied file with `⌘V`, copies it to the host
  first, into a new folder of its own in the host's temporary folder (`$TMPDIR`
  or `/tmp`) that only your account can read, and types the host's path, so the agent there
  can open it. "Copying shot.png to <host>, then adding its path to your prompt…"
  shows over the terminal's top-right corner while it goes (a pasted screenshot is
  "the image"). If a copy fails, nothing is typed (not even the other files of that
  drop) and a note names the file, why, and what to do, until you click **OK**.
  Folders, and files over 100 MB, are not copied. A file on a disk or server
  that stops responding (a network share gone away) fails after 10 seconds
  without a byte (30 before the first, so a sleeping disk can wake), so it
  doesn't hold up the tab's later drops; a slow share that keeps answering
  is copied whole.
  The host clears its temporary folder as it always does; Temple deletes
  nothing there ([ADR-045](./DECISIONS.md#adr-045--files-dropped-on-a-tab-on-a-host-are-copied-there-first)).
- **It keeps running.** The agent runs inside a hidden tmux server of
  Temple's own on the host (`tmux -L temple`, tmux 3.2 or newer), so it
  survives a dropped connection, a sleeping Mac and a Temple quit while it
  works. A tab that loses its connection says so: "Disconnected from
  <host>. The session is still running there." when the host confirms it,
  that Temple is waiting to reconnect when the host isn't answering, or
  that Temple can't tell; **Reconnect** attaches to the same session.
  When the connection itself failed (the Mac slept, the network changed),
  Temple reattaches on its own as soon as the host confirms the session is
  still running, to that same session and nothing else; the one thing it
  resumes by itself is a session proven to have stopped while nobody
  watched (below). While the host isn't answering, the tab
  says "Reconnecting to <host>…" and offers nothing to choose: it asks
  often at first, then every five minutes for as long as the host is on in
  Settings (every 30 seconds while that tab is on screen), at once when
  your Mac wakes or a network path becomes usable, and when you switch to
  the tab. When waiting won't mend it (a refused key, a changed host key)
  it says "Can't sign in to <host>. Temple keeps trying." with
  ssh's reason under it, and keeps asking. It never resumes the session,
  which may still be running there, and a window nobody can see (hidden,
  minimized) resumes nothing until it comes back. A host that answers but
  can't say whether the session runs is asked for about 34 minutes; its
  tab says "Can't tell if Claude Code is still running on <host>. If it
  is, Resume asks before starting a second one." with **Resume**, which first looks
  whether anything on the host runs the session (below) and opens it when
  nothing does. That is rare: when Temple's tmux server on a host that
  didn't restart can't be reached, Temple settles it itself on the machine
  the run started on: a server still there is asked to make its socket
  again, and a server gone, with nothing on the host running the session,
  ends it ([ADR-075](./DECISIONS.md#adr-075--a-session-that-stopped-on-its-host-comes-back-without-a-question)).
  A client detached from the host's side stays disconnected.
  A reattach that fails on the way (after a sleep the old connection can
  be half-down, and the step that sends the attach over it fails) keeps
  the tab on its session, waiting to reconnect in the same way; it never
  needs a relaunch. The same holds when Temple's own launch step never
  reached the host (it exits 125), and when another Temple attached to the
  session while this tab was checking it (the tab shows Reconnect rather
  than waiting forever). Every remote tab's exit, the host's answer, each
  reattach and each retry are written to `<state dir>/logs/remote.log`
  (and the unified log), to trace a report like this one later.
  Temple stops reconnecting a host that answers when an automatic
  connection ends before reaching the session, or when three in a row each
  last under a minute; choose Reconnect to try again. If a reattach finds the session already
  gone, or a later check confirms it ended, Temple closes the tab and says
  why in the sidebar; a line for one session offers Open session while the
  session is still there (opening it can resume the conversation from its
  transcript), and lines for several sessions are grouped by host. When the
  host itself restarted, which ended everything on it, or Temple's tmux
  server there went while the connection was down and nothing runs the
  session, the tab stays and resumes the conversation from its transcript
  as soon as it is on screen, with no question: at once for the tab you are
  looking at, and for the others when you switch to them. A server that
  went under your eyes (you ended its last session with `/exit`) is yours:
  that tab closes as any finished agent's does. If Temple's own resume
  doesn't hold (its connection drops at once), the tab says "<host>
  restarted, so Claude Code stopped. Your conversation is saved." (or
  "Claude Code stopped while Temple couldn't reach <host>. …") with
  **Resume**; a resumed agent that itself ends at once shows what it
  printed, as any agent that ends at once does. Temple knows a restart by
  the host's boot
  ([ADR-068](./DECISIONS.md#adr-068--a-restarted-host-and-a-silent-one-are-told-apart),
  [ADR-075](./DECISIONS.md#adr-075--a-session-that-stopped-on-its-host-comes-back-without-a-question)).
- **A new tab gets the host's environment as it is now.** Each new tab on a
  host starts with what your login shell there exports at that moment, not
  what Temple's tmux server on the host started with, so a variable you
  change on the host (a new `CLAUDE_CODE_OAUTH_TOKEN` after the old one was
  revoked, say) reaches the next tab you open. A tab already running keeps
  the environment it started with, as any program does. To give it the new
  one, use **Restart <agent>** in the tab's menu: the run is stopped and the
  session resumes in the same tab under the new environment (anything it
  was running in the background may end, and Restart lists it first).
  Claude Code's `/restart` doesn't help, because it relaunches with the old
  environment. If the login shell takes more than
  about five seconds to answer, the tab gets the environment ssh gives it.
- **Working and waiting.** An agent on a host is working while it is busy
  with a task and waiting otherwise; only a working one is ever asked about.
- **Closing a tab** means what it means locally: closing a tab whose agent
  is waiting for input stops it, at once, and opening the session later
  resumes it from its transcript. A working one asks "Claude Code is working
  on <host>." ("Detach leaves it running on <host>; Stop ends it.") with
  **Detach** (the default: it keeps working, and you can open it again),
  **Stop** and **Cancel**; a tab reattached a moment ago, before anything
  has said whether its agent works, asks "Claude Code may still be working
  on <host>." instead. The tab's ×, its menu, the sidebar row's menu and
  File say this where you act: on a tab on a host the menus read **Detach
  from <host> (keeps running)** directly above **Close tab (stops the agent
  if it is waiting for input)** (File: **Detach from <host> (keeps
  running)** above **Close Tab**), and the × says what closing does there.
  Detach closes the tab and leaves the agent running, working or waiting.
  On a host, a tab whose agent has just started (a new session or a resume)
  and has received nothing from you since counts as waiting once its title
  has been quiet for a few seconds, without waiting for the settle timer;
  any key, paste, or click it takes in since means the usual rule, so `⌘W`
  soon after an answer still asks. Tabs on this Mac keep the settle timer's
  reading.
- **Left running.** When the host does not answer as you close a tab, or
  another terminal is attached to the session, Temple leaves it running and
  says so once, in orange, naming the session ("“<title>” wasn't stopped:
  <host> didn't answer when you closed its tab. It may still be running.";
  a Stop whose session Temple could not even look up, its record of
  sessions unreadable, says that instead).
  It never stops anything later on its own. **Running sessions on <host>…**
  (in Settings ▸ Hosts, in a host project heading's context menu, on a tab
  whose stop failed, and on every such notice) lists every session Temple
  started on that host and still tracks, with its state (**Running in a
  tab** when a tab in this Temple is connected to it, **Running** when it
  runs without one, even if a terminal or another Temple is attached, or
  **Status unknown**; the tmux session's name is its tooltip). Each row has
  **Open** (a tab attached to it, as its sidebar row opens it; one with no
  row opens by its run, and one with no folder on record says what to do
  instead) or, when it
  is open in a tab here, **Show tab**, and **Stop** (its sidebar row stays,
  so you can resume it later); a row that was left running says why in
  orange and has **Dismiss**, which clears that note (it keeps running
  either way). Stopping a working agent, here or with a row's **Stop on
  <host>**, asks first ("Claude Code is working on <host>. Stop it?"); one
  waiting for input stops at once. A row whose agent still runs on its host
  can't be archived until it is stopped ("Stop it on <host> to archive").
  Temple never lists or stops a session it did not start, and never touches
  your own tmux sessions.
- **Quitting.** Temple stops no agent on a host when it quits, working or
  waiting: each tab's connection is detached and the agent keeps running
  there. When a host has a connected tab, the quit prompt says "An agent on
  this Mac is still working." about local working agents and adds
  "Sessions on <host> keep running; their tabs reconnect when you open them
  next launch." (with no host, it reads as it always did). After relaunch
  each comes back as a tab that attaches when opened; closing one you have
  not opened yet, while its session still runs on the host, asks ("Claude
  Code may still be working on <host>.": **Detach** keeps it running,
  **Stop** ends it). A saved tab whose row is archived comes back as an
  inert chip even if it was the one on screen: nothing opens it until you
  do. A host that answers
  says once, in the sidebar, how many sessions from before the quit it found
  still running there and not open in a tab, with **Running sessions on
  <host>…**; that or × marks them seen. Sidebar lines about hosts show one
  at a time: a second host's line waits until the first is dismissed, and a
  line stops counting a session the moment you stop it (from the sheet, a
  row's menu, or a tab you close), going away when none is left.
- **A session that is already running.** Before Temple resumes a session, on
  this Mac or a host, it looks whether one of that machine's processes is
  already in it: another tab, another Temple, a terminal, another app. If so
  the tab says where, and nothing starts: "This session is already running in
  Temple on <host>. Opening it in this tab too starts a second agent on the
  same conversation and files." On this Mac it can also be running "in another
  tab of this Temple", when the agent there went into it with `/resume`.
  **Check again** looks again, **Open anyway** opens it, **Close Tab** leaves
  it alone. If Temple couldn't look (the host didn't answer, or can't list its
  processes) it says so, with the reason, and asks
  the same. `temple sessions open` refuses with the same words
  (`already_running`), or with `opening` if the host has not answered in time;
  `--force` skips the check for that open. A host that asks for a password on
  every connection can't be looked at before its tab connects, so the first
  resume there asks
  ([ADR-069](./DECISIONS.md#adr-069--before-resuming-a-session-temple-looks-whether-it-is-already-running)).
- **When Temple can't tell.** If a host answers and Temple still cannot tell
  whether a session is running there, opening it only tries to attach.
  **Resume** starts it again from its transcript after the same look as any
  resume: it opens when nothing on the host runs the session, and asks as above
  when something does or the host can't be looked at
  ([ADR-075](./DECISIONS.md#adr-075--a-session-that-stopped-on-its-host-comes-back-without-a-question)).
  A session stopped before it had a conversation offers
  **Start a new session here**; one whose conversation Temple couldn't check
  offers **Try to resume** too. Either removes it with a link that says
  which: **Remove from Temple**, or **Archive session** when it is named,
  pinned, colored or has a transcript (restore it from History). Nothing is
  stopped by it.
- **Removing a host.** **Remove** (either kind of host) asks the host what
  Temple started there first. With sessions still running, it asks: "2
  sessions are still running on <host>." with **Remove, leave them
  running** (the default; Temple can't list or stop them until the host is
  added again), **Stop them and remove** (a stop that fails keeps the host
  and says why) and **Cancel**. With none, or no answer, the host is removed
  at once. `~/.ssh/config` is never changed. Editing a host added by address
  disconnects its open tabs (their agents keep running; Reconnect in each).
  A connected tab counts as running for that question even when the host's
  probe can't tell. A tab still open for a host just removed says so at
  once, with **Open Hosts in Settings**, and says what brings it back for
  the state it is in: a tab that was connected or connecting is left
  disconnected and gets Reconnect once the host is added again; a tab not
  yet opened opens once the host is back, when it is next shown; a tab already showing its own question
  (a stopped or ended session) only says to add the host again. A tab on a
  host Temple doesn't have says so too.
- **New Codex sessions.** Codex picks its own session ID, so a new Codex
  session on a host reads "New Codex session" until Temple learns the ID;
  it reopens and restores like any tab meanwhile. Temple identifies it on
  its own only when the Codex process it started holds the session's file
  open. By default Codex's shared app server writes that file, so Temple
  looks for sessions begun in the folder since the tab opened. When exactly one
  matches, you have typed into the tab, and Temple has not asked about it
  (nor have you declined a candidate for it, even before a relaunch), and
  no other new Codex session Temple started in that folder is still
  unidentified, Temple says yes on its own, exactly as you would, and the
  tab says: "Linked this tab to “<first prompt>”, the only Codex session
  started in this folder since the tab opened. If that's the wrong session,
  close this tab; “<first prompt>” stays in the sidebar." Closing the tab
  works as usual: an idle agent is stopped, a working one asks Detach, Stop
  or Cancel, and the session's row stays in the sidebar until you archive it. With two or more, or once it has asked, the tab
  says "Codex picks its own session id, so Temple can't tell which session
  this tab is." and asks: "Is this the session?" with the first prompt, the
  folder's full path and when it started (relative to the tab, "4 s after
  this tab opened", when that is known), earliest first, and **Yes, that's
  it** or **Not this one**; with nothing left to ask about, it says "No
  other Codex session has started in this folder since the tab opened."
  (the tab keeps working; it gets a sidebar row once Temple finds its
  session; when the one it found is another tab's, it says Temple couldn't
  tell), with **Try again**, which shows that it is checking and then "Checked again: still
  none." when it finds nothing new, and never offers a declined candidate
  again. With
  `--no-daemon` in Codex's arguments, Temple identifies the session on its
  own; the Hosts card says which, from the arguments.
  A Codex session that ended before Temple learned its ID asks in one
  sentence, "Codex ended on <host> before Temple learned which session this
  was. Is it “<first prompt>” (<time>)?", with **Yes, that's it**, **Not
  this one** and **Start a new session here** after it and **Remove from
  Temple** at the edge (in a narrow window the answers sit on a row under
  the sentence); where its terminal was, one line says "Codex's last screen
  on <host> isn't kept after it ends." Answering yes closes its tab, as a
  local exit does, and the selection follows the tab that becomes active.
  The session's row sits at the top of its project, titled with that first
  prompt until Codex's own title arrives; opening it resumes it.
- **New Antigravity sessions**
  ([ADR-044](./DECISIONS.md#adr-044--antigravity-on-hosts-as-claude-and-codex-run-there)).
  `agy` starts a conversation at your first prompt, so a new Antigravity tab
  on a host reads "New Antigravity session" until then. Once you have sent
  it, Temple learns which conversation it is from the `agy` process the tab
  started (the conversation it holds open), on the same schedule as a new
  Codex tab, and the tab becomes that session; nothing is asked. A tab that
  ends before Temple could look says "Antigravity ended on <host> before
  Temple learned which session this was.", with **Start a new session
  here** and **Remove from Temple**. Its title, folder and first prompt are
  read on the host with its own `sqlite3`, and nothing is written to
  `agy`'s files.
- **Banners.** A tab's banner puts its answers (Reconnect, Resume,
  Start a new session here, Yes and No) right after its sentence as small
  buttons; only a dismiss-type link (Remove from Temple, Archive session,
  Cancel connecting) sits at the trailing edge.
- **Scrolling and find.** tmux keeps a session's history. The wheel scrolls
  the terminal's scrollback, and the first key you type returns to the
  prompt (the shortcuts panel says so, with the close and Detach rule);
  the keys tmux itself uses to move through history (the arrows, Space,
  Page Up and Page Down) move instead. A drag selects and
  copies (to the Mac clipboard with tmux 3.3 or newer); `⇧`-drag selects in
  Temple's own terminal. `⌘F` searches what the tab has shown since it
  connected, and its bar says so. Temple's tmux runs on a socket of its
  own (`tmux -L temple`) and starts without reading any tmux config, so a
  tmux already set up on the host, with its own config, changes none of
  this.
- **Links.** `⌘`-click opens web and mail addresses in this Mac's apps. A
  file on the host, or an address such as `localhost:3000` that would mean
  this Mac once opened here, doesn't open: a note says which machine it is
  on. Links hidden behind words need tmux 3.4 or newer on the host.
- **What stays on this Mac.** The usage meter and Reveal in Finder. The
  command line starts (`temple sessions new --host`), lists, opens, talks to
  and closes sessions on hosts; `temple sessions close` refuses one that is
  working, and `--force` detaches it rather than stopping it, whether or not
  its connection is up; it also refuses a restored chip whose
  session may still be running on its host (`⌘W` asks about that one), and
  `--force` closes the chip and leaves the session as it is. `temple
  sessions open` on a tab whose connection ended reconnects it, as clicking
  its row does.

## Launcher / home page

`⌘⇧H` shows the home page without closing existing tabs. Its masthead presents
the Temple mark and title. Under it are the two
things you come to it for, and nothing else
([ADR-042](./DECISIONS.md#adr-042--the-sidebar-shows-what-is-open-then-what-is-recent)).

**Start** has a New Session row for each agent, named in full (New Claude
Code Session, New Codex Session, New Antigravity Session), the default agent
first and the second agent next, as the `+` menu orders them, each saying where it starts ("in acme-api", with the host's tag, a computer and its name, for a project
on another machine): the active project, else the last-used one. With no
project yet the rows end in "…" and ask for a folder. They show `⌘T` and
`⌥⌘T` while a project is active (the keys' condition). A last row, **New
Session in Another Project…** (**…or Host…** with a host
enabled, `⌘N`), opens the `⌘N` picker, which lists every project, Choose
Folder…, and each host's folders. In the picker the agent's own mark sits
where `⌘K` has its magnifier; a click on it, or `⇥` (`⇧⇥` back), changes
the agent, in the `+` menu's order. A project's age is the list's ("5m",
"3h"), as in the sidebar.

**Continue** lists your five most recent sessions that aren't open in a tab
and can be resumed, each with its project (and machine) and age; choosing
one resumes it.

At the foot, one line of key hints opens the rest of Temple by click or by
key: **⌘K Search Sessions**, **⌘Y History**, **⌘/ Keyboard Shortcuts**,
**⌘, Settings**.
Archived sessions are History's Archived scope (`⌘⇧Y`), and switching
projects is `⌘P`. The home page is the general creation surface—there is no
new-session modal or prompt composer.

## Command palette, history & search

- Sidebar search filters session titles in place. The magnifier in the
  sidebar's title bar unfolds the field under the band and focuses it, revealing
  the sidebar first if it was hidden; the field folds away when it is empty and
  loses focus, on Esc, or from its ✕. It has no shortcut (`⌘F` is
  find-in-terminal).
- `⌘K` opens a top-anchored command palette. With an empty query it is a
  switcher over the **open** sessions only, in the order you last visited
  them, the one on screen first: the same order as `⌃⇥`. An agent working in
  the background does not move its session up. A typed query lists open
  matches first, then closed ones; each group is best match first, open
  matches that score the same in visit order, closed ones by their last
  activity. `⌘K` jumps; `⌘Y` browses.
- Typing searches every Temple session and weights open matches above closed
  ones. Search matches the *displayed* title — a rename or the agent's own
  title — as well as the original first-prompt title, whichever scores better.
  Choosing a result opens or focuses it and switches project context as needed.
  Any typed query ends with one more row, **Search history for "…"** (the only
  row when nothing matches; `↓` past the last result reaches it), which opens
  the History tab already searching for it: archived sessions and ones from
  other terminals are never in `⌘K`, but they are in History.

### History tab (`⌘Y`)

A tab, not a panel: a singleton utility tab beside Settings, opened or focused
by `⌘Y` or View ▸ Session History. A command that names a place goes there:
pressed while History is the active tab, `⌘Y` stays on it (pressed while ⌘K
is open over History, it only puts the panel away). `⌃⇥`, or Esc once the
search and selection are clear, goes back to the tab you came from. It lists **every session
Temple or the disk knows about**, one status per row — Temple's (archived ones
included) and everyone else's — and is the one door through which the others
join and archived ones come back
([ADR-028](./DECISIONS.md#adr-028--history-is-a-tab-over-the-whole-disk-and-the-one-way-in),
[ADR-031](./DECISIONS.md#adr-031--archive-is-a-scope-of-history)).

- **Three-pane layout.** History is arranged left to right: a collapsible
  **Facet Rail** (Views, Projects with quick filter, When, Agents, and active
  Color marks, each with live disjunctive counts), the paginated **Session
  List** grouped by day, and a collapsible **Card Inspector** on the right
  using the same grouped-card treatment as Settings. A single 48 pt top bar
  holds the Filters toggle, the machine switcher (only when a remote host is
  enabled), a tokenized search field (active filters appear inline as
  removable chips), the Inspector toggle, and the `•••` menu (last updated
  time, **Refresh**, **2-line preview rows**, and **Open Session by ID…**).
- **A snapshot, read on demand.** The page reads both stores when it is shown
  and on Refresh (`⌘R`, View ▸ Refresh History), skipping a redundant disk
  rescan when revisiting within 30 seconds of a completed read. It is never
  watched. Temple's own rows, archived ones included, come from its database
  and appear before any file is read; disk rows stream in newest first under a
  progress count inside the search field. Temple's rows are its database rows
  (ADR-029), so their titles match the sidebar; a transcript only fills what a
  row does not state. Closing the tab forgets its search, filters and selection
  but keeps the rows: reopening shows them at once and refreshes underneath.
  Filtering, search, and facet counts run off the main thread, and the list
  renders in pages of 150 rows with a **Load more** control so large histories
  open and scroll immediately. Noise (a folder that is gone, `/`, Codex
  exec/SDK runs) stays hidden. A store that cannot be read is named in a
  banner with its error as thrown, and the other store's sessions still show,
  as do the rows it showed before: only a store that was listed completely
  can say a session is gone. A read parses only transcripts that changed
  since Temple last read them, across relaunches too (ADR-032).
- **Rows.** Compact single-line rows grouped under Today / Yesterday / date
  headers: leading status icon (or activity dot when open), agent badge,
  displayed title, optional condition badge (**Missing file** or **Folder
  missing**; on a host page, **In a tab on `<host>`** or **Archived on `<host>`**),
  project name, and time. Searching automatically reveals a quiet second line
  with the matching branch or message snippet; **2-line preview rows** in the
  `•••` menu shows the latest message snippet on every row.
- **Card Inspector.** Selecting a session immediately displays its metadata
  header (agent, model, status pill, title, clickable project and branch filter
  chips, date, and primary/secondary actions), any condition notice, and
  grouped cards: **Where you left off** (bounded recent turns read on demand
  for local sessions through `HostSessionSource.conversation`, with **Show
  thread** / **Show less** toggle), **Started with** (the opening prompt
  when distinct from the title), and a collapsible **Session info** card
  (folder with Reveal/Copy, machine, session ID with Copy, status, and color
  mark swatches). Selecting two or more rows switches the Inspector to a bulk
  action panel (Archive, Restore, Import, Copy terminal commands, and batch
  color tagging) with a breakdown of what is selected.
- **Whose sessions.** With a host enabled, the machine menu in the top bar
  chooses **This Mac** (this page; it contacts no host) or a host, whose page
  lists the sessions in that host's own Temple
  ([Sessions on a host](#sessions-on-a-host)). Browsing a host's page never
  fires unsolicited SSH reads per row selection.
- **Search and filters** narrow the page in place and keep the day grouping:
  search matches the displayed and original titles, project, branch, the last
  message, and a session-id prefix, with multi-word AND matching across fields.
  Views (**All Sessions**, **In Temple**, **Archived**, **Not in Temple**;
  labeled **All**, **On this Mac**, **Archived on this Mac**, **Only on
  `<host>`** on a host's page), **Projects**,
  **When** (Any time, Today, 7 days, 30 days), **Agents**, and **Color** all
  compose with search and show disjunctive counts. When a filtered search finds
  nothing but broader results exist, the empty state offers **Search all
  projects (N matches)** or **Search without filters (N matches)**, plus host bridges when a
  host is enabled. Any filter change clears the selection and highlights the
  first row. Filters belong to the tab and reset when it closes; nothing is
  persisted.
- **Selection** is the native vocabulary: instant mouse-down click,
  `⌘`-click, `⇧`-click, arrows (`⇧` extends, `⌥` jumps a day, `⌘` to the ends),
  `⌘A` for everything in the current view. Hover is a separate fill and never
  moves the selection. On open the search field has focus and the first row is
  selected. While any text field has focus, editing keys belong to that field;
  clicking a row or pressing Tab moves keyboard focus to the list so `⌘A`,
  `⌘C`, `⌘⌫` and `⇧`-arrows act on rows.
- **Return or a double-click opens** the selected session — an outside one
  joins as opened, like any resume, and an archived one is restored on the
  way. An archived row that cannot resume (no transcript, folder or agent) is
  restored instead, and opens nothing. With two or more selected, Return opens
  nothing (a tab is a process), but when every selected row is archived it
  restores them all.
- **Restore** brings back one session: one in an archived project comes back
  on its own, and the rest of the project stays archived. **Restore project**
  (the row's context menu, the Inspector, or the archived-project banner)
  brings back the project with every session in it you have not archived
  yourself. A restore is one `⌘Z` (Edit ▸ Undo Restore Session / Sessions /
  Project), and undo puts each row back exactly as it was: a session Temple
  archived stays Temple's. A floating toast at the bottom of the list confirms
  the action with **Undo `⌘Z`**.
- **Import** — from the Inspector, the row's context menu, or `⌘I` — asks
  first, naming each session by its displayed title and where it will appear
  (the sidebar, or History under Archived for a project that is archived), and
  saying nothing runs and no file on disk changes. Imported rows join as
  *imported*, appear in the sidebar at once, and confirm in the floating Undo
  toast even when the import empties the view. `⌘Z` (Edit ▸ Undo Import, or
  Undo on the toast) takes the import back, row by row, only while a row is
  still untouched — a session renamed, pinned, colored, archived, retitled by
  its agent, or opened since (even if its tab has closed again) stays in
  Temple, and so does one running in a tab; the notice says which reason kept
  which. An undone session leaves Temple's rows, and the sidebar, at once. A
  failed write is reported with its error and titles; the rest stay imported.
- **Context menu:** Open Session (or Switch to Tab / Restore & Open / Import &
  Open), Archive / Restore / Restore project / Import into Temple…, Copy
  terminal command, Copy session ID, Reveal session file in Finder, Reveal
  folder in Finder (or Copy folder path on a host), Color mark, Show in sidebar
  (lights the row and scrolls the rail to it), and Show only *project*. Right-
  clicking with multiple rows selected opens bulk actions for the selection.
- **Keys** while History is active: `⌘F` focuses its search (Edit ▸ Find in
  History), `⌘R` refreshes, `⌘C` copies the selection's resume commands, `⌘⌫`
  archives the selection (when the list has the keyboard), Esc clears the
  search, then the "Archived just now" chip, then the selection, then goes back
  to the previous tab. Esc and Return act on what is typed, even within the
  search's debounce. Arrows, Return and Esc drive the list from History's own
  search field too; `⌘A`, `⌘C`, `⌘⌫` and `⇧`-arrows are the list's only while
  no field has focus. In the sidebar search, rail project filter, or a chip
  being renamed every key stays that field's. While the import sheet is up,
  every key goes to it.
- `⌘⇧Y` (View ▸ Archived Sessions, the launcher's Archived sessions) opens
  History in its Archived scope, leaving search and filters as they are;
  pressed on History already showing Archived, it stays, like `⌘Y`. Opening
  an archived session anywhere else unarchives it too; a session resumed
  outside Temple stays archived, because activity on disk is not a decision.
- A session Temple archived itself is tagged **Missing file** or **Folder
  missing** after its title, and the Inspector explains why. Restore brings it
  back like any other; a file that turns up again does not, and Temple does
  not watch an archived session's files at all.
- The palette and History fields include a `×` clear control. Esc dismisses
  any panel from anywhere.
- Floating overlays (`⌘K`, `⌘N`, `⌘/`, `⌃⇥`, `⌘P`) leave the window undimmed,
  matching Spotlight and the macOS app switcher. Clicking outside any overlay
  dismisses it (for `⌘K`, `⌘N`, and `⌘/`, clicks on the tab strip also dismiss
  the panel instead of mutating tabs). The search panels (`⌘K`, `⌘N`) say their
  keys in one line at their foot ("↑↓ to move · ↩ to open · > for commands · esc
  to close"). In dark mode every opaque panel's and popover's surface is a step
  lighter than the page, `⌘P` uses native macOS 26+ Liquid Glass (falling back
  to `NSVisualEffectView` on macOS 14–15), and panels arrive with an opacity
  fade only (no scale bounce). A title in `⌘K`, `⌃⇥` and the home page's
  Continue list runs up to its project name rather than stopping short of a
  fixed column. `⌘/` sits over the detail pane when it fits there, else as near
  it as the window's margins allow; its keys are drawn as a menu draws them.
  `⌘K`, `⌘P`, and `⌘/` are mutually exclusive — presenting one dismisses the
  others, and `⌘Y` and `⌘⇧Y` put them away too.

## The Board (`⌘⇧B`)

Sessions as cards in columns you arrange (ADR-071). It is a tab like History
and Settings, first in the strip whatever project is in front, so it is always
in the same place to go back to; it comes back after a relaunch if it was open.
Home is unchanged.

- **Columns.** In Progress, Needs Reply, Blocked, Later and Done to start with.
  **Add Column**, at the top right, makes your own. **Display** beside it shows and hides them; double-click a name
  to rename it, drag a heading to move it. With the pointer on a heading, the
  crossed-out eye hides the column and **…** turns its cards' last replies off,
  closes its tabs, and deletes it (its cards go to Later). In Progress, Later and Done can be renamed, not deleted. Columns
  are shared by all projects.
- **Hidden columns** take no room on the page. **Display** lists every column with
  its count and a switch, and a dot if an agent in a hidden one needs you. Columns
  share the page's width down to 340 points each, then scroll sideways.
- **Where a card starts.** A session with an open tab is In Progress. Unused for
  three days, it moves to Needs Reply if its agent's last reply ends by asking you
  something, or else to Later; one you gave a colour stays In Progress. Closing its
  tab moves it to Done, except from Needs Reply, Blocked, Later or a column of your
  own, where it stays. Nothing goes to Blocked by itself. A card you move stays
  where you put it. Whether a reply asks something is a guess from its last lines.
- **What is on it.** Every session with an open tab, every one you put in a
  column, and every one closed or used in the last week. A project on a host is a
  project of its own, with the host's name, as in the sidebar: the same folder on
  two machines is two projects. Archived projects are not there.
- **The column is yours; the mark and the dot are the agent's.** They are the
  sidebar's: the agent's mark moves while it works, and an open session's dot
  is green, gray, orange or red as in
  [Notifications & activity](#notifications--activity). An agent that asks
  something has its question on the card; otherwise the card has the first lines of its
  last reply, and below them the git branch, unless it is the main one. A closed session is dimmer and has no
  dot. The time is when you last used it. What an agent does never moves a card, except that giving a session in Needs Reply, Later or Done new work moves it to In Progress.
- **Opening.** Double-click, Return, or right-click ▸ Open. A click only
  selects. Space shows the selected card's last messages
  beside it, until you scroll, click or press it again; the pointer alone shows nothing. Coming back from a tab selects its card.
- **Moving.** Drag a card, or several (⌘-click, ⇧-click), or right-click ▸
  Move To, which also reaches a hidden column.
- **Done.** Moving a card to Done (`⌘⌫`) closes its tab; it asks first if the agent
  is working. It archives nothing. Opening it again takes it out. Done shows the
  last week: what you moved there, closed or archived.
- **Starting agents from here.** **+** beside a project's name (or in a column's heading
  in Combined view, or right-clicking any column) opens a text box for what the agent
  should do, over one row of icons. The agents are at the left, one click to choose. The button at the right
  says what will become of the message, **Draft**, **Send** or **Schedule**; its
  arrow chooses, before or after you write, and nothing happens until you press the
  button or `⌘↩`. Return is a new line. `⇥` goes from the text to the agents, the time
  and the button (`⇧⇥` back): the arrows change what it is on, Return presses it, and
  typing goes on in the text. In the calendar the arrows move the day or the hour, and
  `⇥` goes between the two. Send runs the agent in the background while
  you stay on the Board, so several can be started one after another, and the next
  box starts with what you did last (in Later, a draft). The project is named only
  where the page doesn't show it. The corner button opens the same text in a large
  box over the dimmed page; `Esc` goes back to the small one. `Esc`
  in the small box, or opening another, keeps what was written as a draft and never
  sends it; × discards it, with Undo. Showing only another project
  keeps it as a draft too, and says so. Drafts are saved as they are made,
  and quitting, or hiding the column, keeps what is still in the box as one. A
  scheduled message left with `Esc` keeps its time if you changed nothing;
  changed or emptied, it is a draft, so that nothing half written goes out.
- **Drafts.** Double-click edits one: it has no session to open until it is sent.
  Right-click ▸ Send Now sends it. If its agent ends without taking the message (a
  login that ran out, say), it is a draft again. Temple looks in the session's
  transcript for it; if it can't tell, it says the message may not have been sent.
- **Scheduled messages.** The clock beside the button is dim until Schedule is chosen; it
  then opens a month and 5-minute time slots alongside an editable exact-minute time field
  (e.g. `2:28 AM` or `14:28`), with In 1 hour, This evening and Tomorrow morning above. The card shows a clock and when.
  Temple must be running to send it, on any page. If its time went by more than ten
  minutes ago (Temple closed, the Mac asleep, its host away) it is not sent: it is a
  draft again, and a bar over the page says **Scheduled message not sent** until you
  press **Show**, which selects it on the Board, or ×.
- **Projects.** The row at the top left lists them, in the sidebar's order. A
  click shows one project alone, ⌘-click several, **All Projects** everything. A
  dot marks a project with an agent that needs you or has finished (orange), or
  is working (green). Those that don't fit are in a menu at the end.
- **By Project or Combined.** The Board opens by project: a block for each, apart
  from the next, holding its cards in every column under a bar with its name. The
  page scrolls as one, under the
  columns' names. **Combined**, at the top right, puts all projects' cards
  together, and each column then scrolls by itself, as it does with one project
  chosen in the row at the top. A click on its bar collapses the project in every
  column at once, ⌥-click all projects. The bar stays in view while its cards
  scroll, and says what its agents are doing. Projects don't change places while
  the pointer is over the Board. A card stays in its project when
  dragged.
- **⌘Z** undoes a move, a new or deleted card, a closed tab and every column
  change, and nothing else you did since. A tab it brings back is not running. It
  never archives a session you have opened since, and a redo that would stop new
  work asks first.

`make demo-board` opens it with made-up sessions and stand-in agents.

## Notifications & activity

Every open session has an activity dot in both its tab chip and sidebar row:

| Dot | Meaning |
|---|---|
| Green | The agent is running. |
| Gray | The tab is open and idle. |
| Orange, pulsing | A session needs attention — the one dot that moves. Usually a background one; an agent that reports it is blocked stays orange on screen too (below). |
| Red | The process exited during the retained launch-failure window. |

Temple derives these states from signals available through the terminal. A
Return submitted to the terminal marks the session running. A terminal bell or
desktop-notification escape (OSC 9 or OSC 777) marks the focused session idle or
a background session as needing attention. Without a stronger signal, roughly
15 seconds of quiet settles a running session to idle.

An agent that reports its own state takes over from those guesses for the
rest of its run (OSC 7501, the program status protocol; ADR-052). Temple
answers the agents' check for support, so Claude Code, Codex and Antigravity
send their reports. Working is running. Blocked (a permission prompt, a
question, a login) needs attention in any tab, and stays orange while you look
at it, until the agent moves on. Done, an error, or a turn that ends without
saying done need attention in a background tab and are idle in the tab you're
on; idle is idle on screen, and in a background tab keeps attention you
haven't looked at yet. Viewing a tab clears attention, except for blocked. A
report you have already seen, sent again right after itself, doesn't turn
the tab orange again; a different one, or the same one after another
report, does. A title change, Return, a bell or the
settle timer no longer changes that tab's state; a bell or OSC 9/777 still
posts its notification. A new run starts on the guesses again until the
agent reports. Only the agent's own record counts, not its subagents'. Tabs
on a host keep the guesses: tmux drops these reports.

**A working agent's mark moves** (ADR-056). While an agent reports that it
is working, its mark in the tab chip and in the `⌃⇥` switcher moves in the
agent's own manner, in place of the green dot: Claude Code's star cycles
through the glyphs its own spinner uses, and a band of full colour runs
across Codex's and Antigravity's marks, which dim around it. Only the
agent's report starts it, never Temple's guesses, so a tab on a host and a
tab whose agent doesn't report keep the still mark and the dot. With
Reduce Motion on, the mark holds still and the green dot shows instead.
While the window is covered or minimized, the motion pauses until you can
see it again. The sidebar, `⌘K` and History
keep the still mark.

**Temple's own icon shimmers while any agent works** (ADR-057). In the
Dock and the `⌘⇥` app switcher, a faint light crosses the copper of
Temple's icon every 4 seconds while any tab, in any project, has an agent
that reports it is working; the icon is plain again two seconds after the
last one stops, and when Temple quits. It follows the same rule as the
tab marks: only an agent's own report counts, so tabs on a host and agents
running outside Temple never start it. With Reduce Motion on, or while
the screens sleep, the icon stays plain.

**Claude Code and `CLAUDE_CODE_DISABLE_TERMINAL_TITLE`.** Claude Code uses
one switch for its tab titles and its state reports. When the value Claude
Code ends up with is non-empty (`0` and `false` count as set; Claude Code
2.1.337), it sends no reports. That value comes from the environment Temple
launches it with and the `env` of its settings files
(`~/.claude/settings.json`, a project's `.claude/settings.json` and
`.claude/settings.local.json`), where one file can override another. Its tabs then run on
the guesses above; Codex and Antigravity tabs are not affected. To check a
tab: `temple sessions get <id>` shows an `agent report` line
(`program_status` in `--json`) once the agent has reported, and none while
the switch is on (no line can also mean the agent cleared its record). To
get Claude Code's reports, remove the variable (or set it empty) in those
settings files and your shell's startup files, then start the session
again: a running session keeps the environment it started with. If Temple
itself was opened with the variable set, its new tabs pass it on: quit and
reopen Temple.
The trade-off: Claude Code then sets its own tab titles again, so a tool
that sets that variable to name tabs itself will see its names replaced.
Its "Claude Code" title never replaces a name (above).
Temple never unsets it for you (a setting you made wins).

A background bell or OSC signal also produces a native macOS notification with
the project, session, and supplied message. Clicking the notification focuses
that session and switches project context.

## Settings

Settings opens as a singleton, card-grouped tab rather than a separate window.
Changes apply live where applicable. Its cards align with History's title and
row-text column (History's row backgrounds extend 12 pt past its text edges),
so the two titles share one edge and no band of the page is left empty; the
command and argument fields take the cards' width. A
problem worth interrupting for shows on the home page above **Start**: an
orange triangle for a warning (the shell's PATH could not be read, so a
tool may not be found), a red octagon on a red-tinted card for a blocker (a
command or its arguments that do not run).

- **Terminal:** font size and font family.
- **Agents:** default agent used by `⌘T`, folder launches, and recent-project
  launches; second agent used by `⌥⌘T` and `⌥⌘N` (Temple picks the first other
  agent until you choose one).
- **Claude:** configurable Command and Arguments fields. The shipped default
  arguments are `--dangerously-skip-permissions`.
- **Codex:** configurable Command and Arguments fields. The shipped default
  arguments are `--dangerously-bypass-approvals-and-sandbox`.
- **Antigravity:** configurable Command and Arguments fields for `agy`. The
  shipped default arguments are `--dangerously-skip-permissions`.
- **Appearance:** System, Light, or Dark theme.

- **Hosts:** the machines you can start sessions on
  ([Sessions on a host](#sessions-on-a-host)). Settings lists them in one
  grouped box, a row each: its last test's dot, name, address, the test in
  words ("Not tested", "Connected", "Couldn't connect") and a chevron; a row
  opens the manager on that host (five, then "and N more"), with **Manage
  Hosts…** under the box (with none, "No hosts yet. Add a machine you reach
  with ssh to run sessions there." and **Add Host…**, which opens the
  manager on Add host); Manage Hosts… is also, with a host added, in the Temple
  menu, and in a host project's or host heading's context menu), which opens the **hosts
  manager**, a 760 × 500 sheet in the shape of System Settings: "Hosts" over
  a shaded list on the left of every host Temple has, by name, each with a dot for its last test
  (green connected, orange with a warning, red couldn't connect, hollow not
  tested) and where it came from; **+** and **−** under the list add and
  remove (− says `~/.ssh/config` is not changed). The selected host's
  details are on the right: its name, then a **Connection** group with
  each action on the row it belongs to: **Address** (in orange, "No longer
  in ~/.ssh/config: ssh may not reach it by this name. Add it back to the
  file, or remove the host." when the config stopped naming it), **Source**
  ("Added in Temple" with **Edit…**, or "~/.ssh/config" with **Open
  ~/.ssh/config**) and **Status** (its status line, with **Test
  connection**). Under it a **Running sessions** group says "Not checked
  yet" until **Show running sessions** asks the host, then lists them in
  place, with the same rows and actions as the Running sessions sheet:
  selecting a host never connects to it. Done and the other buttons use
  Temple's graphite, not the system blue. With none, one pane: the title,
  "No hosts yet" and **Add Host…**, the list column arriving with the first
  host. **+** opens a small sheet with one
  **Host** field ("alias from ~/.ssh/config, or user@host"). Under it,
  "Click a host to add it at once." heads the config's aliases not added yet
  (`Host` entries, one level of `Include`; patterns and `Match` blocks are
  skipped), each beside the `user@hostname` its own `User` and `HostName`
  lines set ("no User or HostName set" when they set neither). Those that
  set a `User` or `IdentityFile` come first and bare names such as
  `github.com` last. Typing filters them; six show until **Show N more**.
  Clicking anywhere on a row adds it at once. Return adds what the field
  holds: an alias is added (matched exactly, else ignoring case when only
  one matches), and `user@address[:port]` or an address opens the form for
  an address filled in (the default button reads **Add**, or **Add host by
  address…** while the text reads as an address); text that is neither
  stays in the field with a note. Return while the config is still being
  read says "Reading ~/.ssh/config…" and waits for it. Under the list,
  "Not in ~/.ssh/config? **Add host by address…**" opens that form
  directly (a name, which Temple uses as the host's ssh name too and which
  can't be changed later, an address, and optionally a user, port, identity
  file and jump host, with **Copy as ssh config**), and **Open
  ~/.ssh/config** opens the file. With no alias to offer the sheet says
  why: "No hosts in ~/.ssh/config." or "Every host in ~/.ssh/config is
  already added." Test connection opens a small terminal, in the app's
  light or dark, where your own ssh connects and asks what it needs (a
  host key, a password, a second factor), then checks the login shell's
  PATH, Claude Code, Codex, Antigravity (optional: a host without `agy` is
  not flagged, though Antigravity is greyed out there), whether tmux can
  start a session (by running the
  exact commands a launch sends) and whether the host ends your processes
  when you log out (`KillUserProcesses`), each with **Show output**. The
  status line says what it found ("Connected as <user@address>. Found
  Claude Code 2.1.283, Codex 0.48.0, tmux 3.4."), each problem in a
  sentence, after the time it ran ("Tested at 10:02: …"); until a test
  runs it says "Not tested since Temple started." (results are kept for
  this run only). Between tests the status also says what Temple's own
  connections to the host found, the ones it makes while updating your
  tabs and sessions from that host: when it last reached it ("Temple last
  reached it 4 min ago, …"), or, once they fail, since when, the latest
  try and why ("Temple's attempts to reach it have failed since 11:40,
  most recently at 11:52: ssh: … Connection refused."). A query that ran
  out of time is not counted as a failure (it may have reached a slow
  host), and a test that gets through ends a failing run: a failure after
  it starts a new one. The newest fact comes first. It sets the dot, whose tooltip, and
  Settings' list, say it in a few words that name the source and the time
  ("Temple reached it 4 min ago", "Tested at 10:02: Codex not found",
  "Couldn't reach it since 11:40"). A connection getting through clears
  a failed test's red, but not a test's warning: it proves the host
  answers, not what is installed. A host that was never tested can
  still start sessions; only a test that ran and found a CLI unusable, or
  tmux missing or too old, rules it out. The Settings section is always
  there, with no host yet too (it is how one is added); its notes, folded
  under **How hosts use your agent arguments** until opened, say that the
  arguments above apply on hosts, and whether Codex's arguments include
  `--no-daemon` (which lets Temple tell new Codex sessions there apart
  without asking).
  `~/.ssh/config` is read when the hosts manager opens and again when Add host…
  opens, never before. Opening the sheet runs nothing (not even `ssh -G`,
  which would run a config's `Match exec` commands).

Agent arguments apply to both new and resumed sessions, on hosts too
(`--dangerously-skip-permissions` included, as Settings ▸ Hosts says). Command paths are
auto-detected and overridable; argument fields are clearable to launch without
extra flags.

Detection runs each candidate's `--version` and launches the first that
answers, in the PATH's own order. A verdict in which a failed probe decided
the winner — something ahead on the PATH skipped, or nothing running at all —
is retried a few times over the next couple of minutes rather than held for
the life of the process (the likely cause seen in the wild: macOS refusing the
first exec of a freshly downloaded binary while it evaluates it). Each
automatic resolution, with the reason anything was skipped, is logged at
notice level under `com.sriramb.temple.app`, category `launch`. Settings shows
the same reasons beside "Also found".

System theme follows macOS live. Light and Dark override it, popovers
included (the usage card, the project switcher): popovers draw on the shared
floating surface with a hairline edge so they separate cleanly from both the
sidebar and the content pane, and when Light or Dark overrides System the
popover window takes that appearance too. The embedded
terminal follows the resolved appearance with Temple-owned Adwaita / Adwaita
Dark palettes and never reads or modifies the user's Ghostty configuration.

## Subscription usage

When a Claude Code, Codex or Gemini (Antigravity) subscription login is present, the sidebar footer
shows a compact usage readout — one headline percentage per agent (the most
constrained window: five-hour, weekly, or a per-model cap), a per-agent
breakdown in its tooltip, colored as it approaches the limit. Each agent's own
CLI is asked, the `claude` and `codex` Temple's sessions run, with Temple's
own environment, so the figures are those of the sign-in a new session would
use (ADR-059). Claude Code answers from its own sign-in, which it reads and
refreshes itself: Temple needs no Keychain permission, and nothing to allow
after a restart. One prompt can still come from it: while the login Keychain
is locked, Claude Code's own read asks for its password ("security wants to
use the login keychain"). A `claude` that runs out of time that way is not run
by the poll again for an hour (the refresh control still runs it), so the
prompt doesn't return every five minutes (ADR-075).
Codex answers what `/status` shows, read from OpenAI now, through Codex's
background server when one is running or a short-lived `codex app-server`
otherwise. Codex plans go by the names Codex gives them (Pro 200, Business,
Business Premium, Enterprise…; an id Codex does not list yet reads as words,
`self_serve_business_pro` as "Business Pro"). Refreshes every five minutes,
on app activation, on unlocking the screen, and on click — each path floored,
and a 429 backs off for an hour. The five-minute poll is skipped while Temple
is hidden or the screen is locked, and never counts as a miss.

What the CLI says instead of figures is shown as said. "Claude Code is not
signed in on this Mac. Run claude auth login in a terminal." (and the same for
Codex with codex login) keeps polling, so a sign-in appears by itself. An API
key, or a provider other than Anthropic or OpenAI (Bedrock, Vertex, a
gateway), has no plan limits, and the card says so, with the way back to the
plan for an API key ("Claude Code uses an API key on this Mac, so there are no
plan limits to show. To use your plan, remove the key and run claude auth login.");
a pay-as-you-go Codex provider says so. Each clears the figures,
which belonged to another sign-in. A setup-token (`claude setup-token`, in
`CLAUDE_CODE_OAUTH_TOKEN`) cannot read usage, so Temple asks the model for
one token and reads the subscription's windows from the reply's headers;
that is a small model request, so the five-minute poll sends one at most
every 15 minutes (a click or coming back to Temple reads at once).

When a CLI can't be asked (none detected yet or at all, too old, timed out),
Claude falls back to the read described below and Codex to the latest
rate-limit snapshot in its rollout logs, as fresh as the last Codex turn
("As of the last Codex turn, …"). Neither falls back to a sign-in other than
the one the CLI reported, and what Codex said about its sign-in stands until
it says otherwise. Claude waits for the first detection of its CLI rather
than fall back at launch. These messages appear in the card, opened from the
footer's numbers; with no numbers at all the footer stays empty, as before. A live Codex reading is kept
through failed reads, with "Couldn't refresh" after three. A demo
(`make demo`) asks only a `claude` or `codex` its own settings name.

The endpoint is undocumented, so every reader treats any surprise as absence —
no login, no subscription, or a changed API means the meter simply doesn't
render, never an error.

The fallback read (ADR-035) is live only while Temple can read the Claude
Code sign-in and the sign-in is accepted. The Keychain is read in-process, and an
unattended poll never raises the macOS Keychain prompt: an item Temple has
not been allowed to read fails closed and the card says "Temple needs
permission to read the Claude Code sign-in. Refresh to allow." — the refresh
control is the one place the prompt may appear, and "Always Allow" there
makes every later poll silent. A token the endpoint refuses shows "Sign-in
rejected. Run claude auth login."; three polls that failed for any other
reason show "Couldn't refresh". All three keep the last figures and when they
were read, and none of them changes the footer: it shows numbers or nothing,
never a warning. What the meter did is written, one timestamped line per
lookup and per fetch, to `~/Library/Application Support/Temple/logs/usage.log`
(size-capped; never the token or the Keychain account) and to the unified log
(`com.sriramb.temple.core`, category `usage`) — including every skipped
poll and every dropped click, so "it does nothing when I click" is
explicable from the file. The file is the one to hand over when the meter
goes quiet. View → Refresh Usage runs the same interactive refresh as the
card's control, for a meter that has never shown a number and so has no
footer to click.

**Gemini**, for a Google AI plan used through Antigravity: Temple asks
`agy usage --json` (agy 1.5.22 or later; the agy Settings detects, or its
Command), which reads the quota without starting a conversation or spending
any. agy reads its own sign-in, so Temple never touches agy's Keychain item
and no prompt appears. The footer shows a third number under the Antigravity
badge, the most constrained window; the card's **Antigravity** section shows
the five-hour and weekly windows under **Gemini models**, and Antigravity's
Claude and GPT models under their own heading once they have been used. It is read with the others and
does not hold them up. If agy can't read its sign-in the card says
"Antigravity is signed out. Start an Antigravity session to sign in. Read 2
hours ago." and keeps the last figures; a Google Workspace sign-in, which has no five-hour or
weekly windows, an agy without `usage`, or no agy at all shows no Gemini
meter. Those answers repeat, so polls slow to every 30 minutes after one
(a timeout does not slow them); a click on the meter always asks, and so
does a newly chosen agy. An agy that tries to open a browser sign-in is
stopped before a browser opens. A demo (`make demo`) reads Gemini only from
an agy its own settings name (Settings, Antigravity, Command).

## Menu bar

The native menu bar mirrors Temple's commands instead of WindowGroup's
defaults: **File** carries the session lifecycle (New Claude Code Session, New Claude
Code Session in Project…, each with its other-agent variant named the same
way, Reopen Closed Tab, Close Tab) in place of
New Window, each new-session item beside its `⌥` other-agent variant; **Edit** replaces the system Find submenu with Find in Terminal
(`⌘F`, retitled Find in History on the History tab and Find in Board on the Board, disabled elsewhere), Find Next and Find
Previous (disabled when no terminal is showing); **View** owns Toggle Sidebar
at `⌘B` plus the palette, Session History, Refresh History (`⌘R`, on the
History tab; Check for Claude Code, Codex, and Antigravity Again on Settings; plain Refresh, disabled, elsewhere), Archived Sessions, home, and shortcuts card; a **Project** menu mirrors the switcher and project
cycling; **Window** carries Show Previous / Next Tab; **Settings…** and **Manage Hosts…** sit in the app menu. Menu items call the same actions
as the shortcuts below — the in-app key monitor remains the keyboard's source
of truth.

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| **⌘T** | New empty session in the current project with the default agent. |
| **⌥⌘T** | The same with the second agent from Settings (with no project open, the `⌥⌘N` picker). |
| **⌘W** | Close the current tab; asks first only when its agent is running. On a host, an idle agent is stopped and a working one asks Detach, Stop or Cancel. |
| **⌘⇧T** | Reopen the last closed tab (user-initiated closes only). |
| **⌘N** | New session in a project you pick (default agent); `⌥⌘N` uses the second agent. |
| **⌘⇧H** | Show the launcher/home page; existing tabs stay open. |
| **⌘⇧[ / ⌘⇧]** | Previous / next tab in the strip, wrapping. |
| **⌘1–8 / ⌘9** | Switch to session tab *N* in the active project / to its last session tab (History, Settings and the Board are not numbered). |
| **⌃⇥ / ⌃⇧⇥** | Tab switcher: last visited tab (hold ⌃ to walk the MRU list, ⇧ reverses mid-walk, release to land). |
| **⌥⌘[ / ⌥⌘]** | Previous / next project; returns to the session last used there. |
| **⌘Q** | Quit, draining every agent first; closing the window does the same. Asks first if an agent is mid-task. Agents on a host keep running. |
| **⌘P** | Project switcher (hold ⌘, tap P to walk, release to land). |
| **⌘F** | Find in the active terminal (bar over the top-right corner); on the History tab or Board, its search. |
| **⌘G / ⌘⇧G** | Next / previous match while the find bar is open. |
| **⌘K / ⌘⇧P** | Command palette (`⌘⇧P` as in Cursor and VS Code): open sessions in the order you last visited them when empty; ranked search over everything when typed. |
| **⌘⇧B** | The Board. Opens or focuses it; pressed on it, stays. |
| **Arrows / ↩ / Space / ⌘⌫** | On the Board: move between cards / open the card, or edit a draft / preview it / move it to Done. |
| **⌘Y** | History tab: every session on disk, by day. Opens or focuses it; pressed on it, stays. |
| **⌘R / ⌘I / ⌘A** | On the History tab: refresh the snapshot / import the selection / select every row in view (from the list; in the search field ⌘A selects its text). |
| **⌘⌫** | On the History tab: archive the selection, when every selected row can be (from the list; in the search field it deletes text). |
| **⌘⇧Y** | Archived sessions, in History: the History tab in its Archived scope; pressed there, stays. |
| **⌘/** | Open the Keyboard Shortcuts reference overlay: two columns, grouped New sessions, Tabs, On the Board and App on the left, Navigation, Terminal and On the History tab on the right. |
| **⌘B** | Toggle the sidebar. |
| **⌘,** | Open Settings as a tab. |
| **Esc** | Dismiss the palette or shortcuts overlay from anywhere; close the find bar from its field; cancel busy-close confirmation. On the History tab: clear the search, then the "Archived just now" chip, then the selection, then go back. |

## Command line

`temple` works with the open projects and sessions from any terminal, and
reads History for everything else ([ADR-034](./DECISIONS.md#adr-034--a-temple-command-line-for-the-sessions-you-have-open)).
It ships inside the app at `Temple.app/Contents/Helpers/temple`.

```
temple projects ls | get <dir>
temple sessions ls [--project DIR] [--cli NAME] | search <term> | get <id> [--host NAME]
temple sessions new [dir] [--cli NAME] [--host NAME] [--prompt TEXT | --prompt-file PATH] [--name TEXT] [--background]
temple sessions open <id> [--force] [--host NAME] | close <id> [--force] [--host NAME]
temple sessions send <id> [MESSAGE | --file PATH] | wait <id>... [--timeout SECONDS] | read <id> [--limit N] [--screen]
temple history ls [--project DIR] [--cli NAME] | search <term> | get <id> [--host NAME]
temple skill
temple --version
```

**`temple skill`** (or `temple --skill`) prints how an agent should use this
command, for the version installed: have an agent run it, or keep it as a skill
with `temple skill > ~/.claude/skills/temple/SKILL.md`.

**For agents, too** ([ADR-061](./DECISIONS.md#adr-061--agents-drive-temple-sessions-new-with-a-prompt-send-wait-read)).
Any agent, or a script, can start a session of any agent, give it work,
wait for it, read what it said and reply, on this Mac or on a host, the
same way for Claude Code, Codex and Antigravity:

```
h=$(temple sessions new ~/repo --cli codex --prompt "Fix the failing test" --background --json | jq -r .handle)
r=$(temple sessions wait "$h" --timeout 1800 --json)    # exit 3: still working at the timeout
case $(jq -r .reason <<<"$r") in
  stopped) jq -r '.messages[].text' <<<"$r"              # its reply
           temple sessions send "$h" "Now run the whole suite" ;;
  blocked) temple sessions read "$h" --screen ;;          # it asks a person something: tell one
  *)       echo "ended: $(jq -r .reason <<<"$r")" ;;      # timeout, failed, exited or closed
esac
```

- **A handle names the tab** from the moment `new` answers (`t-` and the
  tab's id), before Codex or Antigravity has written a session id, on this
  Mac or a host (no `--host` needed). Every verb that takes an id takes a
  handle. It lasts while the tab is open: after the tab closes, or Temple
  restarts, use the session's id and `--host`.
- **`new --prompt`** puts the first message on the agent's own command line
  when it starts the session (also on a host), once: a restart resumes
  without it. `--prompt-file` reads it from a file; at most 16 KiB.
  `--name` names the session; `--background` leaves the window where it
  is. With `--host` the folder is the host's, unchecked here; a launch
  that can't hand its agent the prompt fails rather than start it idle.
  Two new Codex sessions in one folder start at least eleven seconds
  apart, so each gets its id.
- **`send`** types the message into the session's terminal and presses
  Return: the agent does with it what it does with yours (Claude and Codex
  take it into a running turn, Antigravity queues it). Control characters
  are removed. It refuses, with a `reason`, when the agent is asking you
  something (`blocked`), has exited, was never launched, a host tab is not
  connected, or the session has a transcript Temple can't read now
  (`transcript_unavailable`: it could not tell the answer from earlier
  turns). It asks again just before Return: an agent that began asking
  something meanwhile gets no Return (the message stays pasted, and the
  refusal says so).
- **`wait`** returns once the turn that answers the last message sent (or
  `new`'s prompt) has ended, with that turn's replies: the message must be
  in the transcript first, found by its text, so an earlier turn never
  answers it. Two messages sent close together are answered by the turn
  after the second, whether the agent records them apart (Claude, Codex)
  or as one (Antigravity). It reads the agent's transcript, on this Mac every half second and
  on a host every three seconds, each session on its own, so a slow host
  never holds up another session's answer or the timeout. It also returns
  when the agent asks for something (`blocked`; a sign-in only once it
  has stood four seconds, since Antigravity reports one for the moment it
  takes to sign itself in at launch) or reports an error after the message
  (`failed`), both this Mac only, exits, or its tab is closed or moves to
  another session (an agent that exits normally closes its tab: `closed`); with several
  sessions, when the first does, and `session` says which. Every reason
  but a timeout exits 0: read `reason`. `--timeout` ends it with exit
  status 3, every session's `activity` and no messages. One session given one message
  at a time is what it answers reliably: a person typing into the same
  session meanwhile makes the last message theirs.
- **`read`** prints the last messages, yours and the agent's (default 20),
  and with `--screen` what its terminal shows now. A message longer than
  64 KiB ends with "…"; an answer over 256 KiB leaves the oldest out and
  says `truncated`. A transcript that exists and can't be read now is
  refused (`transcript_unavailable`), or with `--screen` gives the screen,
  no messages and `truncated`.
- **`ls` and `get` say `activity`**: `working`, `stopped`, `blocked` or
  `exited`, by the agent's own reports, a message sent from here that has
  no answer yet, then the transcript's last turn (a turn the agent began
  by itself, such as Claude's after a background task ends, is
  `working`); left out when none says. An error reported after the last
  message is `stopped`. `close` refuses by the same facts, and on a host
  refuses a session that was given work and that it can't show, by a read
  made now, is at rest (`--force` then leaves it running there and closes
  the tab).
- **Not yet:** interrupting a turn (Esc), choosing between queueing and
  steering, and seeing `blocked` on a host (tmux drops the agents' reports;
  `read --screen` shows the question). A folder an agent has never trusted
  stops a new session at the agent's trust question: `wait` says
  `blocked`, and nothing in Temple answers it.

`temple --version` (or `temple version`) prints the version of the Temple.app
it ships in, the same number About shows.

- **`projects` and `sessions` are what has a tab**, as the running app shows
  it: state (whether its process has launched, is running or has exited:
  restored, running or exited), and `*` for the one on screen. They ask the app over
  a socket in the state directory, and say "Temple isn't running" when it is
  not.
- **`history` is the History tab's All scope**, read by the same code: every
  session on disk, Temple's or not, with its status (in-temple, archived,
  outside). It reads the stores and the database itself, so it works with
  Temple closed.
- **`sessions new` is the only command that starts a session**, in the given
  folder (default: the current one) with `--cli` or the default from Settings.
  A new Codex or Antigravity session has no id (`pending`) until the agent
  writes one; its handle names it meanwhile.
- **`sessions open` is the app's Open**: it focuses the tab, or resumes the
  session in one. Any id History lists works; a session outside Temple joins as
  opened, an archived one is restored. One that cannot resume is refused with
  the reason. A successful open prints the session's name and its state as
  it is now. It waits up to five seconds for a host to decide the open, and up
  to about two seconds after for the tab's state and its transcript check. One
  that is already running (or couldn't be checked) is refused
  (`already_running`), with where; one whose host has not answered in time is
  refused (`opening`), with the tab still opening in Temple. `--force` skips
  that check for that open.
- **`sessions get --json` and `sessions open --json` use the same fields.**
  They report what Temple knows or the agent itself said, never Temple's
  reading of it. `state` is whether the session's process has launched, is
  running or has exited (`restored`, `running`, `exited`); `activity` is
  what the agent is doing by its own reports and transcript (above), never
  the sidebar's reading of its title.
  `exit_status` is the status an exited process on this Mac reported.
  `last_notification` is the agent's last desktop notification since the
  tab launched, as it sent it: `{"title", "body", "at"}`, whether or not
  the tab was on screen (a terminal bell is not one). It is kept in memory
  only.
  `program_status` is what the agent last reported about itself (OSC 7501)
  since the tab launched, as it sent it: `{"state", "kind", "progress",
  "app", "title", "message", "at"}`, each left out when the agent didn't
  send it; `state` and `at` (when Temple received the report) are always
  there. `state` is `idle`, `working`, `done`, `blocked` or `error`;
  `kind` says what a blocked agent needs (`permission`, `question`,
  `auth`); `message` and `title` are the agent's text. Left out when the
  agent has reported nothing, or cleared its report; kept in memory only.
  `last_message_at` is the time of the transcript's last message, as the
  agent recorded it (Claude: its last `user` or `assistant` record; Codex:
  its last message item). It is left out when that record has no time that
  parses, and for Antigravity.
  `transcript` is the path of a transcript Temple has just verified as this
  session's, and is left out when that check fails or does not finish in
  time. Unavailable fields are omitted, including on remote hosts.
- **The socket also answers `sessions.focused`, with no `temple` verb**, for
  a helper on this Mac (abra's dictation): the session whose terminal has
  the keyboard, with the transcript Temple has verified for it (sessions on
  this Mac only), and with `screen: true` the non-blank lines the terminal
  shows. While a field, a sheet or an overlay has the keyboard, or Temple is
  in the background, it answers that no session has it. It takes no id or
  host ([ADR-034](./DECISIONS.md#adr-034--a-temple-command-line-for-the-sessions-you-have-open), amended 2026-12-14).
- **`sessions close` is `⌘W`**: it refuses while the agent is working
  (`reason` `working`) unless given `--force`.
- **An id names this Mac's session**: `get`, `open` and `close` act on this
  Mac's session with that id; `--host NAME` names a session on another
  machine (an id copied between machines is a session on each). Tables add a
  HOST column when a row is on a host, and `--json` always says `host` (`""`
  for this Mac).
- `new` and `open` start Temple when no Temple is running (only the app the
  command ships in) and bring it forward. A Temple that runs but does not
  answer, such as an older version, is reported rather than started twice.
- Every verb takes `--json`; its keys and enum values are snake_case
  (`resume_command`, `updated_at`, `"status": "in_temple"`, which the table
  writes in-temple). With `--json` a refusal is JSON on standard output too:
  `{"error": {"code", "message", "reason"}}`, `reason` (left out when no
  other applies, such as a tab that moved to another session) one of
  `not_runnable`, `blocked`, `exited`, `not_launched`, `not_connected`,
  `too_long`, `working`, `already_running`, `opening`, `transcript_unavailable`, `quitting` or
  `outcome_unknown` (Temple may have acted, and its answer was lost; a
  Temple that speaks another protocol says so instead, having done
  nothing). A usage error is text on standard error, with or without
  `--json`. Exit status is 0 on success, 1 when the command failed or
  Temple refused, 2 for a usage error, 3 when `wait` timed out.

## Security

What Temple does, and never does, with the machines you reach over ssh
([ADR-036](./DECISIONS.md#adr-036--sessions-on-another-machine-through-the-users-own-ssh)).

- **No credentials.** Temple runs your own `ssh`, found on your login
  shell's PATH; keys, agents, passphrases, second factors and jump hosts are
  ssh's business. A host added in Temple is a name, an address and
  optionally a user, a port, an identity file's path and a jump host, passed
  to ssh as `-o` options. Temple never passes a password, `-i`,
  `StrictHostKeyChecking`, `UserKnownHostsFile` or `IdentitiesOnly`, never
  writes `~/.ssh/config` or `known_hosts`, and keeps nothing secret in its
  settings, databases or logs.
- **ssh asks only where you can see it**: in the Test connection sheet and in
  a session's tab. Every background question to a host is non-interactive and
  rides a connection one of those opened. When ssh says a host's key has
  changed, Temple says so and stops; it never changes `known_hosts`.
- **Only the hosts you chose.** Temple talks to a host only while it is in
  use in Settings, and only for something you did or for a session that
  names that host. Disabling or removing a host stops every query to it at
  once. Temple never ends an ssh connection it shares with you
  (`ssh -O exit`); a connection it opened ends on its own ten minutes after
  its last use.
- **What Temple leaves on a host**: `~/.temple/launch/` (private to your
  account, checked before every use) and its own tmux server's socket
  (`tmux -L temple`). Every command is a fixed script with its values passed
  as arguments, never spliced into shell text. Temple stops only sessions it
  started, only when you close or stop one, and never your own tmux server.
- **Arguments travel.** Settings' Claude and Codex arguments apply on hosts,
  so `--dangerously-skip-permissions` runs there as it does here.

## Platform & packaging

Temple is a native Swift/AppKit/SwiftUI macOS app with a Metal-backed embedded
libghostty surface. It ships as a Developer ID-signed `.app`; `make install`
provides the local installation path. The bundle identifier is
`com.sriramb.temple`.

The app adopts the login-shell `PATH` so GUI-launched sessions can find the
agent CLIs, raises its file-descriptor limit for large session stores, and uses a
Temple-owned terminal configuration. Its single main window uses a native
unified toolbar, a standard macOS split view with Temple's own sidebar toggle,
and System / Light / Dark appearance.

**Microphone** ([ADR-063](./DECISIONS.md#adr-063--programs-in-a-tab-can-ask-for-the-microphone)).
A program in a tab on this Mac, such as Claude Code in voice mode, can use the
microphone. macOS asks once, in Temple's name, the first time one tries;
Temple itself never records. The answer can be changed in System Settings ▸
Privacy & Security ▸ Microphone. An agent on a host can't reach this Mac's
microphone.

## Roadmap / TODO

| Area | Planned work |
|---|---|
| Distribution | Notarized `.dmg` releases; auto-update; additional menu-bar and Dock integration. |
| Activity | Strengthen the 15-second settle-timer heuristic for agents that don't report their own state (OSC 7501 replaced it for those that do); say why a tab wants you (a blocked agent's kind); subagent records; per-session and per-project mute; Do Not Disturb; Dock and sidebar badge counts. |
| Sidebar & discovery | Project pinning; agent, time-range, and active-only filters; richer project/agent/content search; configurable scan roots and excluded paths; rich metadata such as message count, model, and git branch in the sidebar. A History tab over every session on disk shipped as `⌘Y`; a preview on Space is reserved there. |
| Session management | Delete; duplicate/fork; grouping by git repository. Archive, rename, pin/unpin, color marks, and context menus are already shipped. |
| Session lineage | Follow a Temple session that Claude continues under a new id (`←` / `/bg` writes `continued-in` into the old transcript) and hand its row and tab to the child; open live background sessions with `claude attach`; optionally show subagents under their parent. Each becomes Temple's through the same `join`, with lineage kept apart from how it joined (ADR-023); on-disk hooks in [SESSION-FORMATS](./SESSION-FORMATS.md). |
| Terminal & tabs | Split panes; copy mode; terminal cursor controls; tab-bar overflow handling. `⌘⇧T` reopen-closed-tab shipped. |
| Windowing | Multi-window support. |
| Agents | Following an Antigravity tab on a host across `/clear` (this Mac's tabs follow, ADR-050); more adapters such as Gemini CLI and aider; surface agent-specific capabilities such as models and permission modes. |
| Proxied backends | Opt-in launch through a local [CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) endpoint, so a session can run on a pooled or non-Anthropic backend (`claude --model gpt-5.6-sol`) without touching the direct-login path. Per-session and per-project, never a global default: Claude takes `ANTHROPIC_BASE_URL` / `ANTHROPIC_AUTH_TOKEN` in `TerminalCommand.env`, Codex ignores `OPENAI_BASE_URL` and needs `-c model_providers.…` flags instead. Endpoint URL is a settings key; the token is not, and belongs in the Keychain or an env lookup rather than `UserDefaults`. Model list comes from the endpoint's `/v1/models`, and a proxied session wants a visible mark in the tab and sidebar, because API-key auth makes Claude Code ignore the claude.ai login and disable its connectors. |
| Platforms | Linux build with a GTK libghostty host. |
