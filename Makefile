APP_NAME := Temple
APP := dist/$(APP_NAME).app
DEST := /Applications/$(APP_NAME).app
BUNDLE_ID := com.sriramb.temple

.PHONY: build test run demo demo-clean demo-board demo-board-clean readme-images ghostty app open install stage release release-notes version clean

# The SDK the SwiftPM targets build and link against, resolved once and shared
# with Scripts/check-sdk-linkage.sh: Package.swift hands SDKROOT to the link
# (see `linkAgainstBuildSDK`), so the workaround holds even when a toolchain's
# `swift` is run directly rather than through the xcrun shim. Scoped to the
# SwiftPM targets; the Xcode .app build (make app) chooses its own SDK.
build test run demo: export SDKROOT := $(or $(SDKROOT),$(shell xcrun --sdk macosx --show-sdk-path))

build: ## Compile the SwiftPM targets
	@./Scripts/ghostty-stamp.sh check
	swift build
	@./Scripts/check-sdk-linkage.sh

test: ## Run the full test suite (the Mac kept awake: an idle sleep froze one run for an hour)
	@./Scripts/ghostty-stamp.sh check
	caffeinate -i swift test

run: ## Run the app straight from SwiftPM (dev loop; stub-free ghostty build required)
	@./Scripts/ghostty-stamp.sh check
	swift run temple-app

demo: build ## Run against a fake session store (screenshots, demos — no real projects); DEMO_PROJECTS=16 opens a tab in 16
	@./Scripts/demo-data.py $(if $(DEMO_PROJECTS),--projects $(DEMO_PROJECTS))
	@TEMPLE_CLAUDE_ROOT=/private/tmp/temple-demo/claude-store \
	 TEMPLE_CODEX_ROOT=/private/tmp/temple-demo/codex-store \
	 TEMPLE_ANTIGRAVITY_ROOT=/private/tmp/temple-demo/antigravity-store \
	 TEMPLE_STATE_DIR=/private/tmp/temple-demo/state \
	 .build/debug/templectl --import-all
	@./Scripts/demo-data.py --prune
	@./Scripts/demo-data.py --open-tabs
	@TEMPLE_CLAUDE_ROOT=/private/tmp/temple-demo/claude-store \
	 TEMPLE_CODEX_ROOT=/private/tmp/temple-demo/codex-store \
	 TEMPLE_ANTIGRAVITY_ROOT=/private/tmp/temple-demo/antigravity-store \
	 TEMPLE_STATE_DIR=/private/tmp/temple-demo/state \
	 TEMPLE_DEFAULTS_SUITE=com.sriramb.temple.demo.settings \
	 .build/debug/temple-app

readme-images: ## Retake assets/screenshot.png and redraw assets/social-card.png (demo data, dark, under GitHub's 1 MB limit)
	@./Scripts/readme-images.sh

DEMO_BOARD := /private/tmp/temple-demo-board
DEMO_BOARD_ENV := TEMPLE_CLAUDE_ROOT=$(DEMO_BOARD)/claude-store TEMPLE_CODEX_ROOT=$(DEMO_BOARD)/codex-store \
	TEMPLE_ANTIGRAVITY_ROOT=$(DEMO_BOARD)/antigravity-store TEMPLE_STATE_DIR=$(DEMO_BOARD)/state \
	TEMPLE_DEFAULTS_SUITE=com.sriramb.temple.demo.board.settings

demo-board: build ## The Board with made-up sessions and stand-in agents; keeps its state until demo-board-clean
	@if [ ! -d $(DEMO_BOARD)/claude-store ]; then ./Scripts/demo-board.py seed && $(DEMO_BOARD_ENV) .build/debug/templectl --import-all \
	  && ./Scripts/demo-board.py arrange && touch $(DEMO_BOARD)/new; fi
	@if [ -f $(DEMO_BOARD)/new ]; then rm $(DEMO_BOARD)/new; ./Scripts/demo-board.py wake & fi; $(DEMO_BOARD_ENV) .build/debug/temple-app

demo-board-clean: ## Remove the Board's demo
	@rm -rf $(DEMO_BOARD); defaults delete com.sriramb.temple.demo.board.settings 2>/dev/null || true

demo-clean: ## Remove the demo store, demo state, and the sessions it started in the agents' real stores
	@./Scripts/demo-clean.py

ghostty: ## Build Vendor/GhosttyKit.xcframework (one-time; pins zig + ghostty)
	./Scripts/build-ghostty.sh

app: ## Build the signed dist/Temple.app (xcodegen + xcodebuild + ghostty resources)
	./Scripts/build-app.sh

open: app ## Build then launch the .app
	open "$(APP)"

LSREGISTER := /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

install: app ## Build, sign, and install to /Applications
	@pkill -x $(APP_NAME) 2>/dev/null || true
	@sleep 1
	@rm -rf "$(DEST)"
	@ditto "$(APP)" "$(DEST)"
	@# Remove the dist copy: two bundles with the same id at different paths each
	@# register with LaunchServices, letting a second instance launch.
	@rm -rf "$(APP)"
	@# Make /Applications the canonical handler (and drop the stale dist/ entry).
	@"$(LSREGISTER)" -f "$(DEST)" 2>/dev/null || true
	@# Every rebuild gets a new cdhash, and TCC pins the screen-recording grant
	@# to the exact cdhash it was granted for — so replacing the bundle leaves a
	@# Settings row that still reads "Temple, allowed" while the pin is stale.
	@# The next process Temple is responsible for (an agent shelling out to
	@# `screencapture`) prompts anyway, with no hint why. Drop the row so it
	@# stops claiming a grant that is not in force: the prompt still comes, it
	@# just stops contradicting Settings. Nothing here is needed by shipped
	@# builds — users re-grant with one click per update.
	@tccutil reset ScreenCapture $(BUNDLE_ID) >/dev/null 2>&1 || true
	@codesign --verify --strict "$(DEST)" && echo "✓ installed → $(DEST)"

stage: app ## Install to /Applications WITHOUT killing the running app (relaunch picks it up)
	@# For working from a terminal that lives inside Temple itself: the running
	@# instance keeps its bundle — moved to the Trash intact (its open files
	@# stay valid, and it doubles as the rollback) — never deleted under it.
	@if [ -d "$(DEST)" ]; then \
	  mv "$(DEST)" "$$HOME/.Trash/$(APP_NAME).app.replaced-$$(date +%Y%m%d-%H%M%S)"; \
	fi
	@ditto "$(APP)" "$(DEST)"
	@# Same LaunchServices hygiene as `install` (see comments there).
	@rm -rf "$(APP)"
	@"$(LSREGISTER)" -f "$(DEST)" 2>/dev/null || true
	@# Same stale-TCC-pin cleanup as `install` (see comments there).
	@tccutil reset ScreenCapture $(BUNDLE_ID) >/dev/null 2>&1 || true
	@codesign --verify --strict "$(DEST)" \
	  && echo "✓ staged → $(DEST) — running app untouched; quit + reopen to pick it up"

release: ## Release from this Mac (VERSION=v0.x.y); the usual path is the GitHub release workflow, see RELEASE.md
	@test -n "$(VERSION)" || (echo "usage: make release VERSION=v0.x.y  (run 'make version' for the last tag)" && exit 1)
	VERSION=$(VERSION) ./Scripts/release.sh

release-notes: ## Draft docs/releases/VERSION.md from the log with Claude, for review (make release does this when it is missing)
	@test -n "$(VERSION)" || (echo "usage: make release-notes VERSION=v0.x.y" && exit 1)
	VERSION=$(VERSION) ./Scripts/release-notes.sh

version: ## What is released, what users get, and what is waiting to ship
	@echo "released:   $$(git tag -l 'v*' --sort=-v:refname | head -3 | tr '\n' ' ')"
	@echo "published:  $$(gh release list --limit 3 --json tagName,isDraft \
	    --jq '.[] | .tagName + (if .isDraft then " (draft)" else "" end)' 2>/dev/null | tr '\n' ' ')"
	@echo "on brew:    $$(brew info --cask ramsrib/tap/temple 2>/dev/null | head -1 | sed 's/.*: //')"
	@echo "installed:  $$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
	    /Applications/Temple.app/Contents/Info.plist 2>/dev/null || echo 'not installed')"
	@last=$$(git tag -l 'v*' --sort=-v:refname | head -1); \
	  n=$$(git log --oneline $$last..HEAD 2>/dev/null | wc -l | tr -d ' '); \
	  echo "unreleased: $$n commits since $$last"; \
	  git log --oneline $$last..HEAD 2>/dev/null | sed 's/^/              /'

clean: ## Remove build artifacts (keeps Vendor/)
	rm -rf .build dist Temple.xcodeproj
