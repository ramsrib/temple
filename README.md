# Temple

A free, open-source native macOS app for running and organizing
[Claude Code](https://claude.com/claude-code),
[OpenAI Codex CLI](https://github.com/openai/codex), and Antigravity (`agy`)
sessions across your projects and SSH hosts. Built with SwiftUI and Ghostty's
`libghostty`, every session runs in a real terminal tab, grouped by project,
with live status and instant switching.

![Temple macOS app showing Claude Code, Codex, and Antigravity sessions grouped by project](assets/screenshot.png)

## Install

```sh
brew install --cask ramsrib/tap/temple
```

Or download the latest `Temple-vX.Y.Z-arm64.dmg` from
[Releases](https://github.com/ramsrib/temple/releases) and drag **Temple** to
Applications.

To update:

```sh
brew upgrade --cask temple
```

**Requirements:** macOS 14 or later on Apple Silicon, with at least one of
Claude Code, Codex and Antigravity's CLI (`agy`) installed. Temple finds them
on your PATH, and you can set a different path for each in Settings.

## Features

**Sessions in one place**

- Every session is a tab with a full terminal, the agent's own interface,
  running in the project's folder.
- The sidebar groups sessions by project: open ones first, then recent ones.
- A dot on each open session shows whether its agent is working or waiting
  on you.
- Rename, pin, color or archive a session. Archiving takes one click, and
  `⌘Z` undoes it.

**Getting around**

- `⌃⇥` cycles through the tabs you last visited, and `⌘P` through your
  projects.
- `⌘K` jumps to any session by name. It runs commands too, such as Settings
  or Manage Hosts (start with `>` to list only commands).
- The Board (`⌘⇧B`) shows your sessions as cards in columns you arrange, and
  holds cards for work you haven't started yet.
- History (`⌘Y`) lists every session on your disk by day, including ones you
  ran outside Temple.

**Picking up where you left off**

- Temple reopens the tabs you had open and resumes each session.
- `⌘⇧T` reopens the tab you just closed.
- You can restart an agent in its own tab, to pick up a new login or changed
  agent settings, without losing the conversation.

**Plan usage**

- The bottom of the sidebar shows how much of your Claude, Codex and
  Antigravity (Gemini) plans you have used.

The full list is in [docs/FEATURES.md](docs/FEATURES.md).

## Keyboard shortcuts

| Shortcut | Action |
|---|---|
| `⌘T` | New session in the current project |
| `⌘N` | New session in a project you pick (`⇥` switches agent) |
| `⌘K` | Search sessions and run commands |
| `⌃⇥` | Switch to the tab you last visited (hold `⌃` to keep going) |
| `⌘P` | Switch projects |
| `⌘⇧B` | Board: your sessions as cards in columns |
| `⌘Y` | History: every session on disk, by day |
| `⌘B` | Show or hide the sidebar |
| `⌘/` | Show all keyboard shortcuts |

`⌘T` and `⌘N` start your default agent. Add `⌥` to start your second agent
instead. You choose both in Settings.

## Remote machines over SSH

Temple can run sessions on another machine you reach with `ssh`, a Linux box
or another Mac, in tabs that work like local ones.

- Add a machine under **Manage Hosts…** in the Temple menu. Temple uses your
  own `ssh`, straight from your Mac to that host.
- The agent runs there inside tmux, so it keeps running when the connection
  drops, your Mac sleeps, or you quit Temple. Open the session again to
  return to it.
- Drag a file or image onto the tab, or paste a screenshot, and Temple copies
  it to the host and types its path into your prompt.

The host needs the agent CLI and tmux 3.2 or later. Until you add a host,
nothing about remote machines shows up in the app.

## Command line

Temple ships a `temple` command for your open sessions and History:

```sh
temple sessions ls                 # what has a tab, and what each is doing
temple sessions new ~/repo --cli codex
temple history search keychain     # every session on disk, open or not
temple sessions open <id>          # resume it in a tab, or focus its tab
```

The cask puts it on your PATH. From the DMG, link it yourself:

```sh
ln -s /Applications/Temple.app/Contents/Helpers/temple /usr/local/bin/temple
```

`temple --help` lists the rest. `temple skill` prints instructions for an AI
agent, so one session can start and follow others.

## Privacy and how it works locally

Temple has no server, no account and no telemetry. Sessions run on your Mac,
or on a host you added, over your own SSH.

- Temple reads the session files the agents already keep (`~/.claude`,
  `~/.codex`, `~/.gemini/antigravity-cli`) to build its list. It never
  changes them.
- It never edits your project files and never runs git. That work belongs to
  the agent in its terminal.
- The usage meter asks each agent's own CLI, using the sign-in that CLI
  already has: `claude` for Claude, `codex` for Codex (live, what `/status`
  shows) and `agy usage` for Antigravity. In normal use, Temple does not need
  your Keychain for this.
- The only network requests Temple makes itself go to Anthropic, with your
  own Claude login, for usage figures, and only in two cases: when the
  `claude` CLI can't be asked (in which case Temple can fall back to reading
  Claude's saved login from Keychain, which may prompt on a manual refresh),
  or when you sign in with a setup-token (`CLAUDE_CODE_OAUTH_TOKEN`).

## FAQ

**How is Temple different from tmux, iTerm or VS Code?**
tmux and iTerm are general terminals, and VS Code is an editor. Temple does
one thing: it manages agent sessions. It knows which project each session
belongs to, whether its agent is working or waiting, and how to resume it
later. It doesn't edit code, and it isn't meant to replace your everyday
terminal.

**Does it work with sessions I already started in Terminal?**
Yes. History (`⌘Y`) lists every Claude Code, Codex and Antigravity session on
your disk, wherever you ran it. Open one and it resumes in a Temple tab, or
import it to add it to the sidebar without running it.

**What does Temple send over the network?**
No analytics and no crash reports. Your sessions talk to Anthropic, OpenAI or
Google exactly as they would in any terminal. Temple's own traffic is SSH to
the hosts you add and the usage meter described under
[Privacy](#privacy-and-how-it-works-locally).

**What do I need to run it?**
A Mac with Apple Silicon on macOS 14 or later, and at least one of Claude
Code, Codex or `agy` installed. Remote hosts also need tmux 3.2 or later.

**Is it free?**
Yes. Temple is open source under the MIT license. You bring your own Claude,
Codex or Gemini plan.

## Build from source

```sh
./Scripts/build-ghostty.sh   # one-time: builds the embedded terminal engine
make install                 # signed Temple.app → /Applications
```

Needs Xcode 26 or later with its Metal toolchain
(`xcodebuild -downloadComponent MetalToolchain`) and `brew install xcodegen`.
Zig is self-provisioned at the pinned version. `./Scripts/fetch-engine.sh`
installs the engine the release workflow built, which is a faster first step.
Terminal engine details are in
[docs/BUILDING-GHOSTTY.md](docs/BUILDING-GHOSTTY.md).

## Docs

- **Features and roadmap:** [docs/FEATURES.md](docs/FEATURES.md)
- **Architecture decisions:** [docs/DECISIONS.md](docs/DECISIONS.md)
- **Session storage formats:** [docs/SESSION-FORMATS.md](docs/SESSION-FORMATS.md)
- **Cutting a release:** [RELEASE.md](RELEASE.md)
- **Project page:** [sriramb.com/projects/temple](https://sriramb.com/projects/temple)
- **Source:** [github.com/ramsrib/temple](https://github.com/ramsrib/temple)

Debug logging, if you ever need it:

```sh
log stream --predicate 'subsystem BEGINSWITH "com.sriramb.temple"' --level debug
```

## License

[MIT](LICENSE)
