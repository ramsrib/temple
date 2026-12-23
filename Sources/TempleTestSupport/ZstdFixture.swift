import Foundation
import libzstd

/// Zstd files for tests, made as Codex makes a compressed rollout: one frame
/// at level 3, no checksum.
public enum ZstdFixture {
    public static func compress(_ data: Data) -> Data {
        var out = Data(count: ZSTD_compressBound(data.count))
        let capacity = out.count
        let count = out.withUnsafeMutableBytes { target in
            data.withUnsafeBytes { ZSTD_compress(target.baseAddress, capacity, $0.baseAddress, $0.count, 3) }
        }
        precondition(ZSTD_isError(count) == 0, String(cString: ZSTD_getErrorName(count)))
        return Data(out.prefix(count))
    }
}
