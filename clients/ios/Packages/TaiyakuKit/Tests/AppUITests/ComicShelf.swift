#if canImport(UIKit)
import CoreModels
import DownloadEngine
import Foundation
import Storage
import Testing
import ZIPFoundation
@testable import AppUI

/// A series of comics and the reader to open them in. The volumes are on the device, but for those that are on a server.
@MainActor
final class ComicShelf {
    let reader: ReaderScreen
    let volumes: [Volume]
    private let pageCounts: [Int]
    private let server = CatalogServer()
    private let defaults = EphemeralUserDefaults()
    private let directory = TemporaryDirectory()

    /// `onServer` has the numbers of the volumes whose pages only the server has.
    init(pageCounts: [Int], onServer remote: Set<Int> = []) async throws {
        self.pageCounts = pageCounts
        let configuration = CatalogServer.session().configuration
        configuration.protocolClasses = [PagesOfPictures.self] + (configuration.protocolClasses ?? [])
        let database = try DatabaseManager.inMemory()
        let environment = AppEnvironment(
            database: database, downloadManager: .idle(database: database, in: directory.url),
            localStorageDirectory: directory.url,
            epubCacheDirectory: directory.url.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults.defaults, urlSession: URLSession(configuration: configuration)
        )
        await environment.storedPathRewrite?.value

        let source = Source(id: "shelf", kind: .opds, name: "Shelf", baseURL: server.url("/opds"))
        let series = Series(id: "shelf:series:1", sourceID: source.id, title: "Series", volumeCount: pageCounts.count)
        volumes = try pageCounts.enumerated().map { [directory = directory.url, server] index, pageCount in
            let number = index + 1
            let id = "shelf:vol:\(number)"
            let isRemote = remote.contains(number)
            return Volume(
                id: id, sourceID: source.id, seriesID: series.id, title: "Volume \(number)", volumeNumber: Double(number),
                editions: [Edition(
                    // The reader's own snapshot has the label, so that it tells which volume is open.
                    id: "\(id):default", key: "default", label: "Volume \(number)", pageCount: pageCount, isDefault: true,
                    volumeID: id,
                    remoteURL: isRemote ? nil : try Self.makeCBZ(pageCount: pageCount, in: directory),
                    streamMetadata: isRemote ? OPDSStreamMetadata(manifestURL: server.url("/manifest/\(number)")) : nil
                )]
            )
        }
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(sourceID: source.id, series: [series], volumes: volumes)
        environment.reloadFromStore()
        reader = ReaderScreen(environment: environment)
        for number in remote { setAnswering(true, for: number) }
    }

    func close() {
        reader.close()
    }

    /// Whether the server tells which pages its volume has, without which the volume cannot be opened.
    func setAnswering(_ isAnswering: Bool, for number: Int) {
        let pageCount = pageCounts[number - 1]
        let pages = (1...pageCount).map { #"{"href":"/pages/\#($0).png","type":"image/png"}"# }.joined(separator: ",")
        let manifest = #"{"metadata":{"title":"Volume","numberOfPages":\#(pageCount)},"readingOrder":[\#(pages)]}"#
        server["/manifest/\(number)"] = isAnswering ? .page(manifest, type: "application/divina+json") : .status(500)
    }

    /// Holds back which pages a volume on the server has.
    func holdServer(for number: Int) -> CatalogServer.Gate {
        server.hold("/manifest/\(number)")
    }

    func isFinished(_ volume: Volume) throws -> Bool {
        try reader.environment.progressStore.fetchProgress(volumeID: volume.id, editionKey: "default")?.isCompleted ?? false
    }

    /// What the reader offers to someone who goes on past the end of the first volume.
    static let offerOfSecondVolume = "End of Vol. 1. Next volume: Volume 2"

    /// Goes on past the end of the first volume, and takes the reader's offer.
    func goOnToSecondVolume() async throws {
        try await reader.comic().stepForward(animated: false)
        try await reader.screen.press(Self.offerOfSecondVolume)
    }

    private static func makeCBZ(pageCount: Int, in directory: URL) throws -> URL {
        // As an import stores it. The library forgets the address of a file that is anywhere else.
        let place = directory.appendingPathComponent("shelf/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        let url = place.appendingPathComponent("default.cbz")
        try Archive.write((1...pageCount).map { ("\($0).png", PagesOfPictures.page) }, to: url)
        return url
    }
}

extension Archive {
    static func write(_ entries: [(path: String, content: Data)], to url: URL) throws {
        let archive = try Archive(url: url, accessMode: .create)
        for (path, content) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(content.count)) { position, size in
                content.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }
}

extension DownloadManager {
    /// Downloads nothing and keeps to `directory`. An environment that is given no manager gets the app's own, whose
    /// directory and background transfers all suites of the process share.
    static func idle(database: DatabaseManager, in directory: URL) -> DownloadManager {
        DownloadManager(
            downloadStore: DownloadStore(database: database), transport: StubTransport(),
            downloadsDirectory: directory.appendingPathComponent("Downloads", isDirectory: true)
        )
    }
}

/// The place of an environment's files. It is removed with its owner, and also when the owner cannot be made.
final class TemporaryDirectory: Sendable {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("taiyaku-shelf-\(UUID().uuidString)", isDirectory: true)

    deinit { try? FileManager.default.removeItem(at: url) }
}
#endif
