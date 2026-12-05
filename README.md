# Temple

A native Mac terminal for Claude Code, Codex and Antigravity. Temple starts
your agent sessions in tabs inside one window, organizes them by project and
keeps them all a click away, so you stop hunting through terminal tabs to find
the work you were doing.

- Switch between sessions across projects without losing your place: ⌃⇥
  cycles through the tabs you last visited, ⌘P through your projects, and ⌘K
  jumps to any session by name.
- Browse every session you have run, by day, including ones you ran outside
  Temple, in History (⌘Y).
- Work in a full terminal, not a transcript.
- Pick up where you left off. Temple reopens the sessions you had open.
- See which agents are working and which are waiting on you.
- Restart an agent in its own tab, to pick up a new login or changed agent
  settings, without losing the conversation.
- Run sessions on another machine you reach with ssh, in tabs like local ones.
  They keep running there in tmux when you quit Temple, and dragging a file
  onto the tab copies it to that machine.
- See how much of your Claude, Codex and Antigravity (Gemini) plans you have
  used, at the bottom of the sidebar.
- Drive it all from the `temple` command line.

Temple has no server. Sessions run on your Mac, or on a host you add over your
own ssh. Beyond those hosts, Temple contacts only Anthropic, with your own
login, for Claude's usage figures; Codex's come from its logs on your Mac and
Antigravity's from `agy usage`. It never edits your files, runs git, or changes
your session history.

![Temple](assets/screenshot.png)

## Install

```sh
brew install --cask ramsrib/tap/temple
```

Or grab the latest `Temple-vX.Y.Z-arm64.dmg` from
[Releases](https://github.com/ramsrib/temple/releases) and drag **Temple** to
Applications.

To update:

```sh
brew upgrade --cask temple
```

**Requirements:** macOS 14+ on Apple Silicon, with at least one of
[Claude Code](https://claude.com/claude-code),
[Codex](https://github.com/openai/codex) and Antigravity's CLI (`agy`)
installed. Temple finds them on your PATH (paths configurable in Settings).
A host you add needs the agent and tmux.

## Command line

Temple ships a `temple` command for your open sessions and History:

```sh
temple sessions ls                 # what has a tab, and what each is doing
temple sessions new ~/repo --cli codex
temple history search keychain     # every session on disk, open or not
temple sessions open <id>          # resume it in a tab, or focus its tab
```

The cask puts it on your PATH. From the DMG, link it yourself:
`ln -s /Applications/Temple.app/Contents/Helpers/temple /usr/local/bin/temple`.
`temple --help` lists the rest.

## Build from source

```sh
./Scripts/build-ghostty.sh   # one-time: builds the embedded terminal engine
make install                 # signed Temple.app → /Applications
```

Needs Xcode 26+ and `brew install xcodegen`. Zig is self-provisioned at the
pinned version; building the engine from scratch also needs a macOS 15 SDK
(see gotcha 1 in the engine doc). Without one, `./Scripts/fetch-engine.sh`
installs the engine the release workflow built, in place of the first step. Terminal-engine details in
[docs/BUILDING-GHOSTTY.md](docs/BUILDING-GHOSTTY.md); cutting a signed,
notarized release, from a Mac or from GitHub Actions, is in
[RELEASE.md](RELEASE.md).

## Learn more

- **Features & roadmap:** [docs/FEATURES.md](docs/FEATURES.md)
- **Architecture decisions:** [docs/DECISIONS.md](docs/DECISIONS.md)
- **Session storage formats:** [docs/SESSION-FORMATS.md](docs/SESSION-FORMATS.md)
- **Cutting a release:** [RELEASE.md](RELEASE.md)

Debug logging, if you ever need it:
`log stream --predicate 'subsystem BEGINSWITH "com.sriramb.temple"' --level debug`

## License

[MIT](LICENSE)
