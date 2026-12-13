import Foundation
import Testing
@testable import CoreModels

@Test func editionDownloadPolicyDefaultsToPrompt() {
    let prefs = ReaderPreferences.default
    #expect(prefs.multiEditionDownloadPolicy == .prompt)
    #expect(prefs.readingDirection == .rtl)
    #expect(prefs.layoutMode == .single)
    #expect(prefs.instantPageTurns == false)
}

@Test func readerPreferencesInstantPageTurnsRoundTripAndLegacyDecode() throws {
    let custom = ReaderPreferences(
        readingDirection: .ltr,
        layoutMode: .doubleSpread,
        regroupPagesDefault: true,
        multiEditionDownloadPolicy: .allEditions,
        imageCacheLimitMB: 256,
        instantPageTurns: true
    )
    let encoded = try JSONEncoder().encode(custom)
    let decoded = try JSONDecoder().decode(ReaderPreferences.self, from: encoded)
    #expect(decoded == custom)
    #expect(decoded.instantPageTurns == true)

    let legacyJSON = """
    {
        "readingDirection": "ltr",
        "layoutMode": "vertical",
        "regroupPagesDefault": true,
        "multiEditionDownloadPolicy": "defaultOnly",
        "imageCacheLimitMB": 1024
    }
    """
    let legacyDecoded = try JSONDecoder().decode(
        ReaderPreferences.self,
        from: Data(legacyJSON.utf8)
    )
    #expect(legacyDecoded.readingDirection == .ltr)
    #expect(legacyDecoded.layoutMode == .vertical)
    #expect(legacyDecoded.regroupPagesDefault == true)
    #expect(legacyDecoded.multiEditionDownloadPolicy == .defaultOnly)
    #expect(legacyDecoded.imageCacheLimitMB == 1024)
    #expect(legacyDecoded.instantPageTurns == false)
}

@Test func modelsRoundTripCodable() throws {
    let edition = Edition(
        id: "ed1",
        key: "raw",
        label: "Japanese Edition",
        pageCount: 192,
        isDefault: true,
        mediaKind: .comic,
        downloadState: .remote,
        streamMetadata: OPDSStreamMetadata(
            pseStreamTemplate: "https://opds.example.com/pages/{pageNumber}",
            psePageCount: 192,
            pseZeroBased: true,
            readingOrder: [OPDSReadingOrderLink(url: URL(string: "https://opds.example.com/p0.jpg")!, width: 800, height: 1200)],
            manifestURL: URL(string: "https://opds.example.com/manifest.json")!
        )
    )
    let data = try JSONEncoder().encode(edition)
    let decoded = try JSONDecoder().decode(Edition.self, from: data)
    #expect(decoded == edition)
    #expect(decoded.streamMetadata?.hasDirectStream == true)
    #expect(decoded.streamMetadata?.needsManifestFetch == false)

    let manifestOnly = OPDSStreamMetadata(manifestURL: URL(string: "https://opds.example.com/manifest.json")!)
    #expect(manifestOnly.hasDirectStream == false)
    #expect(manifestOnly.needsManifestFetch == true)
}

@Test func allCoreModelsRoundTripCodableAndHashable() throws {
    let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
    let source = Source(
        id: "src1",
        kind: .taiyaku,
        name: "Home Server",
        baseURL: URL(string: "https://taiyaku.example.com"),
        authRef: "keychain-src1"
    )
    let progress = ReadingProgress(
        volumeID: "vol1",
        editionKey: "raw",
        pageIndex: 42,
        totalPages: 192,
        isCompleted: false,
        updatedAt: timestamp
    )
    let downloadingEdition = Edition(
        id: "ed2",
        key: "en",
        label: "English",
        pageCount: 190,
        isDefault: false,
        mediaKind: .comic,
        downloadState: .downloading(bytesReceived: 1024, totalBytes: 4096)
    )
    let completedEdition = Edition(
        id: "ed3",
        key: "epub",
        label: "EPUB",
        pageCount: 0,
        isDefault: false,
        mediaKind: .epub,
        downloadState: .completed(localPath: "/tmp/book.epub", byteSize: 2048)
    )
    let failedState = DownloadState.failed(reason: "401 Unauthorized")
    #expect(failedState != .paused)
    #expect(DownloadState.queued != .remote)

    let volume = Volume(
        id: "vol1",
        sourceID: source.id,
        seriesID: "ser1",
        title: "Volume 1",
        volumeNumber: 1,
        coverURL: URL(string: "https://taiyaku.example.com/cover.jpg"),
        mediaKind: .comic,
        editions: [downloadingEdition, completedEdition],
        progress: progress
    )
    let series = Series(
        id: "ser1",
        sourceID: source.id,
        title: "Yotsuba&!",
        coverURL: URL(string: "https://taiyaku.example.com/series.jpg"),
        volumeCount: 15,
        unreadCount: 3,
        updatedAt: timestamp
    )

    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    #expect(try decoder.decode(Source.self, from: encoder.encode(source)) == source)
    #expect(try decoder.decode(Series.self, from: encoder.encode(series)) == series)
    #expect(try decoder.decode(Volume.self, from: encoder.encode(volume)) == volume)
    #expect(try decoder.decode(ReadingProgress.self, from: encoder.encode(progress)) == progress)
    #expect(try decoder.decode(ReaderPreferences.self, from: encoder.encode(ReaderPreferences.default)) == ReaderPreferences.default)

    let set: Set<SourceKind> = [.taiyaku, .opds, .local]
    #expect(set.count == 3)
    let layouts: Set<PageLayoutMode> = [.single, .doubleSpread, .vertical]
    #expect(layouts.count == 3)
}
