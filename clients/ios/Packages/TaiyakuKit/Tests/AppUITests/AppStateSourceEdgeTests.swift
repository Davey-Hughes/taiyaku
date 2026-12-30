import CoreModels
import Foundation
import os
import Storage
import TaiyakuAPI
import Testing
import ZIPFoundation
@testable import AppUI

/// What stays on the device and what goes when files are fetched, imported or deleted and sources change.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct AppStateSourceEdgeTests {
    // MARK: - Downloads

    @Test func onlyDownloadsThatStillComeAreCounted() async throws {
        let library = try await MovingLibrary()
        library.server.serve((1...5).map { Book($0, "Volume \($0)", series: "Moon Tide") })
        try await library.refresh()
        try await library.put(.completed(localPath: "", byteSize: 0), on: try library.volume("Moon Tide/Volume 1"))
        try await library.put(.paused, on: try library.volume("Moon Tide/Volume 2"))
        try await library.put(.failed(reason: ""), on: try library.volume("Moon Tide/Volume 3"))
        #expect(library.environment.activeDownloadCount == 0)
        _ = try library.startDownload("Moon Tide/Volume 4")
        _ = try library.startDownload("Moon Tide/Volume 5")
        #expect(library.environment.activeDownloadCount == 2)
    }

    @Test func aVolumeThatIsOnTheDeviceIsNotDownloadedAgain() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Moon Tide")])
        try await library.refresh()
        try await library.download("Moon Tide/Volume 1")
        try #require(library.transport.started.count == 1)

        _ = try library.startDownload("Moon Tide/Volume 1")
        #expect(library.transport.started.count == 1)
        #expect(try library.contents()["Moon Tide/Volume 1"]?.hasFile == true)
    }

    /// The server counts a place in files and pages, which the device can only name offline when it has the layout.
    @Test func aDownloadedComicBringsTheLayoutThatNamesItsPagesOffline() async throws {
        let shelf = try BookShelf()
        shelf.server[""] = .data(Data("""
        {"taiyaku":1,"work":{"title":"Moon Harbour","reading":"rtl"},"hub":"comic","alignments":[],"editions":{"comic":
         {"label":"Comic","members":[{"path":"comic.cbz","sha256":"comic","pages":3}],"spreads":[]}}}
        """.utf8), type: "application/json")
        let edition = Edition(id: "comic", key: "comic", label: "Comic", pageCount: 3, isDefault: true)
        try shelf.env.enqueueDownload(volume: shelf.volume, editions: [edition])
        try await eventually("The layout was not stored") {
            try shelf.env.progressStore.fetchEditionLayout(volumeID: shelf.volume.id, editionKey: "comic") != nil
        }
        let layout = try shelf.env.progressStore.fetchEditionLayout(volumeID: shelf.volume.id, editionKey: "comic")
        #expect(layout?.members.map(\.sha256) == ["comic"])
    }

    // MARK: - Sources

    @Test func deletingASourceDeletesItsFilesAndEndsItsDownloads() async throws {
        let library = try await MovingLibrary()
        library.server.serve([Book(1, "Volume 1", series: "Moon Tide"), Book(2, "Volume 2", series: "Moon Tide")])
        try await library.refresh()
        try await library.download("Moon Tide/Volume 1")
        _ = try library.startDownload("Moon Tide/Volume 2")
        try #require(try !library.filesInDownloads().isEmpty)

        try library.environment.deleteSource(library.source)
        #expect(try library.filesInDownloads().isEmpty)
        #expect(library.environment.downloadManager.completedDownloads.isEmpty)
        #expect(library.environment.activeDownloadCount == 0)
    }

    @Test func aSourceThatCannotBeStoredLeavesNoPasswordBehind() async throws {
        let passwords = PasswordRecorder()
        let defaults = EphemeralUserDefaults()
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(), credentials: passwords, userDefaults: defaults.defaults
        )
        try environment.database.dbQueue.close()
        await #expect(throws: (any Error).self) {
            try await environment.saveSource(
                kind: .opds, name: "Komga", baseURL: URL(string: "https://komga.local/opds"),
                sourceCredentials: .basic(username: "reader", password: "hunter2")
            )
        }
        #expect(passwords.savedCount == 1)
        #expect(passwords.kept.isEmpty)
    }

    @Test func renamingASourceWithoutTypingItsPasswordAgainKeepsTheSignIn() async throws {
        let shelf = try BookShelf()
        let signIn = SourceCredentials.basic(username: "reader", password: "hunter2")
        let address = try #require(shelf.source.baseURL)
        try await shelf.env.saveSource(
            existingID: shelf.source.id, kind: .taiyaku, name: "Home", baseURL: address, sourceCredentials: signIn
        )
        let renamed = try await shelf.env.saveTaiyakuSourceWithAutoMint(
            existingID: shelf.source.id, name: "Attic", baseURL: address, authMode: .basic, username: "reader"
        )
        #expect(renamed.name == "Attic")
        #expect(shelf.env.credentials(for: renamed) == signIn)
    }

    @Test func theFormTakesNoAddressWithoutAHost() {
        for address in ["", "books.example", "ftp://books.example", "http://", "https:///library", "http://:8080"] {
            #expect(SourceEditorDraft.serverURL(from: address) == nil, "\(address)")
        }
        let typed = SourceEditorDraft.serverURL(from: " https://books.example:8080/library \n")
        #expect(typed == URL(string: "https://books.example:8080/library"))
    }

    // MARK: - Imports

    @Test func anArchiveWithoutPagesIsNamedAndLeavesNothingBehind() async throws {
        let shelf = try BookShelf()
        let url = try makeComic(holding: "readme.txt")
        defer { try? FileManager.default.removeItem(at: url) }

        let report = try await shelf.env.importLocalArchives([url])
        #expect(report.failures.map(\.fileName) == [url.lastPathComponent])
        let left = FileManager.default.enumerator(at: shelf.env.localStorageDirectory, includingPropertiesForKeys: nil)?
            .compactMap { ($0 as? URL)?.lastPathComponent } ?? []
        #expect(left.filter { $0 != "local" }.isEmpty)
        #expect(shelf.env.series.map(\.title) == ["Moon Harbour"])
    }

    @Test func theReaderClosesWhenTheOnlyImportIsDeleted() async throws {
        let shelf = try BookShelf()
        let url = try makeComic(holding: "1.png")
        defer { try? FileManager.default.removeItem(at: url) }
        try #require(try await shelf.env.importLocalArchives([url]).importedCount == 1)
        let volumeID = try #require(shelf.env.series.first { $0.sourceID != shelf.source.id }?.standaloneVolumeID)
        let volume = try #require(try shelf.env.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))
        shelf.env.openReader(volume: volume)
        try #require(shelf.env.activeReaderSession?.volume.id == volumeID)

        try shelf.env.deleteLocalImports(volumeIDs: [volumeID])
        #expect(shelf.env.activeReaderSession == nil)
    }

    private func makeComic(holding file: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).cbz")
        let content = Data("content".utf8)
        let archive = try Archive(url: url, accessMode: .create)
        try archive.addEntry(with: file, type: .file, uncompressedSize: Int64(content.count)) { position, size in
            content.subdata(in: Int(position)..<Int(position) + size)
        }
        return url
    }
}

/// Keeps which passwords were saved and not deleted.
private final class PasswordRecorder: CredentialProvider {
    private let state = OSAllocatedUnfairLock<(kept: [String: SourceCredentials], saved: Int)>(initialState: ([:], 0))

    var kept: [String: SourceCredentials] { state.withLock { $0.kept } }
    var savedCount: Int { state.withLock { $0.saved } }

    func credentials(for authRef: String) throws -> SourceCredentials? { kept[authRef] }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        state.withLock {
            $0.kept[authRef] = credentials
            $0.saved += 1
        }
    }

    func deleteCredentials(for authRef: String) throws {
        state.withLock { $0.kept[authRef] = nil }
    }
}
