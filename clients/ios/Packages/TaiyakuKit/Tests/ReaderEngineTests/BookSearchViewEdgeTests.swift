import ArchiveReader
import Foundation
import os
import Testing
@testable import ReaderEngine

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BookSearchViewEdgeTests {
    private struct Unreadable: Error {}

    private nonisolated static func results(_ query: String) -> EPUBSearchResults {
        let locator = EPUBSearchLocator(
            spineIndex: 0,
            occurrenceInChapter: 0,
            chapterTitle: "Chapter 1",
            utf16Start: 10,
            utf16Length: query.utf16.count,
            chapterUTF16Length: 100
        )
        return EPUBSearchResults(
            query: query,
            groups: [],
            displayedMatches: [],
            allLocators: [locator],
            totalMatchCount: 1,
            hitMaxTotalCap: false
        )
    }

    private static func archive(at url: URL, chapters: [String]) throws -> EPUBArchive {
        let items = chapters.indices.map {
            "<item id=\"c\($0)\" href=\"c\($0).xhtml\" media-type=\"application/xhtml+xml\"/>"
        }
        let spine = chapters.indices.map { "<itemref idref=\"c\($0)\"/>" }
        let entries = [
            ("META-INF/container.xml", """
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
            <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/>
            </rootfiles></container>
            """),
            ("content.opf", """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Book</dc:title></metadata>
            <manifest>\(items.joined())</manifest><spine>\(spine.joined())</spine></package>
            """),
        ] + chapters.enumerated().map { chapter in
            ("c\(chapter.offset).xhtml", """
            <html xmlns="http://www.w3.org/1999/xhtml"><head><title>Chapter</title></head>
            <body><p>\(chapter.element)</p></body></html>
            """)
        }
        try EndOfVolumeTests.writeStoredZIP(to: url, entries: entries.map { ($0.0, Data($0.1.utf8)) })
        return try EPUBArchive(fileURL: url)
    }

    private func controller(_ provider: @escaping BookSearchController.SearchProvider) -> BookSearchController {
        BookSearchController(archiveURL: URL(fileURLWithPath: "/tmp/edge.epub"), searchProvider: provider)
    }

    @Test func eachBookIsSearchedInItsOwnText() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookSearchViewEdgeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let first = try Self.archive(
            at: directory.appendingPathComponent("first.epub"),
            chapters: ["A lantern in the hall.", "No light. The lantern again."]
        )
        let second = try Self.archive(
            at: directory.appendingPathComponent("second.epub"),
            chapters: ["One lantern."]
        )

        let controller = BookSearchController(archive: first)
        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.results?.allLocators.map(\.spineIndex) == [0, 1])

        controller.updateArchive(first)
        #expect(controller.query == "lantern")
        #expect(controller.results?.totalMatchCount == 2)

        controller.updateArchive(second)
        #expect(controller.activeArchiveURL == second.fileURL)
        #expect(controller.query.isEmpty)
        #expect(controller.results == nil)
        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.statusText == "1 match")
    }

    @Test func aSearchThatFailsEndsAndTakesTheMatchesBeforeItAway() async {
        let controller = controller { query in
            guard query == "lantern" else { throw Unreadable() }
            return Self.results(query)
        }
        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.selectMatch(at: 0) != nil)

        await controller.runSearchImmediately(query: "candle")
        #expect(!controller.isSearching)
        #expect(controller.results?.allLocators.isEmpty ?? true)
        #expect(!controller.hasActiveHighlight)
    }

    @Test func aSearchGivenUpShowsNothingThoughItsMatchesStillCome() async throws {
        let isRunning = OSAllocatedUnfairLock(initialState: false)
        let (stream, _) = AsyncStream<Void>.makeStream()
        let controller = controller { query in
            isRunning.withLock { $0 = true }
            // Ends when the task is cancelled, and does not throw.
            for await _ in stream {}
            return Self.results(query)
        }
        let search = Task<Void, any Error> { await controller.runSearchImmediately(query: "lantern") }
        try await waitUntil("the search ran") { isRunning.withLock { $0 } }
        #expect(controller.isSearching)

        search.cancel()
        try await outcome(of: search, "the search ended").get()
        #expect(!controller.isSearching)
        #expect(controller.results == nil)
    }

    @Test func aQueryTooShortToSearchForTakesTheMatchesAway() async {
        let controller = controller { Self.results($0) }
        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.selectMatch(at: 0) != nil)

        await controller.runSearchImmediately(query: "l")
        #expect(controller.results == nil)
        #expect(controller.activeMatchIndex == nil)
        #expect(!controller.isSearching)
    }

    @Test func aMatchThatIsNotThereIsNotGoneTo() async {
        let controller = controller { Self.results($0) }
        #expect(controller.selectMatch(at: 0) == nil)
        #expect(controller.stepMatch(delta: 1, currentChapter: 0, currentProgress: 0) == nil)

        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.selectMatch(at: 1) == nil)
        #expect(controller.activeMatchIndex == nil)
        #expect(!controller.hasRecordedBackStackForSession)
    }

    @Test func theSameQueryAgainIsNotSearchedForTwice() async {
        let searches = OSAllocatedUnfairLock<[String]>(initialState: [])
        let controller = controller { query in
            searches.withLock { $0.append(query) }
            return Self.results(query)
        }
        await controller.runSearchImmediately(query: "lantern")
        #expect(controller.selectMatch(at: 0) != nil)

        controller.scheduleSearch(query: " lantern ", debounceNanoseconds: 0)
        #expect(!controller.isSearching)
        #expect(controller.activeMatchIndex == 0)
        #expect(searches.withLock { $0 } == ["lantern"])
    }
}
