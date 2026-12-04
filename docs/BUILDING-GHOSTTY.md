# Building libghostty

Temple's terminal engine is Ghostty's renderer embedded via its C API
(`ghostty.h`), per ADR-003. This doc pins the toolchain and explains how the
embeddable artifact is produced and consumed.

## Pins (bump deliberately — drift is the #1 build breaker)

| Thing | Version | Source of truth |
|---|---|---|
| Ghostty | **v1.3.1** | `Scripts/build-ghostty.sh` (`GHOSTTY_TAG`) |
| Zig | **0.15.2** | `Scripts/build-ghostty.sh` (`ZIG_VERSION`); matches ghostty's `build.zig.zon` `minimum_zig_version` |

## One command, from a clean checkout

```sh
./Scripts/build-ghostty.sh
```

On a current Mac that cannot build it (no macOS 15 SDK, gotcha 1), install
the engine the release workflow built instead:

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
   matches `0.15.2`, else `~/.local/zig-<ver>/zig`, downloading the tarball from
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

## Toolchain gotchas on macOS 26 (Tahoe) / Xcode 26

Three things bite a clean build on current macOS. The script works around
all three, but two need something installed by hand first: a macOS 15 SDK
(1) and the Metal Toolchain (2). Documented here so the failure modes are
recognizable.

1. **arm64e-only SDK.** The macOS 26 SDK's `libSystem.B.tbd` lists only
   `arm64e-macos` (and x86_64), not plain `arm64-macos`. Zig 0.15.2 compiles for
   `arm64`, filters the tbd for `arm64-macos`, finds nothing, and fails to link
   even its internal build runner (`undefined symbol: _clock_gettime`, `_fork`,
   …). Neither `SDKROOT` nor `zig build --sysroot` fixes the build-runner
   compile, because zig resolves the native SDK by running
   `xcrun --sdk macosx --show-sdk-path` — and `--sdk macosx` makes xcrun ignore
   `SDKROOT`. **Fix:** the script builds against a macOS 15.x SDK that still
   exposes `arm64-macos` (it auto-discovers one under CommandLineTools /
   Xcode; override with `GHOSTTY_SDKROOT`), routed in via a temporary `xcrun`
   PATH shim that answers `--show-sdk-path` with that SDK. This affects **build
   time only** — the resulting library still targets the normal deployment
   version. If none is found the script errors with instructions.

   **A current Mac has no such SDK.** Every SDK from Xcode 26 and its Command
   Line Tools on lists only `arm64e-macos` (checked 2026-11-01: Xcode 27.1 and
   27.2, Command Line Tools 26.5, 27.0 and 27.2), so the engines on Sri's Macs
   date from when a 15.x SDK was still installed, and neither can build one
   from scratch. Two ways to get one:
   - Install Xcode 16.4 beside the current Xcode (developer.apple.com/download)
     and point the script at its SDK:
     `GHOSTTY_SDKROOT=/Applications/Xcode_16.4.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk ./Scripts/build-ghostty.sh`.
     Keep the current Xcode selected: its Metal compiler and libtool are
     what the rest of this page assumes.
   - Or don't build it here: `./Scripts/fetch-engine.sh` installs the
     engine the workflow's `engine` job built on the `macos-15` image,
     which carries exactly that pair (RELEASE.md, Releasing from GitHub).
     This is the way to take a Ghostty pin bump or a new patch in
     `Patches/ghostty`: commit it, run the workflow build-only, fetch.

2. **Metal Toolchain not installed.** Xcode 26 makes the Metal compiler an
   optional component, so compiling ghostty's shaders fails with
   `cannot execute tool 'metal' due to missing Metal Toolchain`. Install it once
   (no sudo):

   ```sh
   xcodebuild -downloadComponent MetalToolchain
   ```

3. **Xcode 26 `libtool` silently drops zig-written archive members.** Ghostty's
   build combines `libghostty.a` + all C deps into `libghostty-fat.a` with
   `libtool -static`. Xcode 26's libtool warns
   `64-bit mach-o member 'x.o' not 8-byte aligned` for members written by zig
   0.15's archive writer (2-byte alignment) — and then **omits them from the
   output while still exiting 0**. The dropped members include
   `libghostty_zcu.o`, i.e. every `ghostty_*` symbol: the build "succeeds" but
   the artifact is unlinkable. **Fix:** the script's `libtool` PATH shim
   re-packs each input archive with Apple `ar` (which writes correct alignment)
   before invoking the real libtool, and a post-build `nm` check asserts
   `ghostty_app_new` is present in the final archive (auto-clearing the zig
   cache and rebuilding once if a pre-shim broken output was cached).

## Patches (ADR-026)

`Patches/ghostty/*.patch` are temporary backports: commits ghostty has merged
on `main` that Temple needs before a tagged release carries them. Each file is
the upstream commit verbatim (`git format-patch` form), so its header says
where it came from. Temple still owns checking that each one works on the
pinned tag; upstream tested it on upstream's tree.

`build-ghostty.sh` applies them in name order on top of the tag. A patch that
already reverse-applies is taken as in and skipped, so re-running the script
is safe; one that neither applies nor reverse-applies stops the build. It then
checks that `Vendor/ghostty` is exactly the tag plus this series — no patch
since removed from it, no local edit, no deleted or stray file — and refuses
otherwise, without resetting anything (it may be someone's work). Files git
ignores are outside that check; in a ghostty checkout those are build output
(`zig-out`, `.zig-cache`), plus anything in your global excludes.

| Patch | Upstream | Why |
|---|---|---|
| `0001-renderer-skip-updateFrame-when-surface-is-not-visible` | `14d9e600ac` | hidden tabs stopped costing CPU: ~39% → ~5% of a core with 21 busy surfaces, 1 visible |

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
   | grep …`; 0001 adds "visibility regain").
