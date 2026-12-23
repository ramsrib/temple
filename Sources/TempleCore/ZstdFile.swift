import Darwin
import Foundation
import libzstd

/// Why a zstd file's bytes could not be had. Either way the reader has
/// nothing: what decoded before the failure is never handed on as if it
/// were the whole file.
public enum ZstdError: Error, Equatable, LocalizedError {
    /// The file ends inside a frame, or holds none (an empty file).
    case truncated
    /// Not zstd, or damaged: the library's own words.
    case corrupt(String)

    /// The words for both, here and for a host's file: a person can do
    /// nothing different about either.
    public static let unreadable = "its compressed file is incomplete or damaged"
    public var errorDescription: String? { Self.unreadable }
}

/// Reads zstd files, as Codex leaves its older rollouts (ADR-067). Streaming:
/// a rollout is tens of MB decoded and most reads want its two ends, so no
/// more than a window of it is ever held.
public enum ZstdFile {
    /// The decoded bytes in order, a piece at a time, until `body` returns
    /// false (then nothing past there was looked at) or the file ends. Reads
    /// from the descriptor's current position. A file that ends inside a
    /// frame throws `.truncated`, after its last piece.
    public static func decode(_ fd: Int32, _ body: (UnsafeRawBufferPointer) throws -> Bool) throws {
        guard let stream = ZSTD_createDStream() else { throw ZstdError.corrupt("no memory to decode it") }
        defer { ZSTD_freeDStream(stream) }
        let inputSize = ZSTD_DStreamInSize(), outputSize = ZSTD_DStreamOutSize()
        let input = UnsafeMutableRawPointer.allocate(byteCount: inputSize, alignment: 16)
        let output = UnsafeMutableRawPointer.allocate(byteCount: outputSize, alignment: 16)
        defer { input.deallocate(); output.deallocate() }
        // A frame's end is the only place a whole file can end.
        var atFrameEnd = false
        while true {
            let count = Darwin.read(fd, input, inputSize)
            if count < 0 {
                if errno == EINTR { continue }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if count == 0 { break }
            var source = ZSTD_inBuffer(src: input, size: count, pos: 0)
            var more = true
            while more {
                var target = ZSTD_outBuffer(dst: output, size: outputSize, pos: 0)
                let left = ZSTD_decompressStream(stream, &target, &source)
                if ZSTD_isError(left) != 0 { throw ZstdError.corrupt(String(cString: ZSTD_getErrorName(left))) }
                atFrameEnd = left == 0
                if target.pos > 0, try !body(UnsafeRawBufferPointer(start: output, count: target.pos)) { return }
                // A full output buffer may have more behind it, except at a
                // frame's end: asking again there would begin another frame.
                more = source.pos < source.size || (target.pos == outputSize && !atFrameEnd)
            }
        }
        guard atFrameEnd else { throw ZstdError.truncated }
    }

    /// The two ends of the decoded bytes and how many there are, in one pass
    /// over the whole file, so a file cut short always throws.
    public struct Ends: Equatable, Sendable {
        /// The first bytes, at most as many as asked for.
        public let head: Data
        /// The last bytes, at most as many as asked for; the two overlap in
        /// a file shorter than both together.
        public let tail: Data
        public let size: Int
    }

    public static func ends(_ fd: Int32, head headBytes: Int, tail tailBytes: Int) throws -> Ends {
        var head = Data(), tail = Data(), size = 0
        try decode(fd) { piece in
            size += piece.count
            if head.count < headBytes { head.append(contentsOf: piece.prefix(headBytes - head.count)) }
            if tailBytes > 0 {
                tail.append(contentsOf: piece.suffix(tailBytes))
                // Trimmed now and then, not at every piece.
                if tail.count > 2 * tailBytes + piece.count { tail = Data(tail.suffix(tailBytes)) }
            }
            return true
        }
        return Ends(head: head, tail: Data(tail.suffix(tailBytes)), size: size)
    }

    /// The first decoded bytes, at most `maxBytes`; fewer only for a file
    /// that is whole and shorter.
    public static func head(_ fd: Int32, maxBytes: Int) throws -> Data {
        var head = Data()
        guard maxBytes > 0 else { return head }
        try decode(fd) { piece in
            head.append(contentsOf: piece.prefix(maxBytes - head.count))
            return head.count < maxBytes
        }
        return head
    }

    /// Every decoded byte of the file at `url`.
    public static func contents(of url: URL) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        try decode(handle.fileDescriptor) { data.append(contentsOf: $0); return true }
        return data
    }
}
