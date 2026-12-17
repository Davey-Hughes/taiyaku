import Foundation
import Testing
@testable import AppUI

@Suite("Waiting for an EPUB download", .timeLimit(.minutes(1)))
struct EPUBDownloadWaiterTests {
    /// Starts a download and returns it once it has ended and has told its owner so.
    @MainActor
    private static func endedDownload(
        _ operation: @escaping @Sendable () async throws -> URL
    ) async throws -> InFlightEPUBCacheDownload {
        var hasEnded = false
        let download = InFlightEPUBCacheDownload(onComplete: { _ in hasEnded = true }, operation: operation)
        while !hasEnded {
            try await Task.sleep(for: .milliseconds(5))
        }
        return download
    }

    @Test("The caller that starts a download gets its file, even when the download ends first")
    @MainActor
    func downloadEndsBeforeItsCallerWaits() async throws {
        let file = URL(fileURLWithPath: "/book.epub")
        let download = try await Self.endedDownload { file }
        #expect(try await download.awaitResult(waiterID: download.starterID) == file)
        #expect(download.activeWaiterCount == 0)
        #expect(download.reserveWaiter() == nil, "A later caller starts a download of its own")
    }

    @Test("The caller that starts a download learns why it failed, even when it fails first")
    @MainActor
    func downloadFailsBeforeItsCallerWaits() async throws {
        let download = try await Self.endedDownload { throw URLError(.notConnectedToInternet) }
        await #expect(throws: URLError(.notConnectedToInternet)) {
            try await download.awaitResult(waiterID: download.starterID)
        }
    }

    @Test("A download ends when the caller that started it gives up, and no one else waits")
    @MainActor
    func starterGivesUp() async throws {
        let download = InFlightEPUBCacheDownload(onComplete: { _ in }, operation: {
            try await Task.sleep(for: .seconds(600))
            return URL(fileURLWithPath: "/book.epub")
        })
        let other = try #require(download.reserveWaiter())
        let starter = Task { try await download.awaitResult(waiterID: download.starterID) }
        let second = Task { try await download.awaitResult(waiterID: other) }
        starter.cancel()
        await #expect(throws: CancellationError.self) { try await starter.value }
        #expect(download.activeWaiterCount == 1)
        second.cancel()
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(download.reserveWaiter() == nil)
    }
}
