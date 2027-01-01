#if canImport(UIKit)
import CoreModels
import Foundation
import Storage
import SwiftUI
import Testing
import TestSupport
import ZIPFoundation
@testable import AppUI

/// Comics and books imported from files.
@MainActor
final class ImportShelf {
    /// Files with one title become the volumes of one series. Two of them need different contents, since a file that has
    /// been imported before is not imported again.
    enum File {
        case comic(String, pages: Int)
        case book(String, author: String)
    }

    let environment: AppEnvironment
    /// The IDs of the volumes, in the order of the files that they come from.
    let volumes: [String]
    /// Where the app keeps its copy of each volume.
    private let copies: [String: URL]
    private let directory = TemporaryDirectory()
    private let defaults = EphemeralUserDefaults()

    init(_ files: [File]) async throws {
        let database = try DatabaseManager.inMemory()
        let environment = AppEnvironment(
            database: database, downloadManager: .idle(database: database, in: directory.url),
            localStorageDirectory: directory.url.appendingPathComponent("LocalLibrary", isDirectory: true),
            epubCacheDirectory: directory.url.appendingPathComponent("EPUBCache", isDirectory: true),
            userDefaults: defaults.defaults, urlSession: CatalogServer.session()
        )
        var volumes: [String] = []
        var copies: [String: URL] = [:]
        for (index, file) in files.enumerated() {
            let picked = directory.url.appendingPathComponent("picked/\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
            _ = try await environment.importLocalArchives([Self.write(file, in: picked)])
            // One at a time, because nothing but its being new tells which volume comes from which file.
            let all = try environment.series.flatMap {
                try environment.catalogStore.fetchVolumes(seriesID: $0.id, includeEPUB: true)
            }
            let new = all.filter { copies[$0.id] == nil }
            try #require(new.count == 1)
            volumes.append(new[0].id)
            copies[new[0].id] = try #require(new[0].editions.first?.remoteURL)
        }
        self.environment = environment
        self.volumes = volumes
        self.copies = copies
    }

    /// The screen that lists all imports.
    func importsScreen() throws -> HostedScreen {
        let source = try #require(environment.sources.first { $0.kind == .local })
        return screen { LocalImportsManagementView(source: source) }
    }

    func screen(ofSeries title: String) throws -> HostedScreen {
        let series = try #require(environment.series.first { $0.title == title })
        return screen { SeriesDetailView(series: series) }
    }

    /// The volumes that the database still has.
    var stored: [String] {
        get throws { try volumes.filter { try environment.catalogStore.fetchVolume(id: $0, includeEPUB: true) != nil } }
    }

    /// The volumes whose copy is still on the device.
    var withFiles: [String] {
        volumes.filter { exists(copies[$0]) }
    }

    /// The volumes whose copy still has its directory, which nothing would remove once the volume is gone.
    var withDirectories: [String] {
        volumes.filter { exists(copies[$0]?.deletingLastPathComponent()) }
    }

    /// The volumes that have a saved place.
    var withPlaces: [String] {
        get throws {
            try volumes.filter {
                try environment.progressStore.fetchProgress(volumeID: $0, editionKey: "default") != nil
            }
        }
    }

    func savePlaces() throws {
        for volume in volumes {
            let place = ReadingProgress(
                volumeID: volume, editionKey: "default", pageIndex: 0, totalPages: 3, isCompleted: false
            )
            try environment.progressStore.saveProgress(place, needsSync: false)
        }
    }

    private func exists(_ place: URL?) -> Bool {
        place.map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    private func screen(@ViewBuilder _ page: () -> some View) -> HostedScreen {
        HostedScreen(NavigationStack(root: page).environment(environment), size: HostedScreen.tallSize)
    }

    private static func write(_ file: File, in directory: URL) throws -> URL {
        let url: URL
        let entries: [(path: String, content: Data)]
        switch file {
        case let .comic(title, pageCount):
            url = directory.appendingPathComponent("\(title).cbz")
            entries = (1...pageCount).map { ("\($0).png", PagesOfPictures.page) }
        case let .book(title, author):
            url = directory.appendingPathComponent("\(title).epub")
            entries = [
                ("META-INF/container.xml", """
                <?xml version="1.0"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
                <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
                """),
                ("content.opf", """
                <?xml version="1.0"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
                <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(title)</dc:title><dc:creator>\(author)</dc:creator></metadata>
                <manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>
                <spine><itemref idref="c"/></spine></package>
                """),
                ("c.xhtml", "<html><body><p>The harbour was quiet.</p></body></html>"),
            ].map { ($0, Data($1.utf8)) }
        }
        try Archive.write(entries, to: url)
        return url
    }
}
#endif
