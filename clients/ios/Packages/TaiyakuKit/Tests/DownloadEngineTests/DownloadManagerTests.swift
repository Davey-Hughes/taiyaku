import Foundation
import Testing
import ZIPFoundation
@testable import CoreModels
@testable import DownloadEngine
@testable import Storage

private final class HookTestTransport: DownloadTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var eventHandler: (@Sendable (DownloadTransportEvent) -> Void)?
    private var activeAttempts: [String: UInt64] = [:]

    func setEventHandler(_ handler: (@Sendable (DownloadTransportEvent) -> Void)?) {
        lock.withLock { eventHandler = handler }
    }

    func reconnectActiveDownloads(completion: @escaping @Sendable ([String]) -> Void) {
        completion([])
    }

    func startDownload(_ request: DownloadRequest) {
        lock.withLock { activeAttempts[request.id] = request.attempt }
    }

    func pauseDownload(id: String, completion: @escaping @Sendable (Data?) -> Void) {
        completion(nil)
    }

    func cancelDownload(id: String) {
        _ = lock.withLock { activeAttempts.removeValue(forKey: id) }
    }

    func emitFinished(id: String, temporaryFileURL: URL, statusCode: Int, mimeType: String?) {
        let (handler, attempt) = lock.withLock { (eventHandler, activeAttempts[id] ?? 0) }
        handler?(.finished(id: id, attempt: attempt, temporaryFileURL: temporaryFileURL, statusCode: statusCode, mimeType: mimeType))
    }
}

private final class LockedResultBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}

@Suite("DownloadManagerTests")
struct DownloadManagerTests {
    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-dl-manager-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeValidEPUB(at url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        let entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8)),
            ("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Test Book</dc:title>
                <dc:language>en</dc:language>
                <dc:identifier id="uid">urn:uuid:book-1</dc:identifier>
              </metadata>
              <manifest>
                <item id="ch1" href="Text/chapter1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine>
                <itemref idref="ch1"/>
              </spine>
            </package>
            """.utf8)),
            ("OEBPS/Text/chapter1.xhtml", Data("<html><body><p>Hello</p></body></html>".utf8)),
        ]
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .none
            ) { position, size in
                let start = Int(position)
                return data.subdata(in: start..<(start + size))
            }
        }
    }

    @Test("Post-verification hook runs after archive placement and before completed state")
    @MainActor
    func testPostVerificationHookRunsBeforeCompletedAndAllowsCleanSkip() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let db = try DatabaseManager.inMemory()
        let transport = HookTestTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        struct Observation: Sendable, Equatable {
            let editionKey: String
            let isEPUB: Bool
            let wasAlreadyCompleted: Bool
            let archiveExisted: Bool
        }
        let captured = LockedResultBox<[Observation]>([])
        let expectedDestination = manager.destinationURL(
            sourceID: "src",
            volumeID: "vol-1",
            editionKey: "en",
            mediaKind: .epub
        )

        manager.setPostVerificationHook { record, mediaKind in
            let alreadyCompleted = await MainActor.run {
                manager.downloads[record.id]?.state.isCompleted ?? false
            }
            let obs = Observation(
                editionKey: record.editionKey,
                isEPUB: mediaKind == .epub,
                wasAlreadyCompleted: alreadyCompleted,
                archiveExisted: FileManager.default.fileExists(atPath: expectedDestination.path)
            )
            var all = captured.get()
            all.append(obs)
            captured.set(all)
            return .completed
        }

        let staged = tempDir.appendingPathComponent("book.epub.tmp")
        try makeValidEPUB(at: staged)
        let id = try manager.enqueue(
            sourceID: "src",
            volumeID: "vol-1",
            editionKey: "en",
            remoteURL: URL(string: "https://example.com/books/vol-1/en.epub")!,
            mediaKind: .epub
        )
        transport.emitFinished(id: id, temporaryFileURL: staged, statusCode: 200, mimeType: "application/epub+zip")
        await manager.waitForPendingCommits()

        #expect(captured.get() == [
            Observation(
                editionKey: "en",
                isEPUB: true,
                wasAlreadyCompleted: false,
                archiveExisted: true
            ),
        ])
        #expect(manager.downloads[id]?.state.isCompleted == true)
        #expect(FileManager.default.fileExists(atPath: expectedDestination.path))
    }

    @Test("Post-verification hook failure removes placed archive and settles failed")
    @MainActor
    func testPostVerificationHookFailurePreventsCompletedState() async throws {
        let tempDir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let downloadsDir = tempDir.appendingPathComponent("Downloads", isDirectory: true)
        let db = try DatabaseManager.inMemory()
        let transport = HookTestTransport()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: db),
            transport: transport,
            downloadsDirectory: downloadsDir,
            maxConcurrentDownloads: 2
        )

        let expectedDestination = manager.destinationURL(
            sourceID: "src",
            volumeID: "vol-2",
            editionKey: "ja",
            mediaKind: .epub
        )

        manager.setPostVerificationHook { _, _ in
            .failed("Offline book data failed to cache")
        }

        let staged = tempDir.appendingPathComponent("book2.epub.tmp")
        try makeValidEPUB(at: staged)
        let id = try manager.enqueue(
            sourceID: "src",
            volumeID: "vol-2",
            editionKey: "ja",
            remoteURL: URL(string: "https://example.com/books/vol-2/ja.epub")!,
            mediaKind: .epub
        )
        transport.emitFinished(id: id, temporaryFileURL: staged, statusCode: 200, mimeType: "application/epub+zip")
        await manager.waitForPendingCommits()

        #expect(manager.downloads[id]?.state == .failed(reason: "Offline book data failed to cache"))
        #expect(!FileManager.default.fileExists(atPath: expectedDestination.path))
    }
}
