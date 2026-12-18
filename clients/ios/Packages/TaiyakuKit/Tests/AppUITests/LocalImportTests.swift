import Foundation
import SwiftUI
import Testing
import ZIPFoundation
@testable import AppUI
@testable import CoreModels
@testable import DownloadEngine
@testable import Storage

@Suite("Importing several files", .serialized)
struct LocalImportTests {
    private static let png = Data([
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
        0xDE, 0x00, 0x00, 0x00, 0x0C, 0x49, 0x44, 0x41, 0x54, 0x08, 0xD7, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
        0x00, 0x03, 0x01, 0x01, 0x00, 0x18, 0xDD, 0x8D, 0xB0, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E,
        0x44, 0xAE, 0x42, 0x60, 0x82,
    ])

    @Test("A file that cannot be read does not stop the rest, and the report names it")
    @MainActor
    func everyFileIsTried() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        let report = try await env.importLocalArchives(files)

        #expect(report.importedCount == 3)
        #expect(report.failures.map(\.fileName) == ["b.cbz", "gone.cbz"])
        #expect(Set(env.series.map(\.title)) == ["a", "c", "d"])
        #expect(try importedDirectories(in: temp).count == 3)
        let lines = report.summary.components(separatedBy: "\n")
        #expect(lines.count == 5)
        #expect(lines[0] == "Imported 3 of 5 files into Local Imports.")
        #expect(lines[2] == "Not imported:")
        #expect(lines[3] == "“b.cbz” does not contain readable comic pages or EPUB chapters.")
        #expect(lines[4] == "“gone.cbz”: It is no longer where it was. Find it in Files, then choose it again.")
    }

    @Test("Choosing the same files again adds only the one that failed")
    @MainActor
    func retryAddsNoSecondCopy() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives(files)
        let volumeID = try #require(env.series.first { $0.title == "a" }?.standaloneVolumeID)
        try env.progressStore.saveProgress(ReadingProgress(volumeID: volumeID, editionKey: "default", pageIndex: 1, totalPages: 2))

        try FileManager.default.removeItem(at: files[1])
        try makeComic(at: files[1], pages: 4)
        let report = try await env.importLocalArchives(Array(files.prefix(4)))

        #expect(report.importedCount == 1)
        #expect(report.alreadyImported == ["a.cbz", "c.cbz", "d.cbz"])
        #expect(report.failures.isEmpty)
        #expect(report.summary == """
            Imported 1 of 4 files into Local Imports.

            Already in Local Imports:
            “a.cbz”
            “c.cbz”
            “d.cbz”
            """)
        #expect(env.series.count == 4)
        for series in env.series {
            let volumes = try env.catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true)
            #expect(volumes.count == 1, "\(series.title)")
        }
        #expect(env.series.first { $0.title == "a" }?.standaloneVolumeID == volumeID)
        #expect(try env.progressStore.fetchProgress(volumeID: volumeID, editionKey: "default")?.pageIndex == 1)
    }

    @Test("The same book is recognised under another file name; a comic under another name is a new one")
    @MainActor
    func renamedFiles() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let comic = temp.appendingPathComponent("comic.cbz"), book = temp.appendingPathComponent("book.epub")
        try makeComic(at: comic, pages: 2)
        try makeBook(at: book, title: "Kokoro")
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives([comic, book])

        let renamedComic = temp.appendingPathComponent("comic 2.cbz"), renamedBook = temp.appendingPathComponent("book 2.epub")
        try FileManager.default.moveItem(at: comic, to: renamedComic)
        try FileManager.default.moveItem(at: book, to: renamedBook)
        let report = try await env.importLocalArchives([renamedComic, renamedBook])

        #expect(report.importedCount == 1)
        #expect(report.alreadyImported == ["book 2.epub"])
        #expect(Set(env.series.map(\.title)) == ["comic", "comic 2", "Kokoro"])
    }

    @Test("Files of one name and length but other pages are both imported")
    @MainActor
    func sameNameDifferentPages() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let first = temp.appendingPathComponent("one/v.cbz"), second = temp.appendingPathComponent("two/v.cbz")
        var changed = Self.png
        changed[45] ^= 0xFF
        try makeArchive(at: first, entries: [("001.png", Self.png)])
        try makeArchive(at: second, entries: [("001.png", changed)])
        #expect(try Data(contentsOf: first).count == Data(contentsOf: second).count)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        let report = try await env.importLocalArchives([first, second])

        #expect(report.importedCount == 2)
        #expect(env.series.first?.volumeCount == 2)
    }

    @Test("A repaired file goes in beside its damaged copy, and is recognised after that", arguments: ["cbz", "epub"])
    @MainActor
    func repairedFileIsImported(fileExtension: String) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let repaired = temp.appendingPathComponent("repaired/v.\(fileExtension)")
        let damaged = temp.appendingPathComponent("damaged/v.\(fileExtension)")
        try makeLargeFile(at: repaired)
        let contents = try Data(contentsOf: repaired)
        // A hole that no sample touches: the lengths, the directories and every sample are the same.
        let ranges = ImportedCopyIndex.sampledRanges(length: contents.count)
        let hole = ranges[7].upperBound..<ranges[8].lowerBound
        #expect(hole.count > 64 << 10)
        var broken = contents
        broken.replaceSubrange(hole, with: Data(count: hole.count))
        try FileManager.default.createDirectory(at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true)
        try broken.write(to: damaged)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        #expect(try await env.importLocalArchives([damaged]).importedCount == 1)

        let report = try await env.importLocalArchives([repaired])
        #expect(report.importedCount == 1)
        #expect(report.alreadyImported.isEmpty)
        let library = try importedDirectories(in: temp).map {
            try Data(contentsOf: temp.appendingPathComponent("LocalLibrary/local/\($0)/default.\(fileExtension)"))
        }
        #expect(Set(library) == [contents, broken])

        for file in [damaged, repaired] {
            let again = try await env.importLocalArchives([file])
            #expect(again.importedCount == 0)
            #expect(again.alreadyImported == ["v.\(fileExtension)"])
        }
    }

    @Test("A reason never shows a database statement or where the app keeps its files")
    @MainActor
    func reasonsAreReadable() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try Array(makeFiles(in: temp).prefix(3))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: files[2].path)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON volumes BEGIN SELECT RAISE(ABORT, 'full'); END")
        }

        let report = try await env.importLocalArchives(files)

        #expect(report.failures.map(\.fileName) == ["a.cbz", "b.cbz", "c.cbz"])
        #expect(report.failures.map(\.reason) == [
            "It could not be saved to Local Imports. Close and reopen the app, then choose it again.",
            "“b.cbz” does not contain readable comic pages or EPUB chapters.",
            "The app is not allowed to open it. Copy it to another place in Files, then choose the copy.",
        ])
    }

    @Test("An import that cannot even begin names every file")
    @MainActor
    func refusedSourceIsReported() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try Array(makeFiles(in: temp).prefix(2))
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON sources BEGIN SELECT RAISE(ABORT, 'full'); END")
        }

        let report = try await env.importLocalArchives(files)

        #expect(report.failures.map(\.fileName) == ["a.cbz", "b.cbz"])
        #expect(report.failures.allSatisfy { $0.reason.hasPrefix("It could not be saved to Local Imports.") })
    }

    @Test("An import the database refuses leaves no copy behind and does not stop the rest")
    @MainActor
    func refusedRowLeavesNoCopy() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try Array(makeFiles(in: temp).prefix(1))
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON volumes BEGIN SELECT RAISE(ABORT, 'full'); END")
        }

        let report = try await env.importLocalArchives(files)

        #expect(report.failures.map(\.fileName) == ["a.cbz"])
        #expect(try importedDirectories(in: temp).isEmpty)
    }

    @Test("Files are compared off the main thread, and cancelling stops the comparison")
    @MainActor
    func comparisonIsCancellable() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let file = temp.appendingPathComponent("v.cbz"), held = temp.appendingPathComponent("library/one/default.cbz")
        try makeLargeFile(at: file)
        try FileManager.default.createDirectory(at: held.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: file, to: held)
        let copies = ImportedCopyIndex(directory: temp.appendingPathComponent("library"))

        let copy = try await copies.copy(of: file) { _ in !Thread.isMainThread }
        #expect(copy?.resolvingSymlinksInPath() == held.resolvingSymlinksInPath())

        let comparison = Task {
            try await copies.copy(of: file) { _ in
                // The comparison of the two files is what comes next.
                withUnsafeCurrentTask { $0?.cancel() }
                return true
            }
        }
        await #expect(throws: CancellationError.self) { try await comparison.value }
    }

    @Test("A cancelled import stops, and is not reported as files that failed or were already there")
    @MainActor
    func cancelledImportThrows() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        let importing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await env.importLocalArchives(files)
        }

        await #expect(throws: CancellationError.self) { try await importing.value }
        #expect(env.series.isEmpty)
    }

    @Test("A second import does not start while one runs, and leaves the first one alone")
    @MainActor
    func importsDoNotOverlap() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }

        let first = Task { try await env.importLocalArchives(files) }
        // Both tasks run on the main actor, so this one begins when the first import waits for the disk.
        let second = Task {
            #expect(env.isImportingLocalArchives)
            let error = await #expect(throws: AppEnvironmentError.self) {
                try await env.importLocalArchives([files[0]])
            }
            #expect(error?.localizedDescription.hasPrefix("Another import is still running.") == true)
            #expect(env.isImportingLocalArchives)
        }
        await second.value
        let report = try await first.value

        #expect(report.importedCount == 3)
        #expect(env.localImportReport == report)
        #expect(try importedDirectories(in: temp).count == 3)
    }

    @Test("Another import can start once one has finished, failed or been cancelled")
    @MainActor
    func importsFollowEachOther() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE INSERT ON sources BEGIN SELECT RAISE(ABORT, 'full'); END")
        }
        #expect(try await env.importLocalArchives(files).outcome == .nothingImported)
        #expect(!env.isImportingLocalArchives)
        try await env.database.dbQueue.write { try $0.execute(sql: "DROP TRIGGER refuse") }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await env.importLocalArchives(files)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(!env.isImportingLocalArchives)

        #expect(try await env.importLocalArchives([files[0]]).importedCount == 1)
        #expect(!env.isImportingLocalArchives)
        #expect(try await env.importLocalArchives([files[2]]).importedCount == 1)
    }

    @Test("A large archive is compared by samples that always include its end")
    func sampledRanges() {
        #expect(ImportedCopyIndex.sampledRanges(length: 4096).isEmpty)

        let length = 300 << 20
        let ranges = ImportedCopyIndex.sampledRanges(length: length)
        #expect(ranges.first?.lowerBound == 0)
        #expect(ranges.last?.upperBound == length)
        #expect(ranges.map(\.count).reduce(0, +) < 2 << 20)
        #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.upperBound <= $1.lowerBound })
    }

    @Test("The heading and the summary fit what happened")
    func summaries() {
        #expect(LocalImportReport(importedCount: 1).summary == "Imported 1 file into Local Imports.")
        let all = LocalImportReport(importedCount: 2)
        #expect(all.title == "Import Complete")
        #expect(all.summary == "Imported 2 files into Local Imports.")

        let nothingNew = LocalImportReport(alreadyImported: ["a.cbz"])
        #expect(nothingNew.title == "Nothing New to Import")
        #expect(nothingNew.summary == "Already in Local Imports:\n“a.cbz”")

        let some = LocalImportReport(
            importedCount: 1,
            alreadyImported: ["a.cbz"],
            failures: [.init(fileName: "b.cbz", reason: "The disk is full."), .init(fileName: "c.cbz", reason: "“c.cbz” is not readable.")]
        )
        #expect(some.title == "Some Files Were Not Imported")
        #expect(some.summary == """
            Imported 1 of 4 files into Local Imports.

            Not imported:
            “b.cbz”: The disk is full.
            “c.cbz” is not readable.

            Already in Local Imports:
            “a.cbz”
            """)

        let none = LocalImportReport(failures: [.init(fileName: "b.cbz", reason: "The disk is full.")])
        #expect(none.title == "No Files Were Imported")
        #expect(none.summary == "Not imported:\n“b.cbz”: The disk is full.")
    }

    @Test("A long list names the first files and counts the rest")
    func longLists() {
        let names = (1...5).map { "\($0).cbz" }
        let report = LocalImportReport(
            importedCount: 1,
            alreadyImported: names,
            failures: names.prefix(4).map { .init(fileName: $0, reason: "No.") }
        )
        #expect(report.summary == """
            Imported 1 of 10 files into Local Imports.

            Not imported:
            “1.cbz”: No.
            “2.cbz”: No.
            “3.cbz”: No.
            and 1 more

            Already in Local Imports:
            “1.cbz”
            “2.cbz”
            “3.cbz”
            and 2 more
            """)
    }

    @Test("Errors are told apart by what the person can do about them")
    func reasons() {
        let underlying = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        let wrapped = NSError(domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError, userInfo: [NSUnderlyingErrorKey: underlying])
        for error in [CocoaError(.fileWriteOutOfSpace), wrapped] as [any Error] {
            #expect(LocalImportReport.reason(for: error) == "There is not enough free space. Free some up, then choose it again.")
        }
        #expect(LocalImportReport.reason(for: CocoaError(.fileReadNoSuchFile)).hasPrefix("It is no longer where it was."))
        #expect(LocalImportReport.reason(for: CocoaError(.fileWriteNoPermission)).hasPrefix("The app is not allowed to open it."))
        #expect(LocalImportReport.reason(for: URLError(.timedOut)).hasPrefix("It could not be copied into Local Imports."))
    }

    @Test("A database that is out of space is told apart from one that refused the row")
    @MainActor
    func fullDatabase() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.database.dbQueue.writeWithoutTransaction { db in
            let pages = try Int.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            try db.execute(sql: "PRAGMA max_page_count = \(pages)")
        }
        let name = String(repeating: "x", count: 20_000)

        let error = #expect(throws: (any Error).self) {
            try env.catalogStore.upsertSources([Source(id: "big", kind: .opds, name: name)])
        }
        #expect(LocalImportReport.reason(for: try #require(error)).hasPrefix("There is not enough free space."))
    }

    @Test("The error behind a reason is logged")
    func errorsAreLogged() {
        var report = LocalImportReport()
        var logged: [String] = []
        report.addFailure(of: "a.cbz", error: NSError(domain: "taiyaku.test", code: 4711)) { fileName, error in
            let error = error as NSError
            logged.append("\(fileName): \(error.domain) \(error.code)")
        }

        #expect(logged == ["a.cbz: taiyaku.test 4711"])
        #expect(report.failures.map(\.fileName) == ["a.cbz"])
    }

    @Test("The result goes away with Local Imports, also when no file went in", arguments: [["a.cbz"], ["b.cbz"]])
    @MainActor
    func resultGoesWithLocalImports(names: [String]) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp).filter { names.contains($0.lastPathComponent) }
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        let report = try await env.importLocalArchives(files)
        #expect(env.localImportReport == report)

        env.reloadFromStore()
        #expect(env.localImportReport == report)

        try env.deleteSource(try #require(env.sources.first { $0.kind == .local }))
        #expect(env.localImportReport == nil)
    }

    @Test("The result goes away with a file that it says is in Local Imports", arguments: [false, true])
    @MainActor
    func resultGoesWithItsFile(isSecondImport: Bool) async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try Array(makeFiles(in: temp).prefix(3))
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives(files)
        if isSecondImport {
            #expect(try await env.importLocalArchives(files).importedCount == 0)
        }
        #expect(env.localImportReport != nil)

        let directory = try #require(importedDirectories(in: temp).first)
        try FileManager.default.removeItem(at: temp.appendingPathComponent("LocalLibrary/local/\(directory)"))
        env.reloadFromStore()

        #expect(env.localImportReport == nil)
    }

    @Test("No result is shown when a file it names went away before the import ended")
    @MainActor
    func fileGoneDuringTheImport() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives([files[0], files[3]])
        let first = try #require(env.series.first { $0.title == "a" }?.standaloneVolumeID)
        let last = try #require(env.series.first { $0.title == "d" }?.standaloneVolumeID)
        let firstCopy = temp.appendingPathComponent("LocalLibrary/local/\(first.components(separatedBy: ":").last!)")
        // The import asks the catalog about the last file once it is done with the first.
        try await env.database.dbQueue.write { db in
            db.trace { event in
                guard event.expandedDescription.contains(last) else { return }
                try? FileManager.default.removeItem(at: firstCopy)
            }
        }

        let report = try await env.importLocalArchives([files[0], files[3]])

        #expect(report.alreadyImported == ["a.cbz", "d.cbz"])
        #expect(env.localImportReport == nil)
    }

    @Test("A new import takes the last result away before it has one of its own")
    @MainActor
    func newImportClearsTheResult() async throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let files = try makeFiles(in: temp)
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        try await env.importLocalArchives(files)
        try await env.importLocalArchives([])
        #expect(env.localImportReport != nil)

        let importing = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await env.importLocalArchives(files)
        }

        await #expect(throws: CancellationError.self) { try await importing.value }
        #expect(env.localImportReport == nil)
    }

    @Test("A result is announced unless the alert says it")
    func announcements() {
        #expect(LocalImportReport(importedCount: 2).announcement == "Import Complete")
        #expect(LocalImportReport(alreadyImported: ["a.cbz"]).announcement == "Nothing New to Import")
        let failure = LocalImportReport.Failure(fileName: "b.cbz", reason: "No.")
        #expect(LocalImportReport(importedCount: 1, failures: [failure]).announcement == nil)
        #expect(LocalImportReport(failures: [failure]).announcement == nil)
    }

    #if canImport(UIKit)
    @Test("The icon and the close button stay at the top of a long result", arguments: [DynamicTypeSize.large, .accessibility5])
    @MainActor
    func longResultLayout(textSize: DynamicTypeSize) throws {
        let names = (1...5).map { "[Publisher] A Long Series Name - Volume \($0) (Digital).cbz" }
        let report = LocalImportReport(
            importedCount: 1,
            alreadyImported: names,
            failures: names.map { .init(fileName: $0, reason: LocalImportReport.reason(for: CocoaError(.fileReadNoPermission))) }
        )
        let renderer = ImageRenderer(content: LocalImportReportRow(report: report, onClose: {})
            .frame(width: 320)
            .background(.white)
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, textSize))
        renderer.scale = 1
        let image = try #require(renderer.cgImage)

        #expect(image.height > 400)
        // Only the icon reaches the leading edge, and only the close button the trailing one.
        let icon = try #require(try lastInkedRow(of: image, columns: 0..<6))
        let closeButton = try #require(try lastInkedRow(of: image, columns: 314..<320))
        #expect(icon < 100)
        #expect(closeButton < 100)
    }

    /// The lowest row with something drawn on the white background in any of `columns`.
    private func lastInkedRow(of image: CGImage, columns: Range<Int>) throws -> Int? {
        var pixels = [UInt8](repeating: 0, count: image.width * image.height)
        let context = try #require(CGContext(
            data: &pixels, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (0..<image.height).last { row in columns.contains { pixels[row * image.width + $0] < 230 } }
    }
    #endif

    @Test("The root alert has the import's heading only for the import's message")
    @MainActor
    func rootAlertHeading() throws {
        let temp = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (env, defaults) = try makeEnvironment(in: temp)
        defer { defaults.cleanup() }
        env.presentRootAlert(title: "Some Files Were Not Imported", message: "Not imported:")
        #expect(env.lastErrorMessage == "Not imported:")
        #expect(env.rootAlertTitle == "Some Files Were Not Imported")

        // The alert is still on screen while it goes away.
        env.lastErrorMessage = nil
        #expect(env.rootAlertTitle == "Some Files Were Not Imported")
        env.lastErrorMessage = "The server is offline."
        #expect(env.rootAlertTitle == "Something Went Wrong")
    }

    // MARK: - Fixtures

    /// Five chosen files: three good ones, with one that is no archive and one that has vanished among them.
    private func makeFiles(in temp: URL) throws -> [URL] {
        let files = ["a.cbz", "b.cbz", "c.cbz", "d.cbz", "gone.cbz"].map { temp.appendingPathComponent("picked/\($0)") }
        try makeComic(at: files[0], pages: 2)
        try Data("Rar!".utf8).write(to: files[1])
        try makeComic(at: files[2], pages: 2)
        try makeComic(at: files[3], pages: 3)
        return files
    }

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

    private func importedDirectories(in temp: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: temp.appendingPathComponent("LocalLibrary/local").path)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeComic(at url: URL, pages: Int) throws {
        try makeArchive(at: url, entries: (1...pages).map { ("\($0).png", Self.png) })
    }

    /// A comic or a book, as its file extension says, that is too long to be sampled whole.
    private func makeLargeFile(at url: URL) throws {
        var filler = Data(count: 6 << 20)
        filler.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        if url.pathExtension == "epub" {
            try makeBook(at: url, title: "Kokoro", extraEntries: [("plate.png", filler)])
        } else {
            try makeArchive(at: url, entries: [("001.png", Self.png), ("002.png", filler)])
        }
    }

    private func makeBook(at url: URL, title: String, extraEntries: [(String, Data)] = []) throws {
        try makeArchive(at: url, entries: [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles><rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """.utf8)),
            ("content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(title)</dc:title><dc:language>ja</dc:language><dc:identifier id="uid">urn:x:1</dc:identifier>
              </metadata>
              <manifest><item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8)),
            ("ch1.xhtml", Data("<html><body><p>Chapter 1</p></body></html>".utf8)),
        ] + extraEntries)
    }

    private func makeArchive(at url: URL, entries: [(String, Data)]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let archive = try Archive(url: url, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
    }
}
