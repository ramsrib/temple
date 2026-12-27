import XCTest
@testable import TempleUI
import TempleCore

@MainActor
final class HistoryRedesignTests: XCTestCase {
    private let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 12))!

    private func makeSession(_ id: String, agent: Agent = .claude, project: String = "/p/acme-api",
                             title: String, branch: String? = nil, preview: String? = nil,
                             daysAgo: Double = 0, hoursAgo: Double = 0) -> TranscriptSummary {
        TranscriptSummary(
            id: id,
            agent: agent,
            locator: TranscriptLocator(localURL: URL(fileURLWithPath: "/tmp/\(id).jsonl")),
            modifiedAt: now.addingTimeInterval(-(daysAgo * 86_400 + hoursAgo * 3_600)),
            cwd: project,
            firstPrompt: title,
            gitBranch: branch,
            model: "opus-4-6",
            messageCount: 12,
            lastMessagePreview: preview
        )
    }

    private func makeHistory(_ rows: [TranscriptSummary], members: [String] = []) throws -> (HistoryModel, SessionOverlayStore) {
        let db = try TempleDB.inMemory()
        for id in members {
            let s = rows.first { $0.id == id }
            try db.join(sessionID: id, via: .opened, agent: s?.agent ?? .claude,
                        core: SessionCore(directory: s?.cwd ?? "/p/acme-api", directorySource: .tab,
                                          title: s?.firstPrompt ?? id, lastActiveAt: s?.modifiedAt ?? now))
        }
        let overlay = SessionOverlayStore(db: db)
        let history = HistoryModel(overlay: overlay, catalog: {
            AsyncStream { continuation in
                continuation.yield(HostCatalogEvent(host: .local,
                    batch: .sessions(rows, read: rows.count, total: rows.count)))
                continuation.yield(HostCatalogEvent(host: .local,
                    batch: .completed(candidates: [.claude: Set(rows.map(\.id))])))
                continuation.finish()
            }
        }, pathExists: { _ in true }, now: { [now] in now })
        return (history, overlay)
    }

    func testTimeRangeBranchColorAndDisjunctiveFacetCounts() async throws {
        let rows = [
            makeSession("s1", agent: .claude, project: "/p/acme-api", title: "orders 500 empty cart",
                        branch: "fix/cart", preview: "Guarded empty cart", hoursAgo: 1),
            makeSession("s2", agent: .codex, project: "/p/storefront", title: "mobile safari checkout button",
                        branch: "fix/safari", preview: "Removed translate3d", daysAgo: 6),
            makeSession("s2b", agent: .codex, project: "/p/storefront", title: "day 7 outside 7-day window",
                        branch: "fix/safari-old", daysAgo: 7),
            makeSession("s3", agent: .claude, project: "/p/infra", title: "postgres connection pool exhaustion",
                        branch: "ops/pgbouncer", preview: "Switched to transaction pooling", daysAgo: 29),
            makeSession("s4", agent: .antigravity, project: "/p/acme-api", title: "old migration notes",
                        branch: "main", daysAgo: 30),
        ]
        let (history, _) = try makeHistory(rows, members: ["s1", "s2", "s2b", "s3", "s4"])
        history.activate()
        while history.readState != .done { try await Task.sleep(nanoseconds: 2_000_000) }
        await history.settle()

        // Tag s1 blue, s2 orange
        let s1Row = try XCTUnwrap(history.visibleRows.first { $0.sessionID == "s1" })
        let s2Row = try XCTUnwrap(history.visibleRows.first { $0.sessionID == "s2" })
        history.setColor(.blue, for: [s1Row])
        history.setColor(.orange, for: [s2Row])
        await history.settle()

        XCTAssertEqual(history.snapshot.facetCounts.usedColors, [.orange, .blue])

        // Exact calendar-day boundaries: today = 1 day, 7 days = today + 6 prior, 30 days = today + 29 prior.
        history.timeRangeFilter = .today
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s1"])

        history.timeRangeFilter = .last7Days
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s1", "s2"])

        history.timeRangeFilter = .last30Days
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s1", "s2", "s2b", "s3"])

        // Color filter
        history.timeRangeFilter = .any
        history.colorFilter = .blue
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s1"])

        // Disjunctive project counts when filtered to acme-api + searching "safari"
        history.resetFilters()
        history.projectKeyFilter = ProjectKey(host: .local, path: "/p/acme-api")
        history.query = "safari"
        await history.settle()
        XCTAssertEqual(history.visibleRows.count, 0)
        XCTAssertEqual(history.snapshot.facetCounts.broaderSearchCount, 2)
        XCTAssertEqual(history.snapshot.facetCounts.projects[ProjectKey(host: .local, path: "/p/storefront")], 2)
        XCTAssertEqual(history.snapshot.facetCounts.projects[ProjectKey(host: .local, path: "/p/acme-api")] ?? 0, 0)

        // Multi-token AND search across title + preview
        history.resetFilters()
        history.query = "orders guarded"
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s1"])

        // Branch filter pivot
        history.clearSearch()
        history.branchFilter = "ops/pgbouncer"
        await history.settle()
        XCTAssertEqual(history.visibleRows.map(\.sessionID), ["s3"])

        history.deactivate()
    }

    func testTranscriptPreviewBuildsChronologicalTurnsFromConversationFormat() throws {
        let claudeJSONL = """
        {"type":"user","timestamp":"2026-12-26T10:12:00Z","origin":{"kind":"human"},"message":{"content":"The /orders endpoint returns 500 on empty cart."}}
        {"type":"user","isMeta":true,"timestamp":"2026-12-26T10:12:01Z","message":{"content":"Caveat: internal system note"}}
        {"type":"assistant","timestamp":"2026-12-26T10:15:00Z","message":{"content":[{"type":"text","text":"Reproduced the crash in OrderPricing."}]}}
        {"type":"user","timestamp":"2026-12-26T10:25:00Z","origin":{"kind":"human"},"message":{"content":"Add regression tests and run the suite."}}
        {"type":"assistant","timestamp":"2026-12-26T10:27:00Z","message":{"content":[{"type":"text","text":"Added 4 regression tests; all 28 passing."}]}}
        \n
        """
        let events = ConversationFormat.events(agent: .claude, jsonl: Data(claudeJSONL.utf8), base: 0)
        let read = ConversationRead(events: events, start: 0, end: Int64(claudeJSONL.utf8.count))
        let preview = try XCTUnwrap(HistoryTranscriptPreviewLoader.build(from: read))

        // isMeta user caveat is filtered out by ConversationFormat
        XCTAssertEqual(preview.extendedTurns.count, 4)
        XCTAssertFalse(preview.extendedTurns.contains { $0.text.contains("Caveat") })
        XCTAssertEqual(preview.recentTurns.count, 2)
        XCTAssertEqual(preview.recentTurns[0].role, .user)
        XCTAssertEqual(preview.recentTurns[0].text, "Add regression tests and run the suite.")
        XCTAssertEqual(preview.recentTurns[1].role, .assistant)
        XCTAssertEqual(preview.recentTurns[1].text, "Added 4 regression tests; all 28 passing.")
    }

    func testWindowedSnippetSnapsToWordBoundariesAndHandlesUnicodeCaseExpansion() {
        let long = "Tuned worker pool concurrency to 8 so pgBouncer connection pool stays under 70% utilization during peak writes across all shards."
        let snippet = HistoryRow.windowedSnippet(long, tokens: ["connection", "pool"], radius: 22)
        XCTAssertFalse(snippet.hasPrefix("…d "), "should not slice mid-word")
        XCTAssertTrue(snippet.contains("connection pool"))

        // Turkish dotted capital İ expands in UTF-16/grapheme length when lowercased;
        // searching directly with `.caseInsensitive` must never trap out of bounds.
        let unicode = String(repeating: "İ", count: 80) + " prefix padding words before the final needle"
        let unicodeSnippet = HistoryRow.windowedSnippet(unicode, tokens: ["needle"], radius: 16)
        XCTAssertTrue(unicodeSnippet.contains("needle"))
    }

    func testCancelledRefreshRunsAgainOnReactivationInsideStalenessWindow() async throws {
        var readsStarted = 0
        var pending: AsyncStream<HostCatalogEvent>.Continuation?
        let db = try TempleDB.inMemory()
        let overlay = SessionOverlayStore(db: db)
        let history = HistoryModel(overlay: overlay, catalog: {
            readsStarted += 1
            if readsStarted == 1 || readsStarted == 3 {
                return AsyncStream { c in
                    c.yield(HostCatalogEvent(host: .local, batch: .sessions([], read: 0, total: 0)))
                    c.finish()
                }
            }
            return AsyncStream { c in pending = c }
        }, pathExists: { _ in true }, now: { [now] in now })
        history.refreshStalenessInterval = 30

        // First read completes -> fresh
        history.activate()
        while history.readState != .done { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(readsStarted, 1)

        // Switching back within 30s reuses fresh snapshot
        history.deactivate()
        history.activate()
        XCTAssertEqual(readsStarted, 1)

        // Explicit ⌘R cancelled by leaving must re-run on next activate
        history.refresh()
        XCTAssertEqual(readsStarted, 2)
        history.deactivate()
        pending?.finish()
        history.activate()
        while history.readState != .done { try await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertEqual(readsStarted, 3)
        history.deactivate()
    }

    func testShowInHistoryForSessionClearsBranchTimeAndColorFilters() throws {
        let db = try TempleDB.inMemory()
        try db.join(sessionID: "s1", via: .opened, agent: .claude,
                    core: SessionCore(directory: "/tmp/p1", directorySource: .tab, title: "S1", lastActiveAt: now))
        let model = AppModel(surfaceFactory: FakeTerminalSurfaceFactory(),
                             engines: [FakeEngine(CatalogFixtureIndex(projects: []))],
                             database: db,
                             settings: SettingsStore(defaults: Fixture.uniqueDefaults()),
                             hostRegistry: Fixture.hostsWithoutFolderEvidence())
        model.history.catalog = { AsyncStream { $0.finish() } }
        model.history.branchFilter = "feat/old"
        model.history.timeRangeFilter = .today
        model.history.colorFilter = .red

        model.showInHistory(SessionKey(id: "s1", host: .local))
        XCTAssertNil(model.history.branchFilter)
        XCTAssertEqual(model.history.timeRangeFilter, .any)
        XCTAssertNil(model.history.colorFilter)
    }

    func testRequestListFocusResignsUnrelatedTextFieldInWindow() throws {
        let db = try TempleDB.inMemory()
        let overlay = SessionOverlayStore(db: db)
        let history = HistoryModel(overlay: overlay, catalog: { AsyncStream { $0.finish() } })

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let field = NSTextField(frame: NSRect(x: 20, y: 20, width: 200, height: 24))
        window.contentView?.addSubview(field)
        window.makeFirstResponder(field)
        XCTAssertTrue(window.firstResponder is NSTextView, "editing a text field installs a field editor")

        // searchFieldFocused is false (e.g., user was typing in Filter projects or Sidebar search)
        XCTAssertFalse(history.searchFieldFocused)
        let before = history.focusListRequest
        history.requestListFocusIfNeeded(in: window)
        XCTAssertEqual(history.focusListRequest, before + 1,
                       "clicking a row while another text field is active must request list focus")

        HistoryListFocus.take(in: window)
        XCTAssertFalse(window.firstResponder is NSTextView)

        // With no text field active, clicking a row must NOT bump focusListRequest (no @Published churn)
        let after = history.focusListRequest
        history.requestListFocusIfNeeded(in: window)
        XCTAssertEqual(history.focusListRequest, after)
    }
}
