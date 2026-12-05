import Darwin
import Foundation
import TempleCore

public enum ProcessTree {
    /// Every process under `root` (children, theirs, and so on), with
    /// their arguments; empty when it has none, nil when the table can't be
    /// read (which says nothing about what runs).
    public static func descendants(of root: pid_t) -> [ProcessEntry]? {
        guard root > 0, let table = processTable() else { return nil }
        var children: [pid_t: [pid_t]] = [:]
        for entry in table where entry.pid != entry.parent { children[entry.parent, default: []].append(entry.pid) }
        var found: [ProcessEntry] = []
        var queue = [root]
        var seen: Set<pid_t> = [root]
        while !queue.isEmpty {
            let parent = queue.removeFirst()
            for child in (children[parent] ?? []).sorted() where seen.insert(child).inserted {
                found.append(ProcessEntry(pid: child, parent: parent, arguments: arguments(of: child)))
                queue.append(child)
            }
        }
        return found
    }

    /// pid, parent and name of every process.
    static func processTable() -> [(pid: pid_t, parent: pid_t, name: String)]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        // Room for processes started between the two calls.
        size += size / 8
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride)
        guard procs.withUnsafeMutableBytes({ sysctl(&mib, 4, $0.baseAddress, &size, nil, 0) }) == 0 else { return nil }
        return procs.prefix(size / stride).map { proc in
            var comm = proc.kp_proc.p_comm
            let name = withUnsafeBytes(of: &comm) { raw in String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self) }
            return (proc.kp_proc.p_pid, proc.kp_eproc.e_ppid, name)
        }
    }

    /// The process's argv (KERN_PROCARGS2: argc, the executable path, then
    /// the arguments, each NUL-terminated).
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var index = MemoryLayout<Int32>.size
        // The executable path, then padding NULs.
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var arguments: [String] = []
        while arguments.count < argc, index < size {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            arguments.append(String(decoding: buffer[start..<index], as: UTF8.self))
            index += 1
        }
        return arguments
    }
}
