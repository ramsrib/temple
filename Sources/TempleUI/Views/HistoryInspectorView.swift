import SwiftUI
import AppKit
import TempleCore

/// Right-hand Settings-matched macOS Card Inspector for History.
///
/// Renders instant metadata on frame 0 from `HistoryRow` and lazily streams
/// real bounded conversation turns (`HistoryTranscriptPreviewLoader`) off the
/// main actor for local sessions. When multiple rows are selected, switches to
/// a clean bulk-action Inspector with status cues and colour tagging.
///
/// Follows AGENTS.md's detail-pane layout invariant: no `List`, `Form`,
/// `.fixedSize`, `.allowsHitTesting`, or `layoutPriority`.
struct HistoryInspectorView: View {
    @ObservedObject var history: HistoryModel
    @Environment(\.undoManager) private var undoManager

    private struct PreviewTaskID: Equatable {
        let id: HistoryKey
        let locator: TranscriptLocator?
        let updatedAt: Date
    }

    @State private var loadedPreview: (key: PreviewTaskID, preview: HistoryTranscriptPreview)?
    /// Keeps the previous row visible during the ~2ms background projection
    /// between filter clicks so the Inspector never flashes "Select a session".
    @State private var lastShownRow: HistoryRow?
    @State private var showFullThread = false
    @State private var showSessionInfo = false

    private func taskID(for row: HistoryRow) -> PreviewTaskID {
        PreviewTaskID(id: row.id, locator: row.transcriptLocator, updatedAt: row.updatedAt)
    }

    private func activePreview(for row: HistoryRow) -> HistoryTranscriptPreview? {
        let key = taskID(for: row)
        if let loaded = loadedPreview, loaded.key == key { return loaded.preview }
        if let locator = row.transcriptLocator {
            return HistoryTranscriptPreviewLoader.shared.cachedPreview(for: locator, updatedAt: row.updatedAt)
        }
        return nil
    }

    private var selectedRows: [HistoryRow] { history.selectedRows }

    var body: some View {
        let rows = selectedRows
        let isProjecting = history.snapshot.generation != history.generation
        Group {
            if rows.count > 1 {
                bulkInspector(rows)
            } else if let row = rows.first {
                singleInspector(row)
                    .onAppear { lastShownRow = row }
                    .onChange(of: row.id) { _, _ in lastShownRow = row }
            } else if isProjecting, let cached = lastShownRow {
                singleInspector(cached)
            } else {
                emptyInspector
            }
        }
        .background(Palette.panelBackground)
    }

    // MARK: - Empty

    private var emptyInspector: some View {
        VStack(spacing: 0) {
            Spacer()
            Text(history.visibleRows.isEmpty ? "No selection" : "Select a session")
                .font(.system(size: 12.5))
                .foregroundStyle(Palette.quietText)
            Spacer()
            Divider().overlay(Palette.hairline.opacity(0.65))
            Color.clear.frame(height: 30)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Single Session Inspector

    private func singleInspector(_ row: HistoryRow) -> some View {
        let activity = row.isMember ? history.activity[SessionKey(id: row.sessionID, host: row.host)] : nil
        let isSearching = !history.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(spacing: 0) {
            heroHeader(row, activity: activity, isSearching: isSearching)
            Divider().overlay(Palette.hairline.opacity(0.75))

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let notice = conditionNotice(for: row) {
                        noticeCard(notice, row: row)
                    }
                    if !row.transcriptMissing {
                        whereYouLeftOffSection(row)
                        if let started = startedWithTurn(for: row), !showFullThread {
                            startedWithSection(started)
                        }
                    }
                    sessionInfoCard(row)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
            }
            .scrollIndicators(.never)

            Divider().overlay(Palette.hairline.opacity(0.65))
            singleFooter(row)
        }
        .task(id: taskID(for: row)) {
            let key = taskID(for: row)
            if loadedPreview?.key.id != row.id { showFullThread = false }
            // Auto-read transcripts for local sessions only: browsing a remote
            // host's History page never opens unsolicited SSH channels on selection.
            guard row.host.isLocal, let locator = row.transcriptLocator, let agent = row.agent else { return }
            let loaded = await HistoryTranscriptPreviewLoader.shared.load(
                locator: locator,
                agent: agent,
                updatedAt: row.updatedAt,
                readConversation: history.readConversation
            )
            guard !Task.isCancelled, let loaded else { return }
            if loadedPreview?.key != key || loadedPreview?.preview != loaded {
                loadedPreview = (key, loaded)
            }
        }
    }

    private func heroHeader(_ row: HistoryRow, activity: ActivityState?, isSearching: Bool) -> some View {
        let branchMatchesQuery: Bool = {
            guard isSearching, let branch = row.gitBranch?.lowercased() else { return false }
            let q = history.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !q.isEmpty && branch.contains(q)
        }()

        return VStack(alignment: .leading, spacing: 0) {
            // Eyebrow: agent mark + name + model | status pill
            HStack(spacing: 6) {
                if let agent = row.agent {
                    AgentBadge(agent: agent, size: 13)
                    Text(agent.displayName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                if let model = row.model, !model.isEmpty {
                    Text("· \(model)")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Spacer(minLength: 6)
                statusPill(row, activity: activity)
            }
            .padding(.bottom, 7)

            // Title
            Text(row.title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, 9)

            // Metadata chips (folder + branch + date/time)
            HStack(spacing: 5) {
                if let project = row.project {
                    MetadataChipButton(
                        systemImage: "folder",
                        label: project.displayName,
                        monospaced: false,
                        highlighted: false
                    ) {
                        history.projectKeyFilter = project
                    }
                    .help("Filter by project \(project.displayName)")
                }
                if let branch = row.gitBranch, !branch.isEmpty {
                    MetadataChipButton(
                        systemImage: nil,
                        label: branch,
                        monospaced: true,
                        highlighted: branchMatchesQuery
                    ) {
                        history.branchFilter = (history.branchFilter == branch) ? nil : branch
                    }
                    .help("Filter by branch \(branch)")
                }
                if !row.timeText.isEmpty {
                    Text(headerDateText(for: row))
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(Palette.quietText)
                        .lineLimit(1)
                        .padding(.leading, 2)
                }
                Spacer(minLength: 0)
            }
            .padding(.bottom, 12)

            // Action row
            HStack(spacing: 6) {
                actionButtons(row, activity: activity)
                Spacer(minLength: 0)
                detailMoreMenu(row)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 13)
        .background {
            ZStack {
                Palette.panelBackground
                if let mark = row.colorMark {
                    LinearGradient(
                        stops: [
                            .init(color: Palette.activeTabTopWash(mark.color), location: 0),
                            .init(color: .clear, location: 0.78),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func statusPill(_ row: HistoryRow, activity: ActivityState?) -> some View {
        let content: (dot: ActivityState?, text: String) = {
            if let activity {
                switch activity {
                case .running: return (.running, "Running")
                case .needsAttention: return (.needsAttention, "Waiting")
                case .idle: return (.idle, "Open")
                case .exited: return (activity, "Exited")
                }
            }
            switch row.standing {
            case .inTemple: return (nil, "Saved")
            case .archived: return (nil, "Archived")
            case .outside: return (nil, row.host.isLocal ? "Not in Temple" : "Only on \(row.host.displayName)")
            case .conflict: return (nil, "Conflict")
            }
        }()

        HStack(spacing: 5) {
            if let dot = content.dot {
                ActivityDot(state: dot)
            }
            Text(content.text)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Palette.surfaceFill, in: Capsule())
        .overlay(Capsule().strokeBorder(Palette.hairline.opacity(0.75)))
    }

    @ViewBuilder
    private func actionButtons(_ row: HistoryRow, activity: ActivityState?) -> some View {
        if row.canResume {
            let primaryTitle: String = {
                if row.isArchived { return "Restore & Open" }
                if !row.isMember { return "Import & Open" }
                if activity != nil { return "Switch to Tab" }
                return "Open Session"
            }()
            Button {
                history.primaryAction(row, undoManager: undoManager)
            } label: {
                HStack(spacing: 5) {
                    Text(primaryTitle)
                    Text("↩")
                        .font(.system(size: 10.5, weight: .medium))
                        .opacity(0.72)
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Palette.onAccent)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(Palette.accent, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
            }
            .buttonStyle(.plain)
        }

        if row.isArchived {
            Button("Restore") {
                history.restore([row], undoManager: undoManager)
            }
            .buttonStyle(InspectorSecondaryButtonStyle())
            if row.projectArchived, let project = row.project {
                Button("Restore Project") {
                    history.restoreProject(project, undoManager: undoManager)
                }
                .buttonStyle(InspectorSecondaryButtonStyle())
            }
        } else if row.canArchive {
            Button("Archive") {
                history.archive(row, undoManager: undoManager)
            }
            .buttonStyle(InspectorSecondaryButtonStyle())
        } else if row.canImport {
            Button("Import…") {
                history.requestImport([row])
            }
            .buttonStyle(InspectorSecondaryButtonStyle())
        }
    }

    private func detailMoreMenu(_ row: HistoryRow) -> some View {
        Menu {
            if row.hasResumeCommand {
                Button("Copy terminal command") {
                    copyToPasteboard(row.resumeArgv.joined(separator: " "))
                }
            }
            Button("Copy session ID") {
                copyToPasteboard(row.sessionID)
            }
            if row.host.isLocal {
                if let url = row.localURL {
                    Button("Reveal session file in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                }
                if let project = row.project {
                    Button("Reveal folder in Finder") {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path)
                    }
                }
            } else if let project = row.project {
                Button("Copy folder path") {
                    copyToPasteboard(project.path)
                }
            }
            if row.standing == .inTemple, row.project != nil {
                Divider()
                Button("Show in sidebar") {
                    history.showInSidebar(SessionKey(id: row.sessionID, host: row.host))
                }
            }
            if row.isMember {
                Divider()
                Menu("Color mark") {
                    ForEach(TabColorMark.allCases) { mark in
                        Button {
                            history.setColor(mark, for: [row])
                        } label: {
                            HStack {
                                Text(mark.label)
                                if row.colorMark == mark { Image(systemName: "checkmark") }
                            }
                        }
                    }
                    if row.colorMark != nil {
                        Divider()
                        Button("Clear color") {
                            history.setColor(nil, for: [row])
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 28, height: 28)
        .background(Palette.controlFill, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Radius.control, style: .continuous).strokeBorder(Palette.hairline))
        .help("More session actions")
    }

    // MARK: - Inspector Cards

    private struct ConditionNotice {
        let title: String
        let body: String
    }

    private func conditionNotice(for row: HistoryRow) -> ConditionNotice? {
        if case .conflict(let conflict) = row.standing {
            return ConditionNotice(title: "Session ID conflict", body: conflict.message)
        }
        if row.transcriptMissing {
            let body = row.canResume
                ? "The session file is no longer on disk. Opening it will fail; archive it from here."
                : "This conversation's file was deleted outside Temple. You can still see its title and details, but you can't reopen it."
            return ConditionNotice(title: "Conversation file missing", body: body)
        }
        if row.folderMissing {
            let folder = row.project.map {
                row.host.isLocal ? ($0.path as NSString).abbreviatingWithTildeInPath : $0.path
            } ?? "Its folder"
            let body = row.canResume
                ? "\(folder) no longer exists. Opening it starts nothing."
                : "\(folder) was moved or deleted. You can still read the conversation, but you can't reopen it."
            return ConditionNotice(title: "Folder missing", body: body)
        }
        if let peer = row.peer, peer.tabThere {
            return ConditionNotice(
                title: "In a tab on \(peer.host.displayName)",
                body: "Temple on \(peer.host.displayName) has a saved tab for this session. Opening it here runs it in a second place."
            )
        }
        return nil
    }

    private func noticeCard(_ notice: ConditionNotice, row: HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(notice.title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
            Text(notice.body)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(13)
        .modifier(InspectorCardModifier())
    }

    @ViewBuilder
    private func whereYouLeftOffSection(_ row: HistoryRow) -> some View {
        let preview = activePreview(for: row)
        let turns: [HistoryConversationTurn] = {
            if let preview {
                return showFullThread ? preview.extendedTurns : preview.recentTurns
            }
            if let fallback = row.lastMessagePreview, !fallback.isEmpty {
                return [HistoryConversationTurn(id: 1, role: .assistant, text: fallback, timestamp: row.updatedAt)]
            }
            return []
        }()

        let canExpandThread = (preview?.extendedTurns.count ?? 0) > (preview?.recentTurns.count ?? 0)

        if !turns.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(showFullThread ? "Conversation" : "Where you left off")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Palette.quietText)
                    Spacer(minLength: 0)
                    if canExpandThread {
                        Button(showFullThread ? "Show less" : threadToggleTitle(for: row)) {
                            showFullThread.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    } else if let count = row.messageCount, count > 0 {
                        Text("\(count) \(count == 1 ? "message" : "messages")")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(Palette.quietText)
                    }
                }
                .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(turns.enumerated()), id: \.element.id) { index, turn in
                        if index > 0 {
                            Divider().overlay(Palette.hairline.opacity(0.6))
                        }
                        turnRow(turn, agent: row.agent)
                    }
                }
                .modifier(InspectorCardModifier())
            }
        }
    }

    private func threadToggleTitle(for row: HistoryRow) -> String {
        if let count = row.messageCount, count > 0 {
            return "Show thread (\(count))"
        }
        return "Show thread"
    }

    private func startedWithTurn(for row: HistoryRow) -> HistoryConversationTurn? {
        let preview = activePreview(for: row)
        guard let prompt = row.firstPrompt, !prompt.isEmpty else { return nil }
        let candidate = HistoryConversationTurn(id: 0, role: .user, text: prompt, timestamp: row.createdAt)
        // Don't repeat if the opening prompt is identical to the title or already shown in recentTurns.
        let cleanTitle = row.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanPrompt = candidate.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if cleanPrompt == cleanTitle { return nil }
        if let recent = preview?.recentTurns, recent.contains(where: { $0.text == candidate.text }) { return nil }
        return candidate
    }

    private func startedWithSection(_ turn: HistoryConversationTurn) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Started with")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Palette.quietText)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)

            turnRow(turn, agent: nil)
                .modifier(InspectorCardModifier())
        }
    }

    private func turnRow(_ turn: HistoryConversationTurn, agent: Agent?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if turn.role == .user {
                    Text("Y")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 14, height: 14)
                        .background(Palette.controlFill, in: Circle())
                        .overlay(Circle().strokeBorder(Palette.hairline.opacity(0.6)))
                    Text("You")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                } else {
                    if let agent {
                        AgentBadge(agent: agent, size: 12)
                    }
                    Text(agent?.displayName ?? "Assistant")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if let ts = turn.timestamp {
                    Text(Self.turnTimeFormatter.string(from: ts))
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(Palette.quietText)
                }
            }
            Text(turn.text)
                .font(.system(size: 12.5))
                .lineSpacing(2)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 10)
        .background(turn.role == .user ? Palette.hoverFill : Color.clear)
    }

    private func sessionInfoCard(_ row: HistoryRow) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                showSessionInfo.toggle()
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: showSessionInfo ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.quietText)
                        .frame(width: 10)
                    Text("Session info")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Text("Folder, ID & color")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                }
                .padding(.horizontal, 13)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSessionInfo {
                Divider().overlay(Palette.hairline.opacity(0.6))
                VStack(spacing: 0) {
                    if let project = row.project {
                        let displayPath = row.host.isLocal
                            ? (project.path as NSString).abbreviatingWithTildeInPath
                            : project.path
                        infoRow("Folder") {
                            HStack(spacing: 6) {
                                Text(displayPath)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if row.host.isLocal {
                                    miniButton("Reveal") {
                                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: project.path)
                                    }
                                } else {
                                    miniButton("Copy") { copyToPasteboard(project.path) }
                                }
                            }
                        }
                        Divider().overlay(Palette.hairline.opacity(0.55))
                    }

                    infoRow("Machine") {
                        Text(row.host.isLocal ? "This Mac" : row.host.displayName)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                    }
                    Divider().overlay(Palette.hairline.opacity(0.55))

                    infoRow("Session ID") {
                        HStack(spacing: 6) {
                            Text(String(row.sessionID.prefix(12)) + (row.sessionID.count > 12 ? "…" : ""))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            miniButton("Copy") { copyToPasteboard(row.sessionID) }
                        }
                    }

                    if !row.membershipTooltip.isEmpty, row.isMember {
                        Divider().overlay(Palette.hairline.opacity(0.55))
                        infoRow("Status") {
                            Text(row.isArchived ? (row.statusTooltip ?? "Archived") : row.membershipTooltip)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }

                    if row.isMember {
                        Divider().overlay(Palette.hairline.opacity(0.55))
                        infoRow("Color") {
                            HStack(spacing: 2) {
                                ForEach(TabColorMark.allCases) { mark in
                                    ColorSwatchDotButton(
                                        mark: mark,
                                        isSelected: row.colorMark == mark,
                                        dimmed: false,
                                        ringBackground: Palette.panelBackground
                                    ) {
                                        history.setColor(row.colorMark == mark ? nil : mark, for: [row])
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        .modifier(InspectorCardModifier())
    }

    private func infoRow<Value: View>(_ key: String, @ViewBuilder value: () -> Value) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(key)
                .font(.system(size: 12))
                .foregroundStyle(Palette.quietText)
            Spacer(minLength: 6)
            value()
        }
        .padding(.horizontal, 13)
        .padding(.vertical, 8)
    }

    private func miniButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Palette.surfaceFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(Palette.hairline.opacity(0.8)))
    }

    private func singleFooter(_ row: HistoryRow) -> some View {
        HStack(spacing: 8) {
            if let project = row.project {
                let display = row.host.isLocal
                    ? (project.path as NSString).abbreviatingWithTildeInPath
                    : project.path
                Text(display)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Palette.quietText)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            if let count = row.messageCount, count > 0 {
                Text("\(count) \(count == 1 ? "message" : "messages")")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 30)
    }

    // MARK: - Multi-Select Bulk Inspector

    private func bulkInspector(_ rows: [HistoryRow]) -> some View {
        let summary = history.selectionSummary
        let hasMembers = rows.contains(where: \.isMember)
        let copyable = rows.filter(\.hasResumeCommand)
        let breakdown: [String] = {
            var parts: [String] = []
            if summary.openCount > 0 { parts.append("\(summary.openCount) open") }
            if summary.archivableCount > 0 { parts.append("\(summary.archivableCount) saved") }
            if summary.archived > 0 { parts.append("\(summary.archived) archived") }
            if summary.importable > 0 { parts.append("\(summary.importable) outside Temple") }
            return parts
        }()

        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Multiple selection")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Deselect") { history.clearSelection() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.bottom, 6)

                Text("\(rows.count.formatted()) sessions selected")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.bottom, 4)

                if !breakdown.isEmpty {
                    Text(breakdown.joined(separator: " · "))
                        .font(.system(size: 11.5))
                        .foregroundStyle(Palette.quietText)
                        .padding(.bottom, 12)
                }

                VStack(spacing: 7) {
                    if summary.archivableCount > 0 {
                        Button {
                            if summary.archivable {
                                history.archiveSelected(undoManager: undoManager)
                            } else {
                                history.archiveArchivableSelected(undoManager: undoManager)
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Text("Archive \(summary.archivableCount) \(summary.archivableCount == 1 ? "session" : "sessions")")
                                if summary.archivable {
                                    Text("⌘⌫").font(.system(size: 10.5)).opacity(0.72)
                                }
                            }
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Palette.onAccent)
                            .frame(maxWidth: .infinity)
                            .frame(height: 30)
                            .background(Palette.accent, in: RoundedRectangle(cornerRadius: Radius.control, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                    if summary.archived > 0 {
                        Button {
                            history.restoreSelected(undoManager: undoManager)
                        } label: {
                            Text("Restore \(summary.archived) \(summary.archived == 1 ? "session" : "sessions")")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(InspectorSecondaryButtonStyle(fullWidth: true))
                    }
                    if summary.importable > 0 {
                        Button {
                            history.requestImport()
                        } label: {
                            Text("Import \(summary.importable) into Temple…")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(InspectorSecondaryButtonStyle(fullWidth: true))
                    }
                    if !copyable.isEmpty {
                        Button {
                            copyToPasteboard(copyable.map { $0.resumeArgv.joined(separator: " ") }.joined(separator: "\n"))
                        } label: {
                            Text("Copy \(copyable.count) terminal \(copyable.count == 1 ? "command" : "commands")")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(InspectorSecondaryButtonStyle(fullWidth: true))
                    }
                }

                if summary.openCount > 0 && summary.archivableCount > 0 {
                    Text("Open sessions stay open and won't be archived.")
                        .font(.system(size: 11))
                        .foregroundStyle(Palette.quietText)
                        .padding(.top, 8)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Palette.panelBackground)

            Divider().overlay(Palette.hairline.opacity(0.75))

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if hasMembers {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Color mark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(Palette.quietText)
                                Spacer(minLength: 0)
                                Text("Apply to saved")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Palette.quietText)
                            }
                            .padding(.horizontal, 4)

                            HStack(spacing: 2) {
                                ForEach(TabColorMark.allCases) { mark in
                                    ColorSwatchDotButton(
                                        mark: mark,
                                        isSelected: false,
                                        dimmed: false,
                                        ringBackground: Palette.panelBackground
                                    ) {
                                        history.setColor(mark, for: rows)
                                    }
                                }
                                Spacer(minLength: 0)
                                miniButton("Clear") { history.setColor(nil, for: rows) }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .modifier(InspectorCardModifier())
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Selected")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(Palette.quietText)
                            Spacer(minLength: 0)
                            Text("\(rows.count.formatted())")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(Palette.quietText)
                        }
                        .padding(.horizontal, 4)

                        let previewSlice = Array(rows.prefix(20))
                        VStack(spacing: 0) {
                            ForEach(Array(previewSlice.enumerated()), id: \.element.id) { idx, item in
                                if idx > 0 { Divider().overlay(Palette.hairline.opacity(0.55)) }
                                let itemActivity = item.isMember
                                    ? history.activity[SessionKey(id: item.sessionID, host: item.host)]
                                    : nil
                                HStack(spacing: 8) {
                                    if let agent = item.agent {
                                        AgentBadge(agent: agent, size: 12)
                                    }
                                    Text(item.title)
                                        .font(.system(size: 12))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer(minLength: 6)
                                    if let itemActivity {
                                        HStack(spacing: 4) {
                                            ActivityDot(state: itemActivity)
                                            Text("Open")
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(Palette.quietText)
                                        }
                                    } else if item.isArchived {
                                        Text("Archived")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Palette.quietText)
                                    } else if !item.isMember {
                                        Text("Outside")
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Palette.quietText)
                                    } else {
                                        Text(item.projectName)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(Palette.quietText)
                                            .lineLimit(1)
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                            }
                            if rows.count > previewSlice.count {
                                Divider().overlay(Palette.hairline.opacity(0.55))
                                Text("+\((rows.count - previewSlice.count).formatted()) more selected")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Palette.quietText)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 8)
                            }
                        }
                        .modifier(InspectorCardModifier())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)
            }
            .scrollIndicators(.never)

            Divider().overlay(Palette.hairline.opacity(0.65))
            HStack {
                Text("\(rows.count.formatted()) selected")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(Palette.quietText)
                Spacer(minLength: 0)
                Text("Esc to deselect")
                    .font(.system(size: 11))
                    .foregroundStyle(Palette.quietText)
            }
            .padding(.horizontal, 14)
            .frame(height: 30)
        }
    }

    // MARK: - Helpers

    private func headerDateText(for row: HistoryRow) -> String {
        guard row.updatedAt != .distantPast else { return "" }
        let cal = Calendar.current
        if cal.isDateInToday(row.updatedAt) { return "Today, \(row.timeText)" }
        if cal.isDateInYesterday(row.updatedAt) { return "Yesterday, \(row.timeText)" }
        return "\(Self.shortDayFormatter.string(from: row.updatedAt)), \(row.timeText)"
    }

    private static let turnTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()

    private static let shortDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MMM d"
        return f
    }()
}

// MARK: - Inspector Chrome Components

private struct InspectorCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .fill(Palette.surfaceFill)
            )
            .clipShape(RoundedRectangle(cornerRadius: Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.card, style: .continuous)
                    .strokeBorder(Palette.hairline, lineWidth: 1)
            )
    }
}

private struct MetadataChipButton: View {
    /// Nil draws a git branch, which SF Symbols lacks.
    let systemImage: String?
    let label: String
    let monospaced: Bool
    let highlighted: Bool
    let action: () -> Void

    @State private var hovering = false
    @Environment(\.overlayActive) private var overlayActive

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage { Image(systemName: systemImage).font(.system(size: 10)) } else { BranchMark() }
                Text(label)
                    .font(monospaced ? .system(size: 10.5, design: .monospaced) : .system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .foregroundStyle(highlighted || (hovering && !overlayActive) ? Color.primary : Color.secondary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(highlighted ? Palette.selectionFill : (hovering && !overlayActive) ? Palette.controlFill : Palette.surfaceFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(highlighted ? Palette.hairline : Palette.hairline.opacity(0.75))
            )
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}

private struct InspectorSecondaryButtonStyle: ButtonStyle {
    var fullWidth = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 11)
            .frame(height: fullWidth ? 30 : 28)
            .background(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .fill(configuration.isPressed ? Palette.selectionFill : Palette.controlFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: Radius.control, style: .continuous)
                    .strokeBorder(Palette.hairline)
            )
    }
}
