#if canImport(UIKit)
import DownloadEngine
import Foundation
import Storage
import Testing
import UIKit

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DownloadReturnTests {
    @Test("A download that iOS stopped in the background goes on when the app returns")
    func goesOnWhenTheAppReturns() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-return-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = StoppingTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: try .inMemory()), transport: transport, downloadsDirectory: directory
        )
        let address = try #require(URL(string: "https://books.example/harbour.cbz"))
        let id = try manager.enqueue(sourceID: "shelf", volumeID: "harbour", editionKey: "ja", remoteURL: address)

        // The return marks the running downloads of every manager in the process, until the app leaves again.
        defer { NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil) }
        // Without an await in between, so that nothing else in this process runs while the app counts as gone.
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        transport.stop(id, resumeData: Data("the first half".utf8))
        #expect(manager.record(for: id)?.state == .queued)
        #expect(transport.started.count == 1)

        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        #expect(manager.record(for: id)?.state == .downloading(bytesReceived: 0, totalBytes: nil))
        #expect(transport.started.map(\.resumeData) == [nil, Data("the first half".utf8)])
    }
}

/// Starts nothing, and stops a download as iOS does when the time in the background is over.
private final class StoppingTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var requests: [DownloadRequest] = []

    var started: [DownloadRequest] { lock.withLock { requests } }

    func stop(_ id: String, resumeData: Data) {
        let (handler, attempt) = lock.withLock { (handler, requests.last { $0.id == id }?.attempt ?? 0) }
        handler?(.suspended(id: id, attempt: attempt, resumeData: resumeData))
    }

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { self.handler = handler }
    }

    func startDownload(_ request: DownloadRequest) { lock.withLock { requests.append(request) } }
    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) { completion(nil) }
    func cancelDownload(id: String) {}
}
#endif
