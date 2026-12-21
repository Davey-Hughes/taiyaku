import Foundation
import Testing
import ZIPFoundation
@testable import AppUI
@testable import CoreModels
@testable import Storage

@Suite("Deleting local imports", .serialized)
struct LocalImportDeletionTests {
    private static let png = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    ])

    @Test("Deleting a single standalone local import removes its directory and rows and allows clean re-import")
    @MainActor
    func testDeleteSingleStandaloneRemovesDiskDirectoryRowsAndAllowsCleanReimport() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let fileA = temp.appendingPathComponent("picked/a.cbz")
        let fileB = temp.appendingPathComponent("picked/b.cbz")
        try makeComic(at: fileA, variant: 1)
        try makeComic(at: fileB, variant: 2)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([fileA, fileB])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let volumeA = try #require(env.series.first { $0.title == "a" }?.standaloneVolumeID)
        let volumeB = try #require(env.series.first { $0.title == "b" }?.standaloneVolumeID)
        let tokenA = try #require(volumeToken(volumeA, sourceID: localSource.id))
        let tokenB = try #require(volumeToken(volumeB, sourceID: localSource.id))
        let dirA = temp.appendingPathComponent("LocalLibrary/local/\(tokenA)")
        let dirB = temp.appendingPathComponent("LocalLibrary/local/\(tokenB)")
        #expect(FileManager.default.fileExists(atPath: dirA.path))
        #expect(FileManager.default.fileExists(atPath: dirB.path))

        let result = try env.deleteLocalImports(volumeIDs: [volumeA])

        #expect(result.deletedVolumeIDs == [volumeA])
        #expect(result.deletedSourceID == nil)
        #expect(!FileManager.default.fileExists(atPath: dirA.path))
        #expect(FileManager.default.fileExists(atPath: dirB.path))
        #expect(env.sources.contains { $0.id == localSource.id })
        #expect(env.series.map(\.title) == ["b"])

        let reimport = try await env.importLocalArchives([fileA])
        #expect(reimport.importedCount == 1)
        #expect(reimport.alreadyImported.isEmpty)
        #expect(Set(env.series.map(\.title)) == ["a", "b"])
    }

    @Test("Deleting the last local import removes the empty source and resets selected scope")
    @MainActor
    func testDeleteLastLocalImportRemovesEmptySourceAndResetsSelectedScope() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = temp.appendingPathComponent("picked/solo.cbz")
        try makeComic(at: file, variant: 1)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([file])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let volumeID = try #require(env.series.first?.standaloneVolumeID)
        env.selectedLibraryScope = .source(sourceID: localSource.id)

        let result = try env.deleteLocalImports(volumeIDs: [volumeID])

        #expect(result.deletedSourceID == localSource.id)
        #expect(result.deletedVolumeIDs == [volumeID])
        #expect(env.sources.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: temp.appendingPathComponent("LocalLibrary/\(localSource.id)").path))
        #expect(env.selectedLibraryScope == .all)
    }

    @Test("Multi-select deletion handles mixed series and standalone volumes in one call")
    @MainActor
    func testDeleteMultiSelectMixedSeriesAndVolumes() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let s1 = temp.appendingPathComponent("picked/one/S.cbz")
        let s2 = temp.appendingPathComponent("picked/two/S.cbz")
        let x = temp.appendingPathComponent("picked/X.cbz")
        let y = temp.appendingPathComponent("picked/Y.cbz")
        try makeComic(at: s1, variant: 1)
        try makeComic(at: s2, variant: 2)
        try makeComic(at: x, variant: 3)
        try makeComic(at: y, variant: 4)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([s1, s2, x, y])
        let sSeries = try #require(env.series.first { $0.title == "S" })
        let xSeries = try #require(env.series.first { $0.title == "X" })
        let xVolumeID = try #require(xSeries.standaloneVolumeID)

        let result = try env.deleteLocalImports(volumeIDs: [xVolumeID], seriesIDs: [sSeries.id])

        #expect(result.deletedVolumeIDs.count == 3)
        #expect(result.deletedSeriesIDs == [sSeries.id, xSeries.id])
        #expect(result.deletedSourceID == nil)
        #expect(env.series.map(\.title) == ["Y"])
        #expect(try importedDirectories(in: temp).count == 1)
    }

    @Test("Deleting one volume from a two-volume series demotes it, preserves direction, and re-import does not collide")
    @MainActor
    func testDeleteVolumeFromTwoVolumeSeriesDemotesKeepsDirectionAndReimportDoesNotCollide() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let v1File = temp.appendingPathComponent("picked/one/twin.cbz")
        let v2File = temp.appendingPathComponent("picked/two/twin.cbz")
        try makeComic(at: v1File, variant: 1)
        try makeComic(at: v2File, variant: 2)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([v1File, v2File])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let series = try #require(env.series.first { $0.title == "twin" })
        let volumes = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        let vol1 = try #require(volumes.first { $0.volumeNumber == 1 })
        let target = DirectionTarget.localSeries("twin")
        try env.directionCoordinator.set(.ltr, for: target, source: localSource)

        let result = try env.deleteLocalImports(volumeIDs: [vol1.id])

        #expect(result.demotedSeriesIDs == [series.id])
        #expect(result.deletedSeriesIDs.isEmpty)
        let demotedSeries = try #require(env.series.first { $0.id == series.id })
        #expect(demotedSeries.itemKind == .book)
        let survivors = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        #expect(survivors.count == 1)
        #expect(survivors[0].volumeNumber == 1)
        let choices = try env.directionStore.choices(in: .local(sourceID: localSource.id))
        #expect(choices[target] == .ltr)

        let reimport = try await env.importLocalArchives([v1File])
        #expect(reimport.importedCount == 1)
        let repromoted = try #require(env.series.first { $0.id == series.id })
        #expect(repromoted.itemKind == .series)
        let afterVolumes = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        #expect(afterVolumes.compactMap(\.volumeNumber).sorted() == [1.0, 2.0])
    }

    @Test("Deleting from a three-volume series preserves numbers and next import uses max plus one")
    @MainActor
    func testDeleteVolumeFromThreeVolumeSeriesPreservesNumbersAndNextImportUsesMaxPlusOne() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = (1...4).map { temp.appendingPathComponent("picked/d\($0)/tri.cbz") }
        for (index, file) in files.enumerated() {
            try makeComic(at: file, variant: UInt8(index + 1))
        }
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives(Array(files.prefix(3)))
        let series = try #require(env.series.first { $0.title == "tri" })
        let initial = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        let vol1 = try #require(initial.first { $0.volumeNumber == 1 })

        try env.deleteLocalImports(volumeIDs: [vol1.id])

        let remaining = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        #expect(remaining.compactMap(\.volumeNumber).sorted() == [2.0, 3.0])

        let fourth = try await env.importLocalArchives([files[3]])
        #expect(fourth.importedCount == 1)
        let updated = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
        #expect(updated.compactMap(\.volumeNumber).sorted() == [2.0, 3.0, 4.0])
    }

    @Test("Deleting a whole local series clears its direction override")
    @MainActor
    func testDeleteWholeSeriesClearsDirectionOverride() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let dirFile = temp.appendingPathComponent("picked/dir.cbz")
        let otherFile = temp.appendingPathComponent("picked/other.cbz")
        try makeComic(at: dirFile, variant: 1)
        try makeComic(at: otherFile, variant: 2)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([dirFile, otherFile])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let dirSeries = try #require(env.series.first { $0.title == "dir" })
        let target = DirectionTarget.localSeries("dir")
        try env.directionCoordinator.set(.ltr, for: target, source: localSource)
        #expect(try env.directionStore.choices(in: .local(sourceID: localSource.id))[target] == .ltr)

        try env.deleteLocalImports(seriesIDs: [dirSeries.id])

        let choices = try env.directionStore.choices(in: .local(sourceID: localSource.id))
        #expect(choices[target] == nil)
    }

    @Test("Deleting local imports or the local source is refused while an import is running")
    @MainActor
    func testDeleteRefusedWhileImportInProgress() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let existingFile = temp.appendingPathComponent("picked/existing.cbz")
        let incomingFile = temp.appendingPathComponent("picked/incoming.cbz")
        try makeComic(at: existingFile, variant: 1)
        try makeComic(at: incomingFile, variant: 2)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([existingFile])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let existingVolumeID = try #require(env.series.first { $0.title == "existing" }?.standaloneVolumeID)
        let existingToken = try #require(volumeToken(existingVolumeID, sourceID: localSource.id))
        let existingDir = temp.appendingPathComponent("LocalLibrary/local/\(existingToken)")

        let first = Task { try await env.importLocalArchives([incomingFile]) }
        let second = Task {
            #expect(env.isImportingLocalArchives)
            let deleteError = #expect(throws: AppEnvironmentError.self) {
                try env.deleteLocalImports(volumeIDs: [existingVolumeID])
            }
            if case .importInProgress = deleteError {
            } else {
                Issue.record("Expected importInProgress, got \(String(describing: deleteError))")
            }
            let sourceError = #expect(throws: AppEnvironmentError.self) {
                try env.deleteSource(localSource)
            }
            if case .importInProgress = sourceError {
            } else {
                Issue.record("Expected importInProgress, got \(String(describing: sourceError))")
            }
        }
        await second.value
        _ = try await first.value

        #expect(FileManager.default.fileExists(atPath: existingDir.path))
        #expect(Set(env.series.map(\.title)) == ["existing", "incoming"])
    }

    @Test("Deletion ignores non-local IDs, tolerates missing files, and never deletes outside the local directory")
    @MainActor
    func testDeleteIgnoresNonLocalIDsAndMissingFilesAndNeverDeletesOutsideLocalDirectory() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let keepFile = temp.appendingPathComponent("picked/keep.cbz")
        let missingFile = temp.appendingPathComponent("picked/missing.cbz")
        let tamperedFile = temp.appendingPathComponent("picked/tampered.cbz")
        try makeComic(at: keepFile, variant: 1)
        try makeComic(at: missingFile, variant: 2)
        try makeComic(at: tamperedFile, variant: 3)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([keepFile, missingFile, tamperedFile])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        let missingVolID = try #require(env.series.first { $0.title == "missing" }?.standaloneVolumeID)
        let tamperedVolID = try #require(env.series.first { $0.title == "tampered" }?.standaloneVolumeID)

        let remoteSource = Source(
            id: "taiyaku-remote",
            kind: .taiyaku,
            name: "Remote",
            baseURL: URL(string: "https://example.invalid")
        )
        let remoteSeries = Series(
            id: "taiyaku-remote:series:1",
            sourceID: remoteSource.id,
            title: "Remote Series",
            volumeCount: 1,
            unreadCount: 1,
            itemKind: .book,
            standaloneVolumeID: "taiyaku-remote:work:1"
        )
        let remoteVolume = Volume(
            id: "taiyaku-remote:work:1",
            sourceID: remoteSource.id,
            seriesID: remoteSeries.id,
            title: "Remote Volume",
            mediaKind: .comic
        )
        try env.catalogStore.upsertSources([remoteSource])
        try env.catalogStore.upsertCatalog(
            sourceID: remoteSource.id,
            series: [remoteSeries],
            volumes: [remoteVolume],
            editions: [],
            pruneMissing: false
        )
        env.reloadFromStore()

        let missingToken = try #require(volumeToken(missingVolID, sourceID: localSource.id))
        let missingArchive = temp.appendingPathComponent("LocalLibrary/local/\(missingToken)/default.cbz")
        try FileManager.default.removeItem(at: missingArchive)

        try env.deleteLocalImports(
            volumeIDs: [missingVolID, remoteVolume.id],
            seriesIDs: [remoteSeries.id]
        )
        #expect(env.sources.contains { $0.id == remoteSource.id })
        #expect(try env.catalogStore.fetchVolume(id: remoteVolume.id) != nil)
        #expect(try env.catalogStore.fetchVolume(id: missingVolID) == nil)

        let externalDir = temp.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let externalFile = externalDir.appendingPathComponent("secret.cbz")
        try Data("keep".utf8).write(to: externalFile)
        try await env.database.dbQueue.write { db in
            try db.execute(
                sql: "UPDATE editions SET remoteURL = ? WHERE volumeID = ?",
                arguments: [externalFile.absoluteString, tamperedVolID]
            )
        }

        try env.deleteLocalImports(volumeIDs: [tamperedVolID])

        #expect(try env.catalogStore.fetchVolume(id: tamperedVolID) == nil)
        #expect(FileManager.default.fileExists(atPath: externalDir.path))
        #expect(FileManager.default.fileExists(atPath: externalFile.path))
        #expect(env.series.map(\.title).contains("keep"))
    }

    @Test("Import report and active reader session are cleared only when their file is deleted")
    @MainActor
    func testLocalImportReportAndActiveReaderSessionSelectiveCleanup() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let oldFile = temp.appendingPathComponent("picked/old.cbz")
        let keepFile = temp.appendingPathComponent("picked/keep.cbz")
        let newFile = temp.appendingPathComponent("picked/new.cbz")
        try makeComic(at: oldFile, variant: 1)
        try makeComic(at: keepFile, variant: 3)
        try makeComic(at: newFile, variant: 2)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        try await env.importLocalArchives([oldFile])
        try await env.importLocalArchives([keepFile])
        try await env.importLocalArchives([newFile])
        let oldVolID = try #require(env.series.first { $0.title == "old" }?.standaloneVolumeID)
        let newSeries = try #require(env.series.first { $0.title == "new" })
        let newVol = try #require(try env.catalogStore.fetchVolumes(seriesID: newSeries.id, includeEPUB: true).first)
        env.activeReaderSession = ReaderSession(volume: newVol, editions: newVol.editions)
        #expect(env.localImportReport != nil)

        let oldDelete = try env.deleteLocalImports(volumeIDs: [oldVolID])
        #expect(oldDelete.deletedSourceID == nil)
        #expect(env.localImportReport != nil)
        #expect(env.activeReaderSession != nil)

        let newDelete = try env.deleteLocalImports(volumeIDs: [newVol.id])
        #expect(newDelete.deletedSourceID == nil)
        #expect(env.series.map(\.title) == ["keep"])
        #expect(env.localImportReport == nil)
        #expect(env.activeReaderSession == nil)
    }

    @Test("Inventory grouping, byte counts, and confirmation copy match spec")
    @MainActor
    func testLocalImportInventoryGroupingAndConfirmationCopy() async throws {
        let sSeries = Series(id: "local:series:s", sourceID: "local", title: "Series", volumeCount: 2, unreadCount: 2, itemKind: .series)
        let bSeries = Series(id: "local:series:b", sourceID: "local", title: "Book", volumeCount: 1, unreadCount: 1, itemKind: .book, standaloneVolumeID: "v3")
        let v1 = Volume(id: "v1", sourceID: "local", seriesID: sSeries.id, title: "Vol 1", volumeNumber: 1, mediaKind: .comic)
        let v2 = Volume(id: "v2", sourceID: "local", seriesID: sSeries.id, title: "Vol 2", volumeNumber: 2, mediaKind: .comic)
        let v3 = Volume(id: "v3", sourceID: "local", seriesID: bSeries.id, title: "Book", volumeNumber: 1, mediaKind: .epub)
        let sizes: [String: Int64] = ["v1": 100, "v2": 250, "v3": 500]

        let inventory = LocalImportInventory.build(
            series: [sSeries, bSeries],
            volumesBySeriesID: [sSeries.id: [v1, v2], bSeries.id: [v3]],
            byteSize: { sizes[$0.id] ?? 0 }
        )

        #expect(!inventory.isEmpty)
        #expect(inventory.seriesGroups.count == 1)
        #expect(inventory.seriesGroups[0].id == sSeries.id)
        #expect(inventory.seriesGroups[0].totalBytes == 350)
        #expect(inventory.standaloneItems.count == 1)
        #expect(inventory.standaloneItems[0].id == "v3")
        #expect(inventory.standaloneItems[0].byteSize == 500)
        #expect(inventory.totalVolumeCount == 3)
        #expect(inventory.totalBytes == 850)
        #expect(inventory.allVolumeIDs == ["v1", "v2", "v3"])

        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = temp.appendingPathComponent("picked/sample.cbz")
        try makeComic(at: file, variant: 1)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives([file])
        let localSource = try #require(env.sources.first { $0.kind == .local })
        #expect(env.localImportItemCount(forSourceID: localSource.id) == 1)
        let loaded = await env.loadLocalImportInventory(forSourceID: localSource.id)
        #expect(loaded.totalVolumeCount == 1)
        #expect(loaded.totalBytes > 0)
        #expect(loaded.standaloneItems.count == 1)

        let singleVol = LocalImportDeleteConfirmation.volume(id: "v1", title: "Alpha")
        #expect(singleVol.title == "Delete “Alpha”?")
        #expect(singleVol.message == "Removes only Taiyaku’s copy and its reading progress. The original file stays untouched.")
        #expect(singleVol.actionTitle == "Delete")

        let singleSeries = LocalImportDeleteConfirmation.series(id: "s1", title: "Saga", fileCount: 3)
        #expect(singleSeries.title == "Delete “Saga”?")
        #expect(singleSeries.message == "Removes only Taiyaku’s copies (3 files) and their reading progress. The original files stay untouched.")

        let oneSelectedVol = LocalImportDeleteConfirmation.selectedVolumes(ids: ["v1"])
        #expect(oneSelectedVol.title == "Delete 1 Local Import?")
        #expect(oneSelectedVol.message == "Removes only Taiyaku’s copy and its reading progress. The original file stays untouched.")

        let multiSelectedVols = LocalImportDeleteConfirmation.selectedVolumes(ids: ["v1", "v2"])
        #expect(multiSelectedVols.title == "Delete 2 Local Imports?")
        #expect(multiSelectedVols.message == "Removes only Taiyaku’s copies (2 files) and their reading progress. The original files stay untouched.")

        let oneSelectedSeries = LocalImportDeleteConfirmation.selectedSeries(ids: ["s1"], fileCount: 3)
        #expect(oneSelectedSeries.title == "Delete 3 Local Imports?")
        #expect(oneSelectedSeries.message == "Removes only Taiyaku’s copies (3 files) and their reading progress. The original files stay untouched.")

        let sameCountSeries = LocalImportDeleteConfirmation.selectedSeries(ids: ["s1", "s2"], fileCount: 2)
        #expect(sameCountSeries.title == "Delete 2 Local Imports?")
        #expect(sameCountSeries.message == "Removes only Taiyaku’s copies (2 files) and their reading progress. The original files stay untouched.")

        let expandedSeries = LocalImportDeleteConfirmation.selectedSeries(ids: ["s1", "s2"], fileCount: 5)
        #expect(expandedSeries.title == "Delete 2 Local Imports?")
        #expect(expandedSeries.message == "Removes only Taiyaku’s copies (5 files) and their reading progress. The original files stay untouched.")
    }

    // MARK: - Fixtures

    @MainActor
    private func makeEnvironment(in temp: URL) throws -> (env: AppEnvironment, defaults: EphemeralUserDefaults) {
        let defaults = EphemeralUserDefaults()
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            downloadManager: nil,
            localStorageDirectory: temp.appendingPathComponent("LocalLibrary", isDirectory: true),
            epubCacheDirectory: temp.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults.defaults
        )
        return (env, defaults)
    }

    private func volumeToken(_ volumeID: String, sourceID: String) -> String? {
        let prefix = "\(sourceID):vol:"
        guard volumeID.hasPrefix(prefix) else { return nil }
        return String(volumeID.dropFirst(prefix.count))
    }

    private func importedDirectories(in temp: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temp.appendingPathComponent("LocalLibrary/local").path)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-import-del-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeComic(at url: URL, variant: UInt8) throws {
        var image = Self.png
        image[45] ^= variant
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: "001.png", type: .file, uncompressedSize: Int64(image.count)) { position, size in
            image.subdata(in: Int(position)..<Int(position) + size)
        }
    }
}
