import SwiftUI
import AppKit
import TempleCore

/// One browsable session row. Click opens/focuses (spawns); arrow-key highlight
/// is a separate state that follows the active tab (UX "Select vs. open").
struct SessionRow: View {
    @Environment(\.undoManager) private var undoManager
    @EnvironmentObject var model: AppModel
    let session: Session

    @State private var renaming = false
    @State private var draftName = ""
    /// What the rename field opened with: only a draft that differs is saved.
    @State private var draftSeed = ""
    /// "Stop on <host>" for a working agent, waiting for its answer (S12).
    @State private var confirmingStop = false
    @State private var rawHovering = false
    @Environment(\.overlayActive) private var overlayActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Mouse tracking fires by rect through a floating panel (⌘K etc.);
    /// never render a hover that happens under one.
    private var hovering: Bool { rawHovering && !overlayActive }

    private var isHighlighted: Bool { model.highlightedID == session.id }
    private var openTab: SessionTab? { model.openSessions.openTab(for: session.id) }
    /// Only an *open* tab has activity worth a dot; a closed session shows none.
    private var activity: ActivityState? { openTab?.activity }
    private var isPinned: Bool { model.overlay.isPinned(session.id) }
    private var transcriptMissing: Bool { session.transcriptConfirmedMissing }
    private var colorMark: Color? {
        model.overlay.color(for: session.id).flatMap {
            TabColorMark(rawValue: $0)?.color
        }
    }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                // The mark stays on every row, in colour: it is often the only
                // thing that says which agent a session ran under, and the
                // colour is what gives a dense list its rhythm (Finder's
                // sidebar works the same way). Full strength only where the
                // session is open or under the pointer, so open tabs stand out.
                if let agent = session.agent {
                    if let tab = openTab {
                        ObservingTab(tab) { tab in
                            WorkingMark(agent: agent, size: 13, working: tab.agentReportsWorking)
                                .grayscale(tab.activity.isExited ? 1 : 0)
                        }
                    } else {
                        AgentBadge(agent: agent, size: 13)
                            .opacity(hovering ? 1 : transcriptMissing ? 0.35 : 0.6)
                    }
                }
                Text(model.displayTitle(session))
                    // Medium on the highlighted row — the same "you are here"
                    // weight the active tab chip carries.
                    // Weight carries open and closed as well as tone (owner,
                    // 2026-11-16: the tones alone were hard to tell apart):
                    // open rows are medium, closed regular, and the row you
                    // are on semibold, a step above its open neighbours.
                    .font(.system(size: 13, weight: isHighlighted ? .semibold : openTab != nil ? .medium : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    // Two tones: the sessions you have open are the ones you
                    // are working in, and they read at full strength; the
                    // closed ones behind them read clearly gray (round 3: the
                    // tone, with the trailing dot vs age, is what marks the
                    // open group now; the outlined box is gone). Hover lifts a
                    // closed row to primary, the one you're about to open.
                    // Two tones only: a third, lighter one for a missing
                    // transcript read as "closed" and made the closed rows
                    // beside it read as open (owner, round 3). A missing
                    // transcript shows in its faded badge and tooltip.
                    // A row whose transcript is gone steps back further: it
                    // still opens (and fails, and says why), but should not
                    // look like a session that would resume.
                    .foregroundStyle(openTab != nil || hovering ? Color.primary : Palette.closedRowText)
                if isPinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                // The trailing column says what state the row is in: an open
                // tab's dot (running/idle/attention/exited), or for a closed
                // session how long ago it was last active, so yesterday's
                // reads apart from last month's.
                if let tab = openTab {
                    ObservingTab(tab) { tab in
                        let moving = WorkingMark.moves(working: tab.agentReportsWorking, reduceMotion: reduceMotion)
                        if !moving || tab.activity == .needsAttention {
                            ActivityDot(state: tab.activity)
                                .help(tab.activity.openTabHelp)
                        }
                    }
                    // Reserved so starting/stopping WorkingMark never shifts title truncation.
                    .frame(minWidth: 10, alignment: .trailing)
                } else {
                    Text(RelativeTime.compact(from: session.sortDate))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            // The 32pt frame below sets the pitch; the pill runs the row's
            // full height so hover and selection read as one soft shape.
            .padding(.horizontal, 10)
            .frame(maxHeight: .infinity)
            // Borderless inset fill matching PanelRowFill and History rows.
            // Only the highlighted row gets a fill at rest; open tabs carry
            // full-strength ink, medium weight, and their live mark/dot.
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isHighlighted ? Palette.selectionFill
                          : hovering ? Palette.hoverFill
                          : Color.clear))
            // The pill fades in and out rather than snapping: hover across a
            // dense list should feel like light passing over it.
            .animation(.easeOut(duration: 0.12), value: hovering)
            .overlay(alignment: .leading) {
                if let colorMark {
                    Capsule()
                        .fill(colorMark)
                        .frame(width: 3)
                        .padding(.vertical, 4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { rawHovering = $0 }
        .help(transcriptMissing ? "Transcript missing: the session file is no longer on disk" : "")
        .frame(height: 32)
        .contextMenu { contextMenu }
        .alert("Rename session", isPresented: $renaming) {
            TextField("Name", text: $draftName)
            // Saved only if it was changed: the field opens on what the row
            // shows, and saving "Untitled Session" (or the agent's title)
            // as typed would make it the session's name for good.
            Button("Save") {
                if draftName != draftSeed { model.renameSession(session.id, to: draftName) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert(stopQuestion.title,
               isPresented: $confirmingStop) {
            // Cancel is the default; Stop ends the agent (keep .destructive so
            // macOS guarantees Return never stops a working remote agent).
            Button("Stop", role: .destructive) {
                model.openSessions.remoteTabs.stopSession(sessionID: session.sessionID, host: session.host)
            }
            Button("Cancel", role: .cancel) {}
                .keyboardShortcut(.defaultAction)
        } message: {
            Text(stopQuestion.message)
        }
    }

    /// The Stop question for this row's working agent, naming it.
    private var stopQuestion: (title: String, message: String) {
        model.openSessions.remoteTabs.stopQuestion(host: session.host, agent: session.agent ?? .claude,
                                                   title: model.displayTitle(session), sessionID: session.sessionID,
                                                   resumable: model.resumability(session.id))
    }

    /// A session on a host whose agent still runs there: Stop on <host>,
    /// and its archive waits for that.
    private var runsOnHost: Bool {
        !session.host.isLocal && model.openSessions.remoteTabs.hasRun(sessionID: session.sessionID, host: session.host)
    }

    /// Stop on <host>: a working agent asks first; one waiting for input,
    /// or with no tab here, stops at once.
    private func stopOnHost() {
        if model.openSessions.remoteTabs.workingTab(host: session.host, sessionID: session.sessionID) != nil {
            confirmingStop = true
        } else {
            model.openSessions.remoteTabs.stopSession(sessionID: session.sessionID, host: session.host)
        }
    }

    private func open() {
        model.highlightedID = session.id
        model.withoutSidebarProjectScroll {
            model.openSessions.openSession(session)
        }
    }

    @ViewBuilder
    private var contextMenu: some View {
        // Same grammar as the tab chip's menu (primary → organize →
        // copy/inspect → lifecycle → color row) so both right-clicks read
        // as one menu. Destructive/lifecycle actions (Restart, Close,
        // Archive) sit together near the bottom, away from Rename and Copy.
        Button("Open") { open() }
        Divider()
        Button("Rename") {
            draftName = model.displayTitle(session)
            draftSeed = draftName
            renaming = true
        }
        Button(isPinned ? "Unpin" : "Pin") { model.overlay.togglePin(session.id) }
        Divider()
        Button("Copy resume command") {
            copyToPasteboard(model.resumeArgv(for: session).joined(separator: " "))
        }
        Button("Copy session ID") { copyToPasteboard(session.sessionID) }
        if let url = session.transcript?.localURL {
            Button("Reveal session file in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
        if model.canShowInHistory(host: session.host) {
            Button("Show in History") { model.showInHistory(session.id) }
        }
        Divider()
        if let tab = openTab, model.openSessions.canRestart(tab) {
            Button(RestartCopy.menuItem(tab.agent)) { model.openSessions.requestRestart(tabID: tab.id) }
        }
        // A session on a host with a live run there: the one-command stop.
        if runsOnHost {
            Button("Stop on \(session.host.rawValue)") { stopOnHost() }
        }
        if let tab = openTab {
            if tab.remote != nil {
                // A tab on a host: Detach leaves the agent running; Close
                // says what it does to it (a working one asks first).
                Button(RemoteCopy.detachMenuItem(session.host.rawValue)) {
                    model.openSessions.remoteTabs.detach(tab.id)
                }
                Button(RemoteCopy.closeHostTabMenuItem) { model.openSessions.requestClose(tabID: tab.id) }
            } else {
                // Route through requestClose so a working local agent asks
                // first, matching the tab chip's Close and ⌘W.
                Button("Close") { model.openSessions.requestClose(tabID: tab.id) }
            }
        }
        if let blocker = model.archiveBlocker(session) {
            // Named rather than merely greyed out, so the menu says what to do
            // about it — the row would otherwise vanish from under its own tab
            // (or, on a host, from under an agent still running there).
            Button(blocker) {}
                .disabled(true)
        } else {
            Button("Archive") { model.archiveSession(session.id, undoManager: undoManager) }
        }
        Divider()
        Picker("", selection: Binding(
            get: { model.overlay.color(for: session.id).flatMap(TabColorMark.init(rawValue:)) },
            set: { model.overlay.setColor($0?.rawValue, for: session.id) }
        )) {
            Image(systemName: "slash.circle")
                .tag(TabColorMark?.none)
                .help("No color")
                .accessibilityLabel("No color")
            ForEach(TabColorMark.allCases) { mark in
                Image(systemName: "circle.fill")
                    .tint(mark.color)
                    .tag(TabColorMark?.some(mark))
                    .help(mark.label)
                    .accessibilityLabel(mark.label)
            }
        }
        .pickerStyle(.palette)
        .controlSize(.small)
    }
}
