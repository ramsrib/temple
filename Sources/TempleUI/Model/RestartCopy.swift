import Foundation
import TempleCore

/// Restart's words (Mentes 339281ee), cold-read per docs/copy-review.md.
enum RestartCopy {
    /// The tab's and the sidebar row's menu item.
    static func menuItem(_ agent: Agent) -> String { "Restart \(agent.displayName)" }

    static func title(_ agent: Agent) -> String { "Restart \(agent.displayName) in this tab?" }

    /// What a restart does, last in every question. On this Mac the agent
    /// starts with Temple's own environment, so only what it reads at start
    /// (its login, its settings) is new; on a host it gets the host's
    /// login-shell environment as it is now.
    static func what(_ agent: Agent, host: HostID) -> String {
        let name = agent.displayName
        if host.isLocal {
            return "Restarting stops \(name) and starts the same session again in this tab, "
                + "so it reads its saved login and settings afresh. Environment variables are not read again: a change in your shell profile doesn't reach it."
        }
        return "Restarting stops \(name) on \(host.rawValue) and starts the same session again in this tab, "
            + "with \(host.rawValue)'s environment as it is now: a login token changed since it started is picked up, for one."
    }

    /// Commands shown by name; the rest are counted.
    static let shownCommands = 5

    static func message(_ agent: Agent, working: Bool, mayBeWorking: Bool = false, commands: RunningCommands,
                        host: HostID) -> String {
        let name = agent.displayName
        var parts: [String] = []
        if working {
            parts.append("\(name) is still working. Restarting cuts off what it is doing. "
                         + "Whatever it was in the middle of will be lost, and you will need to ask it again.")
        } else if mayBeWorking {
            parts.append("\(name) may still be working: Temple connected to it a moment ago and can't tell yet. "
                         + "Restarting cuts off anything it is doing. "
                         + "Anything it was in the middle of will be lost, and you will need to ask it again.")
        }
        switch commands {
        case .found(let list) where !list.isEmpty:
            let lead = list.count == 1
                ? "\(name) started a command that is still running. Restarting may stop it too, depending on how it was started; "
                    + "if it keeps running, the restarted session can't see its output or stop it:"
                : "\(name) started \(list.count) commands that are still running. Restarting may stop them too, depending on how they were started; "
                    + "the restarted session can't see the output of any that keep running, or stop them:"
            var lines = list.prefix(shownCommands).map { "• " + $0 }
            if list.count > shownCommands { lines.append("and \(list.count - shownCommands) more") }
            parts.append(([lead] + lines).joined(separator: "\n"))
        case .found:
            break
        case .unknown(let reason) where host.isLocal:
            parts.append("Temple couldn't check whether \(name) has commands running: \(RemoteCopy.trimmed(reason)). "
                         + "Restarting may stop any commands \(name) started, depending on how they were started.")
        case .unknown(let reason):
            parts.append("Temple couldn't check what \(name) has running on \(host.rawValue): \(RemoteCopy.trimmed(reason)). "
                         + "Restarting needs to reach \(host.rawValue) too, so it may not work. If it can't, \(name) may still be running on \(host.rawValue). "
                         + "This tab will stay open, no longer connected to \(name), with a note that it couldn't be stopped.")
        }
        parts.append(what(agent, host: host))
        return parts.joined(separator: "\n\n")
    }

    /// Whether Restart is the question's default (Return) button: not when
    /// Temple couldn't look (on a host, the restart needs that host too),
    /// nor when it can't tell yet whether the agent is working.
    static func restartIsDefault(_ commands: RunningCommands, mayBeWorking: Bool = false) -> Bool {
        if mayBeWorking { return false }
        if case .unknown = commands { return false }
        return true
    }

    /// The running-sessions list's button and its tooltip.
    static let listButton = "Restart"
    static func listHelp(_ host: String) -> String {
        "Stop this session on \(host) and start it again there, with \(host)'s environment as it is now, "
            + "shown in a tab here (its open tab, if it has one)"
    }
}
