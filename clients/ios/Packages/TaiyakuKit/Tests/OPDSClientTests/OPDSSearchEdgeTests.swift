import Foundation
import TestSupport
import Testing
@testable import OPDSClient

@Suite(.timeLimit(.minutes(1)))
struct OPDSSearchEdgeTests {
    @Test func aSearchWithoutAUsableAddressIsAnError() async throws {
        let server = StubServer([:])
        defer { server.stop() }
        let template = "https://[x/?q={searchTerms}"
        await #expect(throws: OPDSError.invalidURL(template)) {
            try await OPDSAdapter(session: server.session).search("dogs", template: template, authHeader: nil)
        }
    }
}
