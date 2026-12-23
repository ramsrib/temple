import Darwin
import Foundation

/// Bringing back an agent that suspended itself (ADR-064).
///
/// ⌃Z in Claude Code and Antigravity puts the terminal back in line mode,
/// stops the agent, and draws again on SIGCONT: a shell's `fg`. A tab has
/// no shell. The stop never happens either (the system drops SIGTSTP for a
/// process group with no parent in its session to resume it), so the agent
/// runs on, waiting for a signal nobody sends.
public enum SuspendedAgent {
    /// One look at the agent's terminal: in line mode, which no agent's UI
    /// runs in, its foreground group is sent SIGCONT. True when it was sent.
    /// The group, not the pid alone: the command may be a script that runs
    /// the agent. Only for the moment after a ⌃Z: a program that handles
    /// SIGCONT may redraw on it even if it never suspended.
    @discardableResult
    public static func resume(_ pid: pid_t) -> Bool {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return false }
        let group = pid_t(bitPattern: info.pbi_pgid)
        // Only the group that has the terminal, and never Temple's own.
        guard group > 1, group == pid_t(bitPattern: info.e_tpgid), group != getpgrp(),
              let name = devname(dev_t(bitPattern: info.e_tdev), S_IFCHR) else { return false }
        let terminal = open("/dev/" + String(cString: name), O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard terminal >= 0 else { return false }
        defer { close(terminal) }
        var modes = termios()
        guard tcgetattr(terminal, &modes) == 0, modes.c_lflag & tcflag_t(ICANON) != 0 else { return false }
        return kill(-group, SIGCONT) == 0
    }
}
