import TempleCore
import TempleLocalHost

/// The one place TempleUI names `TempleLocalHost`: this Mac's entry in the
/// registry. Everything else in the app reaches local transcripts through
/// `HostRegistry` and the `HostSessionSource` seam, so a remote host is
/// another entry here, not a change anywhere else.
/// (`ModuleBoundaryTests` asserts that this file and templectl are the only
/// importers.)
extension HostRegistry {
    /// This Mac, launched by `localLauncher`. The registry is the one owner
    /// of the local source: nothing else in the app constructs one.
    @MainActor public init(localLauncher: (any HostLauncher)? = nil) {
        self.init(entries: [Entry(source: LocalSessionSource(), launcher: localLauncher ?? LocalHostLauncher())])
    }
}

extension LocalHostLauncher {
    /// The commands an agent on this Mac has running under it (Restart's
    /// question, Mentes 339281ee).
    /// Nil when the process table couldn't be read.
    public nonisolated static func runningCommands(under pid: Int32) -> [String]? {
        ProcessTree.descendants(of: pid).map { BackgroundCommands.under(pid, in: $0) }
    }

    /// Whether a session is already running on this Mac outside `tabs`, this
    /// Temple's own agents (ADR-069).
    public nonisolated static func runningCheck(_ agent: Agent, sessionID: String, tabs: Set<Int32>) -> RunningCheck {
        LocalRunningCheck.run(agent: agent, sessionID: sessionID, tabs: tabs)
    }

    /// Continues an agent on this Mac that suspended itself (⌃Z); true when
    /// it was found suspended (ADR-064).
    public nonisolated static func resumeSuspended(_ pid: Int32) -> Bool {
        SuspendedAgent.resume(pid)
    }

    /// This Mac's folder evidence, the one implementation the local session
    /// source also uses (`LocalFolderEvidence`): `.missing` only for a folder
    /// provably gone on a mounted volume; an unplugged drive, a leftover
    /// mount point or a dangling symlink on the way is `.unknown`.
    public nonisolated static func statEvidence(_ path: String) -> DirectoryEvidence {
        LocalFolderEvidence.evidence(path)
    }
}
