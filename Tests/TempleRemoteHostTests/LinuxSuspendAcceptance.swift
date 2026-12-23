import Foundation
import XCTest
import TempleCore
@testable import TempleRemoteHost

/// ⌃Z under Temple's own tmux chain, on each box (opt-in,
/// `TEMPLE_REMOTE_ACCEPTANCE`; ADR-064): the pane runs a stand-in that
/// suspends itself on ⌃Z as Claude Code does (line mode, SIGTSTP to itself,
/// its UI back on SIGCONT), and must come back with nothing typed and
/// nothing of tmux's own shown over it. So must every way a terminal sends
/// ⌃⇧Z, a second press late in the first one's watch, and a held key, which
/// must not pile up watches.
extension LinuxAcceptanceTests {
    static let suspendHarness = #"""
    import os, pty, sys, time, select, subprocess, shlex
    head = sys.argv[1]
    sock = "temple-accept-susp-%d" % os.getpid()
    agent = r'''
    import os, signal, sys, termios, time, tty
    old = termios.tcgetattr(0); back = []
    signal.signal(signal.SIGCONT, lambda *a: back.append(1))
    tty.setraw(0); os.write(1, b"READY\r\n")
    while True:
        c = os.read(0, 64)
        if c in (b"\x1a", b"\x1b[122;6u", b"\x1b[90;6u"):
            termios.tcsetattr(0, termios.TCSADRAIN, old); os.write(1, b"SUSPENDED\n")
            os.kill(os.getpid(), signal.SIGTSTP)
            while not back: time.sleep(0.02)
            back.clear(); tty.setraw(0); os.write(1, b"RESUMED\r\n")
        elif c == b"q": break
        else: os.write(1, b"KEY-" + c + b"\r\n")
    '''
    pane = "exec python3 -c " + shlex.quote(agent)
    cmd = ["sh", "-c", 'exec tmux -L "$1" -f /dev/null ' + head + ' new-session -s x -c / "$2"', "sh", sock, pane]
    pid, fd = pty.fork()
    if pid == 0:
        os.environ["TERM"] = "xterm-256color"
        os.environ.pop("TMUX", None)
        os.execvp(cmd[0], cmd)
    seen = b""
    def until(text, limit):
        global seen
        end = time.time() + limit
        while text not in seen and time.time() < end:
            if select.select([fd], [], [], 0.1)[0]:
                try: seen += os.read(fd, 65536)
                except OSError: break
        return text in seen
    def say(name, ok): print("%s\t%s" % (name, "yes" if ok else "no"))
    say("ready", until(b"READY", 6))
    os.write(fd, b"\x1a")
    say("suspended", until(b"SUSPENDED", 3))
    say("resumed", until(b"RESUMED", 4))
    until(b"never", 2.5)
    def screen(): return subprocess.run(["tmux", "-L", sock, "capture-pane", "-p", "-t", "x"], capture_output=True).stdout
    for name, key in (("shift-r", b"\x1b[27;6;122~"), ("shift-R", b"\x1b[27;6;90~")):
        # Suspended or not (tmux before 3.5 sends nothing), the agent must
        # answer the next key, and must not be sent the key's name.
        until(b"never", 1); os.write(fd, key); until(b"never", 2)
        seen = b""; os.write(fd, name[-1:].encode())
        say(name, until(b"KEY-" + name[-1:].encode(), 3) and b"C-S" not in screen())
    until(b"never", 3); os.write(fd, b"\x1a"); until(b"never", 1.9); os.write(fd, b"\x1a"); until(b"never", 1.5)
    seen = b""; os.write(fd, b"a")
    say("again", until(b"KEY-a", 3))
    until(b"never", 3)
    for _ in range(40): os.write(fd, b"\x1a"); until(b"never", 0.04)
    ptty = subprocess.run(["tmux", "-L", sock, "display-message", "-p", "-t", "x", "#{pane_tty}"], capture_output=True, text=True).stdout.strip()
    args = subprocess.run(["ps", "-A", "-o", "ppid=", "-o", "args="], capture_output=True, text=True).stdout
    watches = [l for l in args.splitlines() if "sleep 0.1" in l and "stty -a < " + ptty + " " in l]
    say("held", 1 <= len(watches) <= 6)
    until(b"never", 3.5); seen = b""
    os.write(fd, b"k")
    say("typing", until(b"KEY-k", 3))
    mode = subprocess.run(["tmux", "-L", sock, "display-message", "-p", "-t", "x", "#{pane_in_mode}"], capture_output=True, text=True).stdout.strip()
    say("clean", mode == "0" and b"returned" not in seen)
    subprocess.run(["tmux", "-L", sock, "kill-server"], capture_output=True)
    try: os.remove("%s/tmux-%d/%s" % (os.environ.get("TMUX_TMPDIR", "/tmp"), os.getuid(), sock))
    except OSError: pass
    """#

    func testAnAgentSuspendedByControlZComesBackOnEachHost() async throws {
        guard !hosts.isEmpty else { throw XCTSkip("set TEMPLE_REMOTE_ACCEPTANCE=<alias>[,<alias>] to run") }
        for name in hosts {
            precondition(name.hasSuffix("-mentes"), "acceptance runs only against the -mentes agent accounts")
            let state = TempTree("acceptance-susp")
            let sessions = await RemoteSessions(record: .config(name), stateDirectory: state.url, sshPath: "/usr/bin/ssh",
                                                store: { try RemoteStateStore(directory: state.url) })
            let exec = try await sessions.queryExec()
            let output = try await exec.run(script: #"exec python3 -c "$1" "$2""#,
                                            args: [Self.suspendHarness, TmuxChain.head], deadline: 60)
            let lines = output.stdout.split(separator: "\n").map(String.init)
            print("== \(name): \(lines.joined(separator: " "))")
            XCTAssertEqual(lines, ["ready", "suspended", "resumed", "shift-r", "shift-R", "again", "held", "typing", "clean"].map { $0 + "\tyes" },
                           "\(name) \(output.stderr)")
        }
    }
}
