import CoreModels
import Foundation
import OPDSClient
import Storage
import Testing
@testable import AppUI

@MainActor
@Suite
struct MangaSpreadPersistenceTests {
    @Test func appEnvironmentPersistsAndSeedsLandscapePagesIntoReaderSession() async throws {
        let defaults = EphemeralUserDefaults(prefix: "o918.spreads")
        let env = try AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults.defaults
        )
        let source = Source(id: "local-1", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let edition = Edition(
            id: "vol-local-1:default",
            key: "default",
            label: "CBZ",
            pageCount: 12,
            isDefault: true,
            volumeID: "vol-local-1"
        )
        let volume = Volume(
            id: "vol-local-1",
            sourceID: source.id,
            seriesID: "ser-local-1",
            title: "Local Volume",
            editions: [edition]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "ser-local-1", sourceID: source.id, title: "Local Series")],
            volumes: [volume],
            editions: [edition]
        )

        #expect(env.landscapePages(forVolumeID: volume.id).isEmpty)
        #expect(env.landscapePages(forVolumeID: volume.id, editionKey: "default") == nil)

        env.saveLandscapePages([2, 6, 9], volumeID: volume.id, editionKey: "default")
        #expect(env.landscapePages(forVolumeID: volume.id, editionKey: "default") == [2, 6, 9])

        let session = env.makeReaderSession(volume: volume)
        #expect(session.initialLandscapePagesByEdition == ["default": [2, 6, 9]])

        // Downloaded record reader open also seeds persisted landscape pages.
        let tempArchive = FileManager.default.temporaryDirectory
            .appendingPathComponent("o918-download-\(UUID().uuidString).cbz")
        try Data().write(to: tempArchive)
        defer { try? FileManager.default.removeItem(at: tempArchive) }
        let downloadRecord = DownloadRecord(
            sourceID: source.id,
            volumeID: volume.id,
            editionKey: "default",
            remoteURL: tempArchive,
            state: .completed(localPath: tempArchive.path, byteSize: 0),
            updatedAt: Date()
        )
        env.openDownloadedRecord(downloadRecord)
        #expect(env.activeReaderSession?.initialLandscapePagesByEdition == ["default": [2, 6, 9]])

        // Clearing landscape pages removes them from subsequent sessions.
        env.clearLandscapePages(volumeID: volume.id, editionKey: "default")
        #expect(env.makeReaderSession(volume: volume).initialLandscapePagesByEdition.isEmpty)
    }

    @Test func openOPDSPublicationSeedsPersistedLandscapePagesAndReadingOrderMetadata() async throws {
        let defaults = EphemeralUserDefaults(prefix: "o918.opds")
        let env = try AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: defaults.defaults
        )
        let opdsSource = Source(
            id: "opds-1",
            kind: .opds,
            name: "Komga",
            baseURL: URL(string: "https://opds.example.com/opds/v2")
        )
        try env.catalogStore.upsertSources([opdsSource])

        let pubID = "book-42"
        let volumeID = "\(opdsSource.id):vol:\(pubID)"
        env.saveLandscapePages([4], volumeID: volumeID, editionKey: "default")

        let pageURLs = (0..<8).compactMap { URL(string: "https://opds.example.com/book/42/page/\($0)") }
        let readingOrder = pageURLs.enumerated().map { idx, url in
            OPDSLink(
                href: url,
                type: "image/jpeg",
                width: idx == 2 ? 2000 : 1000,
                height: 1500
            )
        }
        let publication = OPDSPublication(
            id: pubID,
            title: "OPDS Spread Book",
            pageCount: 8,
            readingOrder: readingOrder
        )

        try await env.openOPDSPublication(publication, source: opdsSource)
        let session = try #require(env.activeReaderSession)
        #expect(session.initialLandscapePagesByEdition == ["default": [4]])
        let firstEdition = try #require(session.editions.first)
        #expect(firstEdition.streamMetadata?.readingOrder.count == 8)
        #expect(firstEdition.streamMetadata?.readingOrder[2].width == 2000)
        #expect(firstEdition.streamMetadata?.readingOrder[2].height == 1500)
    }
}
