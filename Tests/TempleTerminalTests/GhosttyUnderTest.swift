import Foundation
import XCTest
@testable import TempleTerminal

extension GhosttyApp {
    /// The process-wide runtime, as every test in this target reaches it.
    ///
    /// libghostty reads `GHOSTTY_RESOURCES_DIR` once, in `ghostty_init`, so
    /// the checkout's resources (T7: its themes, terminfo, shell integration)
    /// must be named before whichever test class runs first starts it.
    static let underTest: GhosttyApp = {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TempleTerminalTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // repo root
        GhosttyResources.configure(devCheckoutRoot: repoRoot)
        return .shared
    }()
}

final class GhosttyUnderTestTests: XCTestCase {
    /// A class that starts the runtime by itself passes alone and breaks
    /// another class's theme lookups when it happens to run first.
    func testEveryTestReachesTheRuntimeThroughUnderTest() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let direct = "GhosttyApp" + ".shared"
        for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            for (index, line) in try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n").enumerated()
            where line.contains(direct) && !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                XCTFail("""
                    \(file.lastPathComponent):\(index + 1) starts libghostty without its resources: use \
                    GhosttyApp.underTest, which names GHOSTTY_RESOURCES_DIR before the one ghostty_init reads it.
                    """)
            }
        }
    }
}
