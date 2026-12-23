import Foundation
import TempleCore

// Enrichment's two queries (docs/designs/remote-ssh.md sections 6 and 12,
// phase 2): `locate` finds the transcript files named for ids Temple already
// has rows for, and `read` takes one file's bytes. Both are fixed scripts
// with positional arguments, run like every query (the short bootstrap on
// the command line, the program on stdin). Nothing here lists a session
// Temple has no row for: every `find` is narrowed to the requested ids.
//
// Paths come back hex-encoded, file bytes length-framed, and every answer
// ends with `done` and nothing after it; anything else is not an answer.

/// A path on a host, as the host's kernel names it: its UTF-8 bytes, and
/// equal, hashed and ordered by those bytes alone. Swift's `String` is equal
/// under Unicode canonical equivalence, so a precomposed and a decomposed
/// spelling, two different files on a Linux host, would be one key, one
/// root or one cache entry. Every remote root, hint, Codex home and
/// transcript path key in this module is one of these; a `String` is made
/// from it only to display it, to build a script argument (whose bytes are
/// these), or to hand a locator to the engine.
public struct RemotePath: Hashable, Comparable, Sendable, CustomStringConvertible, ExpressibleByStringLiteral {
    public let bytes: [UInt8]
    public init(_ text: String) { bytes = Array(text.utf8) }
    public init(stringLiteral text: String) { self.init(text) }
    init(bytes: [UInt8]) { self.bytes = bytes }
    /// Lossless: Swift keeps a string's scalars as they were given, so its
    /// UTF-8 is these bytes again.
    public var string: String { String(decoding: bytes, as: UTF8.self) }
    public var description: String { string }
    public var isEmpty: Bool { bytes.isEmpty }
    public var isAbsolute: Bool { bytes.first == UInt8(ascii: "/") }
    public static func < (lhs: RemotePath, rhs: RemotePath) -> Bool { lhs.bytes.lexicographicallyPrecedes(rhs.bytes) }
    func hasPrefix(_ other: RemotePath) -> Bool { bytes.starts(with: other.bytes) }
    func appending(_ suffix: String) -> RemotePath { RemotePath(bytes: bytes + Array(suffix.utf8)) }
}

/// Where one agent keeps its transcripts on a host, as Temple knows it: the
/// agent's root variable (`CLAUDE_CONFIG_DIR`, `CODEX_HOME`) set (absolute,
/// or relative to `base`, the folder the agent ran in) or unset (the
/// agent's default under `$HOME`). The host resolves and canonicalizes it
/// (`pwd -P`, with a sentinel, so a name ending in a newline keeps it).
/// Equal and hashed by bytes (`RemotePath`): two roots the host keeps apart
/// are two groups, searched apart.
public struct RemoteTranscriptRoot: Sendable, Hashable {
    public let state: String
    public let value: RemotePath
    public let base: RemotePath

    /// Nil when Temple doesn't know the root: the variable couldn't be read,
    /// it is set to the empty string (how the agent reads that is not
    /// established), or it is relative with no folder to resolve it
    /// against. Never a guess.
    public init?(_ variable: RemoteEnvironment.Variable?, base: String?) {
        let none = RemotePath(bytes: [])
        switch variable {
        case .unset?: (state, value, self.base) = ("unset", none, none)
        case .set(let configured)? where configured.isEmpty: return nil
        case .set(let configured)? where RemotePath(configured).isAbsolute: (state, value, self.base) = ("set", RemotePath(configured), none)
        case .set(let configured)?:
            guard let base, RemotePath(base).isAbsolute else { return nil }
            (state, value, self.base) = ("set", RemotePath(configured), RemotePath(base))
        case nil: return nil
        }
    }
}

enum RemoteTranscripts {
    /// Shell shared by both scripts: `gnu` (whether `find -printf` works),
    /// `temple_hex` (stdin as hex, as `od -An -tx1` prints it, spaces and
    /// newlines removed) and `temple_stat <path>` (size, modification time
    /// with its fraction, and inode, tab-separated, no newline; the same
    /// spelling in the listing and in a read, so the two agree exactly).
    /// A transcript that is a link, or not a regular file, is refused
    /// (status 2) here and marked so in a listing: a link's own stat says
    /// nothing about the file a read would take (its size, its growth), and
    /// no agent writes its transcript as one, so it is unreadable rather
    /// than followed.
    /// GNU `find` on Linux; BSD `stat -f` elsewhere (tested here, not an
    /// acceptance target); `stat -c` where there is neither, as on a
    /// busybox userland (Alpine), whose `find` has no `-printf` and whose
    /// `stat -f` reports on the filesystem. `sf` says which, decided once
    /// by what each answers for `/` (digits, or it is not that one), so
    /// the listing and every read stat a file the same way. `stat -c`
    /// gives whole seconds: a busybox host's signatures are coarser, never
    /// different between a listing and a read.
    ///
    /// `temple_decoded <path>` sets `decoded` to a compressed rollout's
    /// decoded size, or fails with why in `WHY`: the host's own `zstd` reads
    /// it, all of it, since only its exit status tells a file cut short from
    /// a short one. `temple_unzst` is then that file's bytes.
    static let common = "NOZSTD=" + RemoteQuoting.quote(noZstd) + "\nBADZST=" + RemoteQuoting.quote(badZstd) + "\n" + #"""
    NL='
    '
    TAB=$(printf '\t')
    set -f
    if find / -maxdepth 0 -printf '' >/dev/null 2>&1; then gnu=1; else gnu=; fi
    sf=
    if [ -z "$gnu" ]; then
      _t=$(stat -f '%z' / 2>/dev/null) && case $_t in ''|*[!0-9]*) ;; *) sf=bsd ;; esac
      [ -n "$sf" ] || { _t=$(stat -c '%s' / 2>/dev/null) && case $_t in ''|*[!0-9]*) ;; *) sf=c ;; esac; }
    fi
    temple_hex() { od -An -v -tx1 | tr -d ' \n'; }
    temple_stat() {
      [ -L "$1" ] && return 2
      [ -e "$1" ] && [ ! -f "$1" ] && return 2
      if [ -n "$gnu" ]; then find "$1" -maxdepth 0 -printf '%s\t%T@\t%i' 2>/dev/null
      elif [ "$sf" = c ]; then _s=$(stat -c "%s$TAB%Y$TAB%i" -- "$1" 2>/dev/null) || return 1; printf '%s' "$_s"
      else _s=$(stat -f '%z%t%Fm%t%i' -- "$1" 2>/dev/null) || return 1; printf '%s' "$_s"; fi
    }
    temple_gone() {
      [ -e "$1" ] || [ -L "$1" ] && return 1
      _d=${1%/*}; [ -n "$_d" ] || _d=/
      [ -d "$_d" ] && [ -x "$_d" ]
    }
    temple_unzst() { zstd -dcq "$1" 2>/dev/null; }
    temple_decoded() {
      command -v zstd >/dev/null 2>&1 || { WHY=$NOZSTD; return 1; }
      WHY=$BADZST
      # The status is printed before the count: `wc` waits for the pipe's end.
      set -- $({ { temple_unzst "$1"; printf '%s ' "$?" >&3; } | wc -c >&3; } 3>&1)
      [ $# -eq 2 ] && [ "$1" = 0 ] || return 1
      case $2 in *[!0-9]*) return 1 ;; esac
      decoded=$2
    }
    """#

    /// Why a compressed rollout on a host can't be read.
    static let noZstd = "it is compressed, and there is no zstd command on that machine to unpack it; install zstd there and try again"
    static let badZstd = ZstdError.unreadable

    /// Arguments: groups of five (`agent state value base ids`, `ids` the
    /// requested ids separated by spaces), then `--`, then hint paths. The
    /// store folder is followed when it is a link (`find -H`, as the local
    /// store resolves its root); files inside it are stat'ed as they are,
    /// as a read stats them. Codex names match in any case, plain or
    /// compressed, as `CodexFormat.name` reads them.
    /// Per group, in order: `root<TAB><i><TAB>ok<TAB><hex canonical root>`
    /// and `list<TAB><i><TAB><hex>` (the matching files as NUL-terminated
    /// `type<TAB>size<TAB>mtime<TAB>inode<TAB>path` records, then `S<find's
    /// status>`), or `root<TAB><i><TAB>none` (nothing there) or `failed`
    /// or `unknown`; a root whose sessions folder isn't there adds
    /// `nostore<TAB><i>` after its (empty) listing. Per hint: `hint<TAB><hex path><TAB>ok<TAB><stat>`,
    /// `missing` or `unreadable`. Then `done`.
    static let locateScript = common + "\n" + #"""
    temple_find() {
      _ag=$1; _p=$2; _ids=$3; set --
      for _n in $_ids; do
        case $_ag in
          claude) set -- "$@" -o -name "$_n.jsonl" ;;
          antigravity) set -- "$@" -o -name "$_n.db" -o -name "$_n.db-wal" ;;
          *) set -- "$@" -o -iname "rollout-*-$_n.jsonl" -o -iname "rollout-*-${_n}_*.jsonl" \
               -o -iname "rollout-*-$_n.jsonl.zst" -o -iname "rollout-*-${_n}_*.jsonl.zst" ;;
        esac
      done
      [ $# -gt 0 ] || return 0
      shift
      case $_ag in
        claude) set -- "$_p" -mindepth 2 -maxdepth 2 \( "$@" \) ;;
        antigravity) set -- "$_p" -mindepth 1 -maxdepth 1 \( "$@" \) ;;
        *) set -- "$_p" \( "$@" \) ;;
      esac
      if [ -n "$gnu" ]; then find -H "$@" -printf '%y\t%s\t%T@\t%i\t%p\0' 2>/dev/null
      else find -H "$@" -exec sh -c 'm=$1; shift; T=$(printf "\t"); for f; do if [ -L "$f" ]; then y=l; elif [ -f "$f" ]; then y=f; else y=o; fi; if [ "$m" = c ]; then s=$(stat -c "%s$T%Y$T%i" -- "$f") || exit 1; else s=$(stat -f "%z%t%Fm%t%i" -- "$f") || exit 1; fi; printf "%s\t%s\t%s\0" "$y" "$s" "$f"; done' temple-stat "$sf" {} + 2>/dev/null
      fi
    }
    i=0
    while [ $# -ge 5 ] && [ "$1" != -- ]; do
      ag=$1; st=$2; v=$3; b=$4; ids=$5; shift 5
      case $ag in
        claude) def=.claude; sub=projects ;;
        antigravity) def='.gemini/antigravity-cli'; sub=conversations ;;
        *) def=.codex; sub=sessions ;;
      esac
      d=
      case $st in
        set) case $v in /*) d=$v ;; *) [ -n "$b" ] && d=$b/$v ;; esac ;;
        unset) d=$HOME/$def ;;
      esac
      if [ -z "$d" ]; then printf 'root\t%s\tunknown\n' "$i"
      elif [ ! -e "$d" ] && [ ! -L "$d" ]; then printf 'root\t%s\tnone\n' "$i"
      elif h=$(cd -- "$d" 2>/dev/null && pwd -P && printf x); then
        h=${h%x}; h=${h%"$NL"}
        printf 'root\t%s\tok\t%s\n' "$i" "$(printf '%s' "$h" | temple_hex)"
        case $h in /) p=/$sub ;; *) p=$h/$sub ;; esac
        if [ ! -e "$p" ] && [ ! -L "$p" ]; then
          printf 'list\t%s\t%s\n' "$i" "$(printf 'S0' | temple_hex)"
          printf 'nostore\t%s\n' "$i"
        else
          printf 'list\t%s\t%s\n' "$i" "$( (temple_find "$ag" "$p" "$ids"; printf 'S%s' "$?") | temple_hex)"
        fi
      else printf 'root\t%s\tfailed\n' "$i"
      fi
      i=$((i+1))
    done
    [ "$1" = -- ] && shift
    for f; do
      x=$(printf '%s' "$f" | temple_hex)
      if s=$(temple_stat "$f"); then printf 'hint\t%s\tok\t%s\n' "$x" "$s"
      elif temple_gone "$f"; then printf 'hint\t%s\tmissing\n' "$x"
      else printf 'hint\t%s\tunreadable\n' "$x"; fi
    done
    printf 'done\n'
    """#

    /// Arguments `path head tailFrom facts home id`. Prints the opening
    /// `stat<TAB>…` line, for a compressed rollout `decoded<TAB><n>` (its
    /// decoded size: every byte and count after it is of the decoded
    /// transcript), the first `head` bytes (`head<TAB><n>`, the
    /// bytes, `\nend`), when `facts` is 1 and the file is longer than
    /// `tailFrom` the last `min(tailFrom, size - tailFrom)` bytes (`tail`,
    /// framed the same way), when `home` is set every line of the agent's
    /// shared inputs there that contains `id` (`shared<TAB><name><TAB><n>`,
    /// framed; `shared<TAB><name><TAB>absent` for a file that isn't
    /// there), the closing stat, then `done`. Or `missing`, or
    /// `unreadable<TAB><why>`, at any point instead (then nothing more).
    /// Bytes go through a private temp file, so each frame's length is the
    /// length of exactly what follows it, and nothing is printed past
    /// `budget` bytes of bodies: a session whose bytes would pass it ends
    /// with `unreadable` (that session's, never the host's).
    static let readScript = common + "\n" + #"""
    f=$1; hb=$2; w=$3; facts=$4; home=$5; id=$6; budget=$7; used=0
    over() { printf 'unreadable\tthis session is larger than Temple reads (at its %s): %s bytes in all, limit %s\n' "$1" "$2" "$budget"; exit 0; }
    t=$(umask 077; mktemp "${TMPDIR:-/tmp}/temple-read.XXXXXX" 2>/dev/null) || { printf 'unreadable\tno temporary file on the host\n'; exit 0; }
    trap 'rm -f "$t"' EXIT
    trap 'exit 1' HUP INT TERM
    frame() {
      _n=$(wc -c < "$t" | tr -d ' ')
      used=$((used + _n)); [ "$used" -le "$budget" ] || over "$2" "$used"
      printf '%s\t%s\n' "$1" "$_n"; cat "$t"; printf '\nend\n'
    }
    stamp() {
      if s=$(temple_stat "$f"); then printf 'stat\t%s\n' "$s"; size=${s%%"$TAB"*}
      elif temple_gone "$f"; then printf 'missing\n'; exit 0
      else printf 'unreadable\tthe file cannot be examined\n'; exit 0; fi
    }
    stamp
    z=; length=$size
    case $f in *.jsonl.zst)
      temple_decoded "$f" || { printf 'unreadable\t%s\n' "$WHY"; exit 0; }
      z=1; length=$decoded; printf 'decoded\t%s\n' "$length" ;;
    esac
    ends() { if [ -n "$z" ]; then temple_unzst "$f" | "$1" -c "$2"; else "$1" -c "$2" -- "$f"; fi; }
    ends head "$hb" > "$t" 2>/dev/null || { printf 'unreadable\tthe file cannot be read\n'; exit 0; }
    frame head "transcript bytes"
    if [ "$facts" = 1 ] && [ "$length" -gt "$w" ]; then
      tb=$((length - w)); [ "$tb" -gt "$w" ] && tb=$w
      ends tail "$tb" > "$t" 2>/dev/null || { printf 'unreadable\tthe file cannot be read\n'; exit 0; }
      frame tail "transcript bytes"
    fi
    if [ "$facts" = 1 ] && [ -n "$home" ]; then
      for n in history.jsonl session_index.jsonl; do
        g=$home/$n
        if [ ! -e "$g" ] && [ ! -L "$g" ]; then printf 'shared\t%s\tabsent\n' "$n"; continue; fi
        grep -F -e "$id" -- "$g" > "$t" 2>/dev/null
        [ $? -le 1 ] || { printf 'unreadable\t%s cannot be read\n' "$n"; exit 0; }
        frame "shared$TAB$n" "lines in $n"
      done
    fi
    stamp
    printf 'done\n'
    """#

    /// What one read may print in bodies: well inside the per-stream cap
    /// (`ProcessRunner.limit`), past a 1 MiB head and a 64 KiB tail.
    static let responseBudget = 6 << 20

    static let locateDeadline: TimeInterval = 20
    static let readDeadline: TimeInterval = 20

    // MARK: Parsing

    enum RootOutcome: Equatable {
        case ok(RemotePath)
        case none, failed, unknown
    }

    struct Listed: Equatable {
        let path: RemotePath
        /// Present for a regular file; unreadable for a link or anything else.
        let stat: CandidateStat
    }

    enum ListOutcome: Equatable {
        case files([Listed])
        /// `find` reported a failure: nothing of its listing is used.
        case failed
    }

    struct LocateAnswer: Equatable {
        var roots: [Int: RootOutcome] = [:]
        /// Per group with a root: its files, or a listing that failed.
        var lists: [Int: ListOutcome] = [:]
        var hints: [RemotePath: CandidateStat] = [:]
        /// Groups whose root was there and its sessions folder was not: an
        /// empty listing that searched nothing (Open by id's lookup says
        /// "can't tell", never "not found"; the engine reads it as before).
        var noStore: Set<Int> = []
    }

    /// Strict: every line known, every group answered once, `done` last
    /// with nothing after it. Nil for anything else.
    static func parseLocate(_ data: Data, groups: Int) -> LocateAnswer? {
        guard let text = String(data: data, encoding: .utf8), text.hasSuffix("done\n") else { return nil }
        var answer = LocateAnswer()
        var lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.last == "done" else { return nil }
        lines.removeLast()
        for line in lines {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "root":
                guard fields.count >= 3, let index = Int(fields[1]), (0..<groups).contains(index),
                      answer.roots[index] == nil else { return nil }
                switch (fields[2], fields.count) {
                case ("ok", 4):
                    guard let root = utf8Path(fields[3]), root.isAbsolute else { return nil }
                    answer.roots[index] = .ok(root)
                case ("none", 3): answer.roots[index] = RootOutcome.none
                case ("failed", 3): answer.roots[index] = .failed
                case ("unknown", 3): answer.roots[index] = .unknown
                default: return nil
                }
            case "list":
                guard fields.count == 3, let index = Int(fields[1]), case .ok? = answer.roots[index],
                      answer.lists[index] == nil, let bytes = hexBytes(fields[2]),
                      let listed = listing(bytes) else { return nil }
                answer.lists[index] = listed
            case "nostore":
                guard fields.count == 2, let index = Int(fields[1]), case .ok? = answer.roots[index],
                      answer.lists[index] != nil, answer.noStore.insert(index).inserted else { return nil }
            case "hint":
                guard fields.count >= 3, let path = utf8Path(fields[1]) else { return nil }
                switch (fields[2], fields.count) {
                case ("ok", 6):
                    guard let signature = signature(fields[3...5].joined(separator: "\t")) else { return nil }
                    answer.hints[path] = .present(signature)
                case ("missing", 3): answer.hints[path] = .missing
                case ("unreadable", 3): answer.hints[path] = .unreadable
                default: return nil
                }
            default:
                return nil
            }
        }
        // Every group answered, and every root that was found listed.
        guard answer.roots.count == groups else { return nil }
        for (index, root) in answer.roots {
            if case .ok = root, answer.lists[index] == nil { return nil }
        }
        return answer
    }

    /// The NUL-terminated records and the trailing `S<status>`: the files,
    /// or `.failed` for a valid listing whose `find` reported a failure (a
    /// partial listing is not used). Nil when the bytes are not that shape
    /// at all: malformed, which the caller treats as a transport failure.
    /// A record whose path is not UTF-8 is well formed but can't name a
    /// locator: it is passed over.
    static func listing(_ bytes: Data) -> ListOutcome? {
        let parts = bytes.split(separator: 0, omittingEmptySubsequences: false)
        guard let last = parts.last, last.first == UInt8(ascii: "S"), last.count > 1,
              last.dropFirst().allSatisfy({ (0x30...0x39).contains($0) }),
              let status = Int(String(decoding: last.dropFirst(), as: UTF8.self)) else { return nil }
        var files: [Listed] = []
        for record in parts.dropLast() {
            let fields = record.split(separator: 0x09, maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, fields[0].count == 1, fields[4].first == UInt8(ascii: "/"),
                  let signature = signature(String(decoding: Data(fields[1..<4].joined(separator: [0x09])), as: UTF8.self))
            else { return nil }
            guard String(data: Data(fields[4]), encoding: .utf8) != nil else { continue }
            files.append(Listed(path: RemotePath(bytes: Array(fields[4])), stat: fields[0].first == UInt8(ascii: "f") ? .present(signature) : .unreadable))
        }
        return status == 0 ? .files(files) : .failed
    }

    /// `size<TAB>mtime<TAB>inode`, as `temple_stat` prints it.
    static func signature(_ text: String) -> TranscriptSignature? {
        let fields = text.split(separator: "\t", omittingEmptySubsequences: false)
        guard fields.count == 3, let size = Int(fields[0]), size >= 0,
              let seconds = Double(fields[1]), seconds.isFinite, let inode = UInt64(fields[2]) else { return nil }
        return TranscriptSignature(modifiedAt: Date(timeIntervalSince1970: seconds), size: size, identity: inode)
    }

    /// A hex-framed path whose bytes are valid UTF-8, kept as those bytes.
    static func utf8Path(_ hex: String) -> RemotePath? {
        guard let bytes = hexBytes(hex), String(data: bytes, encoding: .utf8) != nil else { return nil }
        return RemotePath(bytes: Array(bytes))
    }

    static func hexBytes(_ text: String) -> Data? {
        func nibble(_ digit: UInt8) -> UInt8? {
            switch digit {
            case 0x30...0x39: digit - 0x30
            case 0x61...0x66: digit - 0x61 + 10
            case 0x41...0x46: digit - 0x41 + 10
            default: nil
            }
        }
        let digits = Array(text.utf8)
        guard digits.count % 2 == 0 else { return nil }
        var bytes = Data(capacity: digits.count / 2)
        var index = 0
        while index < digits.count {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else { return nil }
            bytes.append(high << 4 | low)
            index += 2
        }
        return bytes
    }

    enum ReadAnswer: Equatable {
        case missing
        case unreadable(String)
        case bytes(ReadBytes)
    }

    struct ReadBytes: Equatable {
        var opening: TranscriptSignature
        /// A compressed rollout's decoded size; nil for a plain file.
        var decoded: Int?
        var head: Data
        var tail: Data?
        /// Present inputs only (an absent one is not a key).
        var shared: [String: Data]
        var closing: TranscriptSignature
        /// How many bytes the transcript has, `head` and `tail` being parts
        /// of them; the signatures are the file's own.
        var length: Int { decoded ?? closing.size }
    }

    /// Strict: the shape `readScript` prints and nothing else, `done` last.
    static func parseRead(_ data: Data) -> ReadAnswer? {
        var index = data.startIndex
        func line() -> String? {
            guard let newline = data[index...].firstIndex(of: 0x0a),
                  let text = String(data: data[index..<newline], encoding: .utf8) else { return nil }
            index = data.index(after: newline)
            return text
        }
        let end = Data("\nend\n".utf8)
        func body(_ count: Int) -> Data? {
            // By subtraction: a length near Int.max must not overflow.
            let remaining = data.distance(from: index, to: data.endIndex)
            guard count >= 0, remaining >= end.count, count <= remaining - end.count else { return nil }
            let bodyEnd = data.index(index, offsetBy: count)
            guard data[bodyEnd..<data.index(bodyEnd, offsetBy: end.count)].elementsEqual(end) else { return nil }
            defer { index = data.index(bodyEnd, offsetBy: end.count) }
            return Data(data[index..<bodyEnd])
        }
        func terminal(_ text: String) -> ReadAnswer? {
            guard index == data.endIndex else { return nil }
            if text == "missing" { return .missing }
            if text.hasPrefix("unreadable\t") { return .unreadable(String(text.dropFirst("unreadable\t".count))) }
            return nil
        }
        guard let first = line() else { return nil }
        guard first.hasPrefix("stat\t") else { return terminal(first) }
        guard let opening = signature(String(first.dropFirst(5))) else { return nil }
        var decoded: Int?, head: Data?, tail: Data?, shared: [String: Data] = [:], absent: Set<String> = []
        while let next = line() {
            let fields = next.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            switch fields.first {
            case "decoded" where fields.count == 2 && head == nil && decoded == nil:
                guard let count = Int(fields[1]), count >= 0 else { return nil }
                decoded = count
            case "head" where fields.count == 2 && head == nil:
                guard let count = Int(fields[1]), let bytes = body(count) else { return nil }
                head = bytes
            case "tail" where fields.count == 2 && head != nil && tail == nil && shared.isEmpty && absent.isEmpty:
                guard let count = Int(fields[1]), let bytes = body(count) else { return nil }
                tail = bytes
            case "shared" where fields.count == 3 && head != nil:
                let name = fields[1]
                guard CodexFormat().sharedInputs.contains(name), shared[name] == nil, !absent.contains(name) else { return nil }
                if fields[2] == "absent" { absent.insert(name); continue }
                guard let count = Int(fields[2]), let bytes = body(count) else { return nil }
                shared[name] = bytes
            case "stat" where fields.count == 4 && head != nil:
                guard let closing = signature(fields[1...3].joined(separator: "\t")), line() == "done",
                      index == data.endIndex, let head else { return nil }
                return .bytes(ReadBytes(opening: opening, decoded: decoded, head: head, tail: tail, shared: shared, closing: closing))
            default:
                return terminal(next)
            }
        }
        return nil
    }

    // MARK: Identity, as the local store reads it

    /// The identity verdict from the first `head.count` bytes of a file of
    /// `size` bytes, read under `scan` exactly as the local store reads it
    /// (`StoreIO.identity`), and how many of those bytes it used. Nil when
    /// the head is too short to decide what a full scan would (read more).
    /// Throws `.unreadable` for a header line longer than its cap.
    static func identity(_ format: any TranscriptFormat, head: Data, size: Int, expecting id: String) throws
        -> (verdict: TranscriptVerification, bytesRead: Int)? {
        let whole = head.count >= size
        switch format.identityScan {
        case .firstLine(let maxBytes):
            let window = head.prefix(maxBytes)
            if let newline = window.firstIndex(of: 0x0a) {
                let line = Data(window[..<newline])
                return (format.identity(lines: [line], expecting: id), line.count + 1)
            }
            // No newline inside the cap: the whole file when it ended first,
            // corrupt when the cap came first.
            if window.count < maxBytes {
                guard whole else { return nil }
                return (format.identity(lines: [Data(window)], expecting: id), window.count + 1)
            }
            throw TranscriptReadError.unreadable("the transcript's header line is longer than \(maxBytes) bytes")
        case .lines(let maxBytes):
            let window = head.prefix(maxBytes)
            let reachedEnd = whole && head.count <= maxBytes
            var lines: [Data] = []
            var start = window.startIndex
            while let newline = window[start...].firstIndex(of: 0x0a) {
                lines.append(Data(window[start..<newline]))
                start = window.index(after: newline)
            }
            if reachedEnd, start < window.endIndex { lines.append(Data(window[start...])) }
            let verdict = format.identity(lines: lines, expecting: id)
            // Undecided on a head shorter than the scan: a full scan may decide.
            if verdict == .incomplete, !whole, window.count < maxBytes { return nil }
            return (verdict, window.count)
        }
    }
}
