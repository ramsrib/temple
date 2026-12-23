import Foundation

/// Which machine a host is, and which start of it: what an agent was
/// started under. An agent never outlives the boot it ran in, so the same
/// machine on another boot proves the agent ended (ADR-068).
///
/// Both halves are needed. An alias pointed at another machine, or one of
/// several login nodes that share a home, is another boot too, and the
/// agent may be running where it was: that is not a restart.
public struct HostBoot: Sendable, Equatable {
    /// Linux: `/etc/machine-id` and the node name (a cloned disk keeps the
    /// id). macOS: the hardware's `IOPlatformUUID`.
    public var machine: String
    /// Linux: the kernel's `boot_id`. macOS: `kern.bootsessionuuid`. Never
    /// a boot time, which moves when the clock is set.
    public var boot: String

    /// Nil unless both are there and plain: half an identity proves nothing.
    public init?(machine: String, boot: String) {
        guard RemoteQuoting.isSafeToken(machine), RemoteQuoting.isSafeToken(boot) else { return nil }
        self.machine = machine; self.boot = boot
    }

    /// The same machine, started again since `earlier`.
    public func isRestart(of earlier: HostBoot) -> Bool {
        machine == earlier.machine && boot != earlier.boot
    }

    /// Shell: `temple_boot <root>` prints `<machine><TAB><boot>`, a half it
    /// can't read left empty. `root` is empty on a host (tests point it at
    /// a folder). Absolute paths only: ssh's PATH may lack `/usr/sbin`.
    static let function = #"""
    temple_boot() {
      _bm=; _bb=; _bk=$1/proc/sys/kernel/random/boot_id
      if [ -r "$_bk" ]; then
        IFS= read -r _bb < "$_bk" || :
        for _bf in "$1/etc/machine-id" "$1/var/lib/dbus/machine-id"; do
          [ -r "$_bf" ] || continue
          IFS= read -r _bm < "$_bf" || :
          [ -z "$_bm" ] || break
        done
        [ -z "$_bm" ] || _bm=$_bm.$(uname -n)
      elif [ -x /usr/sbin/sysctl ] && [ -x /usr/sbin/ioreg ]; then
        _bb=$(/usr/sbin/sysctl -n kern.bootsessionuuid 2>/dev/null)
        _bm=$(/usr/sbin/ioreg -rd1 -c IOPlatformExpertDevice 2>/dev/null | sed -n 's/.*"IOPlatformUUID" = "\([^"]*\)".*/\1/p')
      fi
      printf '%s\t%s' "$_bm" "$_bb"
    }
    """#

    static let script = function + "\n" + #"temple_boot "$1""#

    static let deadline: TimeInterval = 5

    /// The host's identity now; nil when it can't be read (no answer, or a
    /// system that has neither source).
    static func read(root: String = "", using exec: RemoteExec) async -> HostBoot? {
        guard let output = try? await exec.run(script: script, args: [root], deadline: deadline),
              output.reachedCommand, output.status == 0 else { return nil }
        return parse(output.stdout.split(separator: "\t", omittingEmptySubsequences: false).map(String.init))
    }

    /// The two fields, as the query and the pane's record print them.
    static func parse(_ fields: [String]) -> HostBoot? {
        guard fields.count == 2 else { return nil }
        return HostBoot(machine: fields[0], boot: fields[1].trimmingCharacters(in: .newlines))
    }
}
