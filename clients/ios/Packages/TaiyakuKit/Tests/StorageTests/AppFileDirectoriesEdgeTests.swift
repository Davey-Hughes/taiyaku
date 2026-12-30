import Foundation
import Testing
@testable import Storage

@Suite(.timeLimit(.minutes(1)))
struct AppFileDirectoriesEdgeTests {
    /// The names are IDs that a server chose. An empty one, or one of dots, would put a file elsewhere.
    @Test func everyIDGetsAVisibleNameOfItsOwn() {
        let ids = ["", "_", ".", "..", "...", ".hidden", "_hidden", "a/b", "a_b"]
        let names = ids.map(AppFileDirectories.sanitizePathComponent)
        for name in names {
            #expect(!name.isEmpty)
            #expect(!name.hasPrefix("."))
            #expect(!name.contains("/"))
        }
        #expect(Set(names).count == ids.count)
    }
}
