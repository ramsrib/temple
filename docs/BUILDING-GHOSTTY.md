# Building libghostty

Temple's terminal engine is Ghostty's renderer embedded via its C API
(`ghostty.h`), per ADR-003. This doc pins the toolchain and explains how the
embeddable artifact is produced and consumed.

## Pins (bump deliberately — drift is the #1 build breaker)

| Thing | Version | Source of truth |
|---|---|---|
| Ghostty | **v1.4.0** | `Scripts/build-ghostty.sh` (`GHOSTTY_TAG`) |
| Zig | **0.17.0** | `Scripts/build-ghostty.sh` (`ZIG_VERSION`); matches ghostty's `build.zig.zon` `minimum_zig_version` |

## One command, from a clean checkout

```sh
./Scripts/build-ghostty.sh
```

It needs Xcode's Metal toolchain, an optional component since Xcode 26; the
script stops and says so when it is missing. Install it once (no sudo, about
800 MB):

```sh
xcodebuild -downloadComponent MetalToolchain
```

The faster way, when the release workflow has already built this checkout's
engine, is to install that one:

```sh
./Scripts/fetch-engine.sh    # newest engine from a run on main with this checkout's stamp
```

Every run of the workflow uploads its engine as an artifact named for the
stamp (ADR-026) and kept 90 days; if none matches, run it once, build only:
`gh workflow run release -R ramsrib/temple`. The script checks the stamp
inside the download before it replaces anything in `Vendor/`. It installs the
xcframework and the runtime resources, not the source: a later
`build-ghostty.sh` clones the source as from a clean checkout.

This is reproducible and self-provisioning. It:

1. Clones `ghostty-org/ghostty` at the pinned tag into `Vendor/ghostty`
   (git-ignored) if not already present.
2. Ensures the pinned Zig is available: uses `zig` on `PATH` if it already
   matches `0.17.0`, else `~/.local/zig-<ver>/zig`, downloading the tarball from
   ziglang.org into `~/.local/` if missing. No sudo, no Homebrew (brew's zig
   drifts).
3. Runs `zig build -Demit-xcframework` and copies the result to
   **`Vendor/GhosttyKit.xcframework`** — the same battle-tested artifact
   Ghostty's own macOS app consumes.

Output: `Vendor/GhosttyKit.xcframework` (a binary target in `Package.swift`) plus
ghostty's runtime resources under `Vendor/ghostty/zig-out/share/ghostty`.

### Slice target

`GHOSTTY_XCFRAMEWORK_TARGET` selects what slices are built:

- `universal` (**default**) — macOS x86_64+arm64 + iOS + iOS-sim. Portable;
  what Ghostty ships. Slow (~30–60 min cold).
- `native` — one macOS slice for the host arch. Much faster (~10–15 min);
  sufficient for local dev/CI on the same arch.

```sh
GHOSTTY_XCFRAMEWORK_TARGET=native ./Scripts/build-ghostty.sh
```

The artifact *shape* is identical either way, so nothing downstream changes.

## Toolchain notes

- **Metal toolchain.** Xcode 26 made the Metal compiler an optional
  component; without it the shader compile fails with
  `cannot execute tool 'metal' due to missing Metal Toolchain`. The script
  checks first and prints the install command above.
- **The library is `libghostty-internal.a`** since v1.4.0 (it was
  `libghostty-fat.a`). The script's post-build `nm` check asserts
  `ghostty_app_new` is in it, clearing the zig cache and rebuilding once if
  not.
- **No SDK or libtool shims since v1.4.0.** Zig 0.15.2 could not link
  against a macOS 26+ SDK (it lists only `arm64e-macos`), so the script used
  to route zig to a macOS 15 SDK through an `xcrun` shim, and re-pack zig's
  archives with Apple `ar` because Xcode 26's `libtool` silently dropped
  misaligned members. No current Mac had that SDK, so engines were built on
  CI's `macos-15` image and fetched (ADR-026's amendment). Zig 0.17.0 links
  against the current SDK and writes aligned archives, so both shims went
  with the bump (ADR-051), and the workflow builds the engine on its
  `xcode-27` runner like the app.

## Patches (ADR-026)

`Patches/ghostty/*.patch` are temporary backports: commits ghostty has merged
on `main` that Temple needs before a tagged release carries them. Each file is
the upstream commit verbatim (`git format-patch` form), so its header says
where it came from. Temple still owns checking that each one works on the
pinned tag; upstream tested it on upstream's tree. The one exception is
Temple's own `0001-temple-forward-program-status` (ADR-052), a plain diff
whose header says why it exists and when to drop it.

To change it, edit `Vendor/ghostty` with the patch applied, then regenerate
the file: its header lines, then `git -C Vendor/ghostty diff`. Rebuild, and
run `GhosttyProgramStatusTests`.

`build-ghostty.sh` applies them in name order on top of the tag. A patch that
already reverse-applies is taken as in and skipped, so re-running the script
is safe; one that neither applies nor reverse-applies stops the build. It then
checks that `Vendor/ghostty` is exactly the tag plus this series — no patch
since removed from it, no local edit, no deleted or stray file — and refuses
otherwise, without resetting anything (it may be someone's work). Files git
ignores are outside that check; in a ghostty checkout those are build output
(`zig-out`, `.zig-cache`), plus anything in your global excludes.

| Patch | Upstream | Why | Dropped |
|---|---|---|---|
| `0001-renderer-skip-updateFrame-when-surface-is-not-visible` (v1.3.1) | `14d9e600ac` | hidden tabs stopped costing CPU: ~39% → ~5% of a core with 21 busy surfaces, 1 visible | v1.4.0 has it |
| `0001-temple-forward-program-status` (v1.4.0) | none: Temple's own (ADR-052) | answers `OSC 7501 ; ?` and forwards each report as `GHOSTTY_ACTION_PROGRAM_STATUS`; the app runtime drops them | when upstream forwards program status to the apprt |

**Stale artifacts are refused.** `Vendor/` is git-ignored and nothing else
rebuilds it, so a checkout that gains a patch would keep linking the old
xcframework, and it would compile, sign and notarize without the fix.
`build-ghostty.sh` therefore stamps the artifact it installs with the tag, Zig
and each patch's digest (`Vendor/GhosttyKit.xcframework/.temple-build-stamp`),
and `build-app.sh` (so `make app`/`install`/`release`) and `make build`/`test`/
`run` refuse to build when `Scripts/ghostty-stamp.sh check` disagrees. The fix
is to run `./Scripts/build-ghostty.sh` again (incremental, since zig caches);
when the series *lost* a patch, that run refuses the leftover source, and the
way out is a clean one: `rm -rf Vendor/ghostty Vendor/GhosttyKit.xcframework`
first. A bare `swift build`, or building `Temple.xcodeproj` straight from
Xcode, is not guarded.

**The skip test assumes patches don't overlap.** If a later patch changes lines
an earlier one introduced, the earlier one stops reverse-applying on the fully
patched tree, and every re-run on that tree fails even though the checkout is
right — a clean rebuild gets you one good build, not working re-runs. Before
carrying such a pair, change the skip test (e.g. compare against the tree the
source check computes) rather than living with it.

## How SwiftPM consumes it

`Package.swift` declares:

```swift
.binaryTarget(name: "GhosttyKit", path: "Vendor/GhosttyKit.xcframework")
```

The xcframework carries `ghostty.h` + `module.modulemap` (module `GhosttyKit`),
so Swift code does `import GhosttyKit`. `TempleTerminal` depends on `GhosttyKit`
+ `TempleTerminalAPI` and provides the production `GhosttyTerminalSurface`.

## Runtime resources (T7)

libghostty needs its runtime resources — **terminfo** (the `xterm-ghostty`
entry), **shell integration** scripts, **themes**, and compiled **Metal
shaders** are baked into the library — located via the `GHOSTTY_RESOURCES_DIR`
environment variable. The `zig build` step installs them to:

```
Vendor/ghostty/zig-out/share/ghostty/
```

What the build produces, and what of it the `.app` ships
(`GHOSTTY_RESOURCES_DIR` points at the shipped `ghostty` folder):

- `shell-integration/` (shipped) — per-shell (bash/zsh/fish/elvish)
  integration scripts for prompt marking, cwd reporting (OSC 7), etc.
- `themes/` (shipped) — bundled color themes referenced by config.
- `terminfo` (shipped) — the `xterm-ghostty` terminfo database, built
  beside the `ghostty` folder in `zig-out/share/terminfo`, **not** inside
  it. Ghostty sets `TERMINFO` to the `terminfo` folder beside its resources
  directory, so it has to ship beside `ghostty` too (see "Bundled" below).
  Without it, `TERM=xterm-ghostty` programs can't find their entry
  (`infocmp xterm-ghostty` fails) on a Mac with no `~/.terminfo` copy.

**Un-bundled (dev):** `terminal-demo` and the test suite set
`GHOSTTY_RESOURCES_DIR` to the checkout path above automatically, so they work
without an `.app` bundle.

**Bundled:** `Scripts/build-app.sh` copies `share/ghostty` into
`Temple.app/Contents/Resources/ghostty` and `share/terminfo` into
`Temple.app/Contents/Resources/terminfo` (Ghostty.app's own layout), then
re-signs the bundle; the app points `GHOSTTY_RESOURCES_DIR` at the first at
launch. `Scripts/check-app-resources.sh`, run by every release, refuses a
bundle without either. Through v0.15.0 the terminfo was left out: it is
built beside `share/ghostty`, not in it.

## Rebuilding after a bump

1. Edit `GHOSTTY_TAG` / `ZIG_VERSION` in `Scripts/build-ghostty.sh` and the pin
   table above.
2. `rm -rf Vendor/ghostty Vendor/GhosttyKit.xcframework`, and delete from
   `Patches/ghostty/` every patch the new tag already contains.
   A leftover one stops the build either way (it no longer applies, or the
   source check finds the tree differs from tag + series), so the build
   tells you if you missed one.
3. `./Scripts/build-ghostty.sh`
4. `make build && make test`
5. Re-check `ghostty.h` for C API changes against `Sources/TempleTerminal`.
6. `make app`, and check the shipped path, not just SwiftPM: a hidden tab whose
   output kept changing shows current output when shown again, and switching
   tabs under load still drops CPU. Where a carried patch adds a distinctive
   string, check it reached the `.app` (`strings dist/Temple.app/Contents/MacOS/Temple
   | grep …`).
7. Read the release notes for changed config defaults: Temple's generated
   `ghostty.conf` pins what a person relies on (v1.4.0 changed
   `copy-on-select`'s macOS default), and `GhosttyRuntimeTests` fails if a
   key Temple writes no longer loads.
