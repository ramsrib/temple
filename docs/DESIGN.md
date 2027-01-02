# Design guide

How Temple looks and behaves. Read it before building or changing a page, and add
to it when the owner says how something should look, so that he says it once.
A rule that code can check is also a test (`DesignRulesTests`).

## House rules

What the owner has asked for, across the app.

**Scroll bars**
- Only the terminal shows one: its history is long and he drags it. Everywhere
  else he scrolls with the mouse or trackpad, so a bar is only a line over the
  content. Every `ScrollView` takes `.scrollIndicators(.never)`.
- Something cut off at the edge says there is more. Don't add an arrow or a fade.

**Space and grouping**
- A group is a block: one surface, with space around it. The space between two
  groups is clearly more than any space inside one (on the Board, 22 pt between
  projects, 8 pt between cards). A line or a small heading alone is not enough.
- A group's name is the top of its block, not a row above it.
- A division shown in a header goes on through the content under it, at the same
  place, as a thin line between its parts.
- Names that belong to every block below (the Board's columns, grouped by project) stand
  on the page itself, with no surface. A surface is for one block; in the blocks' own
  colour such a header looks like a piece of the first one, cut off.
- A block is round at every corner in every state, also folded and scrolled.
- Start with things grouped by project. A view of everything together is what you
  switch to.
- The page is a rounded panel, apart from the sidebar and the window's edges.

**Headings and counts**
- A heading over a list or column is in capitals, spaced out, as the sidebar's
  projects are. A heading must look different from what is under it.
- A count is smaller and quieter than the name beside it, never the same size.
  The sidebar's project headings have none.

**Colour**
- Only what the app already has: `Palette`'s neutral surfaces. No colour per
  project, no tinted panels. Colour means an agent, its status, or a mark a person
  gave a session.

**Buttons and words**
- One place for each action. Before adding a button, look for one already in the
  window: a New Session button on the Board repeated the tab strip's **+**.
- An action on one group is on that group, not in the page's header.
- Two controls that look the same do the same thing.
- Everything in a box can be done from the keyboard: Tab to a control, arrows to change it,
  Return to press it, Esc back to the text. The outline on it is the only outline.
- No shortcut is a letter alone, on any page: it gets pressed by accident. Use a ⌘ chord.
- Choosing something never moves what is around it: a time that is too long gets shorter,
  it doesn't take a line of its own.
- A line between columns goes the whole way down, through a project's bar too.
- A box for a message has room for three lines before a word is typed, and keeps its size
  until a fourth: nobody writes a prompt in one line.
- An action is attached cleanly to what it acts on (**+** beside the project name in
  grouped view, or in the column heading in Combined view), never jumping with card drags
  or buried inside a menu named for something else.
- A control the owner has to find by accident is missing: keep it faintly in sight, not
  only under the pointer.
- A card holds content, so it has room: 14 pt text, up to four lines (a draft six), 13 to
  14 pt around it. The room is for what helps (what the agent last said, the branch),
  never empty; a time alone says little. It is not a row with a border.
- What is hidden stays out of sight: in a list in a panel, never a strip on the page.
- What acts on the whole page (Add Column, Display) is in its top bar, always in sight.
- A column is never narrower than 340 pt. More columns than fit scroll sideways; text is
  never squeezed to two or three words a line to fit them in.
- On a selected card the words come first. The card is a step lighter (in light, lifted by
  a soft shadow) with an edge a little stronger than its neighbours'. No ring: a bright
  outline is read before the title. No grey wash either: that dulls the words.
- In dark, depth is dark: columns are darker than the page and cards lighter than the
  columns, as in light. Layers of grey a shade apart read as one flat grey.
- In dark, no part of a page has the sidebar's gray: it looks like a hole in the page. What
  is read (a card) is the lightest gray at rest; a bar that only names a group is quieter.
- One thing is highlighted at a time. While a card is dragged that is the space it would
  land in; its column's name stays as it is.
- The pointer makes a control stronger, never different: no words that come and go, and
  only when it is on the control itself.
- A button says what happens (Draft, Send), not what the app makes (Add Card).
- An icon must be known without its tooltip: the bookmark for "save for later" was not.
- Several outcomes of one thing are one button with a menu, not a row of buttons. The menu
  chooses; only the button acts.
- A panel opens from one place (the calendar from the clock), whichever way it is asked for.
- Cancel is in the top corner, away from the controls that do something.
- Content in a panel has its own rounded frame on the panel's darker surround, as the page
  has in the window; text never floats on the bare panel.
- What has not been sent has no session: opening a draft edits it, never a terminal.
- Text the owner types is never lost: `Esc` keeps it as a draft, and × has an Undo.
- Text the owner types is never submitted by Return alone: Return is a new line, `⌘↩`
  submits.
- Panels are drawn like the usage card (13 pt text, hairlines between groups, neutral
  fills), never with the system's calendar, stepper or bezelled fields.
- How a page is laid out is one **Display** panel that stays open while it is used.
- Starting work on a page leaves you on that page.
- What a button opens appears where the button was.
- In a small box, common actions are icons with tooltips, in one row; the one Return
  does is filled. Don't repeat what the surroundings already say (the project's name
  inside its own block).
- A text box for a prompt has a way to a large one.
- Strengthen a visual cue before adding words to explain it.
- As few words as will do, everywhere: a hint is one word ("Name", "Message"), a tooltip
  names the thing and its key. Only an error explains.
- A field's hint and its caret start at the left. Never a centred field: the caret blinks
  in the middle of the hint.
- Content never pops up because the pointer stopped on it: a preview is asked for (Space),
  and scrolling or a click closes it. It has nothing to press. A click selects; a double-click
  opens.
- Only gestures people know from other Mac apps, never an invented modifier key.

**Quiet**
- No warnings in the sidebar. What he can't fix goes to a log file.
- Hiding something keeps it one click away, with its name and count in sight.
- "Compact" and "modern" mean clearer and smoother, not smaller.

## Core Principles

1. **Monochrome chrome; colour carries meaning.**
   The app chrome is neutral near-black, white, and graphite (`Palette.accent`,
   zero system blue). Colour appears only for semantic signals (agent marks,
   activity dots, warnings/blockers, and user-chosen session colour marks).
2. **Correct figure-ground polarity in both light and dark.**
   Active surfaces lift *forward* toward the content plane; inactive chrome
   recedes into a slightly quieter trough. Never darken an active light-mode
   surface below its inactive neighbours (that reads as recessed/disabled and
   lowers contrast behind dark text).
3. **Calm hierarchy: one focal winner per surface.**
   Never let a secondary indicator (a filled "current" folder, a heavy border,
   a bottom bar, or a bright pastel stroke) shout louder than the active text
   or selected destination.
4. **Native macOS 26/27 craftsmanship.**
   Use Apple `.continuous` squircle corners everywhere, concentric nested radii
   (`R_inner = R_outer - inset`), native Liquid Glass (`.glassEffect`) for
   system-style HUDs on macOS 26+, and zero artificial backdrop dimming on
   keyboard overlays.
5. **Measure before assuming.**
   Check every visual change in **both** light and dark appearances via
   `TEMPLE_SNAPSHOT_DIR` + `TEMPLE_SNAPSHOT_APPEARANCE=light|dark`, and respect
   `AGENTS.md`'s detail-pane layout invariant (never add `.fixedSize`,
   `.allowsHitTesting`, `layoutPriority`, `List`, or `Form` directly inside
   detail-pane root views).

---

## Tokens (`Sources/TempleUI/Views/Theme.swift`)

### Corner Radius Scale (`Radius`, all `.continuous`)

| Token | Value | Used for |
|---|---|---|
| `Radius.panel` | `16 pt` | Floating panels (`⌘K`, `⌘N`, `⌃⇥`, `⌘/`) and popovers |
| `Radius.card` | `12 pt` | Settings cards, Home banners, floating find/toast bars, active tab top corners |
| `Radius.control` | `8 pt` | Buttons, inputs, segmented tracks, drag badges |
| `Radius.row` | `7 pt` | Sidebar/list rows, hover pills, popover rows |
| `⌘P` HUD pill | `36 pt` outer / `20 pt` inner | Native macOS `⌘⇥`-style Liquid Glass capsule (`36 - 18 ≈ 18–20 pt` concentric) |

Rule: **Never** write bare `RoundedRectangle(cornerRadius: N)` without
`style: .continuous`, and always reach for `Radius.*` before inventing a new
number.

### Surfaces & Polarity (`Palette`)

| Token | Light | Dark | Role |
|---|---|---|---|
| `tabStripBackground` | `#F1F1F2` | `#101012` | Muted titlebar trough behind inactive tabs (only when tabs are open; Home stays clean) |
| `activeTabSurface` | `#FFFFFF` | `#1C1C1F` | Active tab fill, matching Ghostty's Adwaita Light / Adwaita Dark terminal backgrounds |
| `floatingSurface` | `.windowBackgroundColor` | `white 0.165` | Opaque floating panels (`⌘K`, `⌘N`, `⌃⇥`, `⌘/`) lifted one step above the dark page |
| `selectionFill` | `black 8.5%` | `white 13%` | Selected rows in sidebar, `⌘K`, `⌘N`, `⌃⇥`, History |
| `hoverFill` | `black 3%` | `white 4.5%` | Hover tint, clearly quieter than `selectionFill` |
| `hairline` | `black 11%` | `white 13%` | 1 pt dividers and card edges |
| `tabStripHairline` | `#DBDBDE` (opaque) | `#333336` (opaque) | 1 pt titlebar bottom divider (opaque so overlapping concave flares never double-brighten) |
| `activeTabStroke` | `#B8B8C0` (opaque) | `#505058` (opaque) | Crisper opaque 1 pt open-bottom outline on `AttachedTabShape` with a subtle upward lift shadow so the active tab stands out even when flanked by coloured tabs |
| `quietText` | `.secondary @ 80%` | `.secondary @ 80%` | Small metadata (10.5–12 pt ages, key hints, panel footers) where `.tertiary` fails contrast |

### Curated Session Colour Marks (`TabColorMark`)

Raw macOS `.system*` colours were replaced with curated adaptive light/dark sRGB
swatches (persisted `rawValue`s unchanged: `red`, `orange`, `yellow`, `green`,
`blue`, `purple`, `pink`):

- **Why:** `.systemRed` and `.systemPink` looked nearly identical in the palette
  picker and washes, `.systemYellow` vanished on white and turned neon in the
  sidebar, and raw `.systemPurple` shouted in light mode.
- **How they render:** `Palette.markWash` resolves each dynamic swatch in the
  active drawing appearance before applying alpha (`selected: 14% / 22%`,
  `hovering: 9% / 14%`, `resting: 5.5% / 9%`).
- **Rule:** Coloured active tabs use the **same quiet neutral `Palette.activeTabStroke`**
  (blending into `Palette.tabStripHairline` at the foot tips) as uncoloured tabs — never a saturated coloured stroke.

---

## Surface-by-Surface Decisions

### 1. Titlebar Tab Strip (`TabBarView.swift`, `MainContentView.swift`)
- **Full-height, zero-gap tabs** (no vertical gap above the tab, no horizontal
  gap between tabs).
- **Muted trough + bright active tab:** `MainContentView` paints
  `Palette.tabStripBackground` and a `1 pt` `Palette.tabStripHairline` inside the top
  titlebar safe area behind the titlebar accessory when tabs are open. Child
  pages with their own background (e.g. `HistoryTabView`) must use
  `ignoresSafeAreaEdges: []` so they never paint over the titlebar trough.
- **Attached Chrome/Safari silhouette (`AttachedTabShape`):** `12 pt` rounded
  top corners + `6 pt` smooth quadratic-Bézier concave outward-flaring bottom
  feet on the active tab (`zIndex: 1`, overlapping adjacent inactive chips so
  no dark crevices appear beside coloured neighbours, with `6 pt` horizontal
  padding on `TabStripChipsRow` so the first and last tabs never clip), with an
  open-bottom `1 pt` `Palette.activeTabStroke` + subtle upward lift shadow that
  joins the titlebar divider tangentially on both flanks. Coloured active tabs
  carry a top-to-bottom linear fade (`Palette.activeTabTopWash`: `12%` light /
  `20%` dark → `0%` at `75%` height) over opaque `activeTabSurface` and a
  `.semibold` title so they retain their colour mark while staying noticeably
  brighter than surrounding coloured inactive tabs and merging seamlessly into
  the terminal below. Inactive chips abut with `0 pt` layout gap and
  draw the `1 pt × 16 pt` boundary tick as a leading `.overlay` so adjacent
  coloured inactive tabs never show a `1 pt` trough slit.
- **Dragged tab:** lifts into a 4-corner `Radius.card` card with shadow; all
  state layers stay in the view tree toggled by `.opacity` (never `if`-branch
  swaps, which caused ghost cross-fades on drop).

### 2. Project Switcher (`⌘P`, `ProjectSwitcherHUD.swift`)
- **Native macOS 26+ Liquid Glass:** `.hudGlassChrome(cornerRadius: 36)` uses
  `.glassEffect(.regular.tint(...), in: shape)` on macOS 26+ — light mode has
  `white 84%` over the glass, so that what is under it (a diff's red and green)
  leaves only a hint and never the names' contrast (owner, 2026-12-28), while dark
  mode applies a smoked
  charcoal tint (`#1A1A1D @ 72%`) plus a `white 16%` specular rim so dense
  bright terminal text behind the HUD never muddies project names or counts.
  Falls back to an active `NSVisualEffectView(.hudWindow, .withinWindow)` on
  macOS 14–15.
- **Symmetrical pill geometry:** `22 pt` equal top and bottom padding, `18 pt`
  horizontal padding, `132 pt` compact tiles. The `"Release ⌘ to switch"` hint
  sits at `10.5 pt` (`Palette.quietText`) overlaid inside the existing bottom
  margin so the tile row stays dead-centre vertically like macOS `⌘⇥`.
- **Focus plate & folder hierarchy:** over bright light Liquid Glass, a white
  card disappears (white-on-white); the focused tile uses a translucent contrast
  plate (`black 8.5%` + `11%` border in light; `white 17%` + `24%` border in
  dark) with `20 pt` concentric corners. Unselected tile ink is lifted for
  glass legibility (`white 80%` names, `white 58%` counts, `white 68%` outline
  folders in dark mode; `black 80%`, `62%` and `62%` in light), and the *current* project's filled folder dims to
  `48%` light / `54%` dark when another tile is selected so it stays legible
  without stealing focus from the destination.

### 3. Floating Panels (`⌘K`, `⌘N`, `⌃⇥`, `⌘/`, `RootView.swift`)
- **Zero backdrop dimming:** no scrim over the window and no opacity fade on the
  tab bar. Clicking outside any overlay dismisses it (and `TitlebarTabStrip`'s
  `hitTest` routes tab-strip clicks to the backdrop while `panelPresented` is
  true).
- **Adaptive vertical placement (`PaneLayout.overlayTopInset`):** search/list
  panels (`⌘K`, `⌘N`, `⌃⇥`) anchor their top edge so results never bounce while
  filtering — Spotlight-high (`15%`) on laptop windows (`<= 960 pt`) and
  smoothly centred on tall external displays (`>= 1260 pt`). `⌘P` and `⌘/` stay
  vertically centred.
- **Opacity-only transitions:** never apply `.scaleEffect` entrance animations
  to overlays wrapping an `NSScrollView` inside `NSHostingView` (measured:
  `0.98` scale shifted scroll origin by `+4 pt`, causing a visible first-step
  jerk on `⌃⇥`).

### 4. Home (`LauncherView.swift`, `TempleMark.swift`) & Manage Hosts
- **`TempleMark`** fits its `336 × 330` gate tightly with zero dead margins so
  the masthead sits flush with `START` and level with `"Temple"`.
- **Home footer shortcuts** sit beneath a full-width `1 pt` hairline divider,
  distributed edge-to-edge with subtle bordered keycaps (`surfaceFill` +
  `hairline`).
- **Home PATH warnings** deduplicate redundant per-agent `"isn't on PATH"` rows
  when `LoginShellEnvironment.problem` already explains the root cause and the
  fallback binaries work, abbreviating home prefixes via
  `ToolchainResolution.displayPath`.
- **Manage Hosts running-session rows** lock status pills and action buttons to
  single lines (`.lineLimit(1).fixedSize()`) and render dividers only between
  rows (`index > 0`).

### 5. Hold ⌘Q Quit HUD (`QuitHUD.swift`) & Sidebar Footer (`SidebarView.swift`)
- **Circular Liquid Glass Quit HUD (`172 × 172 pt`):** uses `.hudGlassChrome(in: Circle())`
  with sculpted monochrome `⌘` and `Q` keycaps (`40 × 40 pt`, `10 pt` continuous
  corners) centered between `"Hold"` and `"to Quit"`, then morphs in place into
  `"Quitting…"` with live drain status (`"Stopping N agents…"` → `"Saving sessions…"`
  / `"Release ⌘Q"`).
- **Single mild monochrome perimeter arc:** rendered in `.overlay` *above*
  `.hudGlassChrome` (`2 pt` rounded stroke, `white @ 62%` dark / `black @ 24%`
  light, zero secondary groove ring, zero colour) so progress stays peripheral
  and text/keycaps remain the clear focus.
- **Footer Settings menu:** native SwiftUI `.popover(arrowEdge: .top)` with
  `.popoverTheme()`, matching the adjacent usage card and titlebar project menu
  rather than a bare AppKit `NSMenu`, with `model.footerMenuPresented` wired into
  `KeyCatcher` so arrows/Return never leak to the sidebar behind it.

---

## Rejected Patterns (Do Not Reintroduce)

- **Darkening the active tab on a white titlebar** (`selectionFill` gray on
  white): inverts figure-ground polarity and dims contrast behind the title.
- **4-sided coloured stroke on active coloured tabs** (`mark.opacity(0.45)`):
  reads as a neon focus ring and clashes with adjacent tabs.
- **2 pt heavy bottom underline bar on tabs:** competes directly with the text
  baseline and distracts while scanning titles.
- **Top margin gap above attached tabs:** feels unanchored compared to zero-gap
  full-height attached tabs with concave bottom flares.
- **Window scrim + separate tab-strip opacity fade on `⌘K`/`⌘N`:** creates an
  unsynchronized two-step flash that breaks Spotlight-like responsiveness.
- **SwiftUI `.ultraThinMaterial` inside nested `NSHostingView` for HUD glass:**
  defaults to behind-window blending and renders flat opaque gray over the
  terminal.
- **White focus card on light Liquid Glass:** vanishes into bright white glass.
- **Solid full-strength black `folder.fill` on the non-selected current tile in
  `⌘P`:** steals visual attention away from the selected destination tile.
- **Coloured or double-ring Quit HUD progress indicators (red ring, groove
  track + arc, or power icon above text):** breaks monochrome discipline and
  pulls attention away from the `⌘Q` prompt; keep one mild monochrome rim arc
  above the circular glass edge.
