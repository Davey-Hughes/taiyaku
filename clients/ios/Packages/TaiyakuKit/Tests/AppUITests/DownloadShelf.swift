#if canImport(UIKit)
import CoreModels
import DownloadEngine
import Foundation
import Storage
import SwiftUI
import Testing
import TestSupport
@testable import AppUI

/// The volumes of a server, some of them on the device. Downloads start and end with `transport`, so none reaches a
/// network. A download is named by its volume and its edition, such as "Harbour 1 ja".
@MainActor
final class DownloadShelf {
    struct Book {
        /// The title of its series and its number there.
        let series: String
        let number: Int
        /// The first is the default.
        var editions = ["ja"]
        var onDevice: [String] = []
        var isFinished = false

        var title: String { "\(series) \(number)" }
    }

    let environment: AppEnvironment
    let transport = StubTransport()
    private let archives: [String: URL]
    private let directory = TemporaryDirectory()
    private let defaults = EphemeralUserDefaults()

    init(_ books: [Book]) throws {
        let source = Source(id: "shelf", kind: .opds, name: "Shelf", baseURL: URL(string: "https://books.example/opds"))
        let database = try DatabaseManager.inMemory()
        let store = DownloadStore(database: database)
        let downloads = directory.url.appendingPathComponent("Downloads", isDirectory: true)
        var archives: [String: URL] = [:]
        var volumes: [Volume] = []
        for (index, book) in books.enumerated() {
            let id = Self.idPrefix + book.title
            let editions = book.editions.map { key in
                Edition(
                    id: "\(id):\(key)", key: key, label: ["ja": "Japanese", "en": "English"][key] ?? key, pageCount: 1,
                    isDefault: key == book.editions[0], volumeID: id,
                    remoteURL: URL(string: "https://books.example/\(book.series)/\(book.number)/\(key).cbz")
                )
            }
            volumes.append(Volume(
                id: id, sourceID: source.id, seriesID: "shelf:series:\(book.series)", title: book.title,
                volumeNumber: Double(book.number), editions: editions
            ))
            for edition in editions where book.onDevice.contains(edition.key) {
                let file = downloads.appendingPathComponent(AppFileDirectories.downloadPath(
                    sourceID: source.id, volumeID: id, editionKey: edition.key, fileExtension: "cbz"
                ))
                // Each volume has a size of its own, so that a sum tells which are in it.
                let content = Data(count: 1_000 << index)
                let place = file.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
                try content.write(to: file)
                try store.enqueue(
                    sourceID: source.id, volumeID: id, editionKey: edition.key, remoteURL: edition.remoteURL ?? file
                )
                try store.updateState(
                    sourceID: source.id, volumeID: id, editionKey: edition.key,
                    state: .completed(localPath: file.path, byteSize: Int64(content.count))
                )
                archives["\(book.title) \(edition.key)"] = file
            }
        }
        self.archives = archives

        // After the files: it reads what is downloaded once, when it is made.
        let manager = DownloadManager(downloadStore: store, transport: transport, downloadsDirectory: downloads)
        environment = AppEnvironment(
            database: database, downloadManager: manager, credentials: InMemoryCredentialProvider(),
            localStorageDirectory: directory.url.appendingPathComponent("LocalLibrary", isDirectory: true),
            epubCacheDirectory: directory.url.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults.defaults, urlSession: CatalogServer.session()
        )
        let series = Dictionary(grouping: books, by: \.series).map { title, books in
            Series(id: "shelf:series:\(title)", sourceID: source.id, title: title, volumeCount: books.count)
        }
        try environment.catalogStore.upsertSources([source])
        try environment.catalogStore.upsertCatalog(sourceID: source.id, series: series, volumes: volumes)
        for (book, volume) in zip(books, volumes) where book.isFinished {
            let end = ReadingProgress(
                volumeID: volume.id, editionKey: book.editions[0], pageIndex: 0, totalPages: 1, isCompleted: true
            )
            try environment.progressStore.saveProgress(end, needsSync: false)
        }
        environment.reloadFromStore()
    }

    func downloadsScreen() -> HostedScreen {
        HostedScreen(NavigationStack { DownloadsView() }.environment(environment), size: HostedScreen.tallSize)
    }

    func screen(ofSeries title: String) throws -> HostedScreen {
        let series = try #require(environment.series.first { $0.title == title })
        return HostedScreen(
            NavigationStack { SeriesDetailView(series: series) }.environment(environment), size: HostedScreen.tallSize
        )
    }

    /// The downloads whose archive is on the device.
    var files: [String] {
        archives.filter { FileManager.default.fileExists(atPath: $0.value.path) }.keys.sorted()
    }

    /// The downloads that the database has as finished.
    var finished: [String] {
        get throws { try environment.downloadStore.fetchAll().filter(\.state.isCompleted).map(name).sorted() }
    }

    /// The downloads that wait, run, are paused or have failed.
    var active: [String] {
        environment.downloadManager.activeQueueRecords.map(name).sorted()
    }

    func state(of name: String) -> DownloadState? {
        environment.downloadManager.record(for: id(of: name))?.state
    }

    /// The ID that `transport` knows the download by.
    func id(of name: String) -> String {
        let words = name.split(separator: " ")
        let title = words.dropLast().joined(separator: " ")
        return DownloadManager.downloadID(
            sourceID: "shelf", volumeID: Self.idPrefix + title, editionKey: String(words.last!)
        )
    }

    private func name(of record: DownloadRecord) -> String {
        "\(record.volumeID.dropFirst(Self.idPrefix.count)) \(record.editionKey)"
    }

    private static let idPrefix = "shelf:vol:"
}
#endif
