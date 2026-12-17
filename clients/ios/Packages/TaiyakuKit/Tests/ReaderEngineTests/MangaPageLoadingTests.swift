#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
@testable import ReaderEngine

/// A page's load can be cancelled while its cell lives on, so these follow a page until its cell shows
/// the image or the error.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MangaPageLoadingTests {
    private nonisolated static let portrait = CGSize(width: 80, height: 120)
    private nonisolated static let strip = CGSize(width: 80, height: 400)

    struct Paging: Sendable {
        let mode: PageLayoutMode
        var direction: ReadingDirection = .ltr
        /// How far the reader goes back. Cells one step away are kept, farther ones are reused.
        var stepsAway = 1
        /// Whether the page loads while the reader is away from it, or only once they are back.
        var loadsWhileAway = false
        var memoryRunsLow = false
    }

    // MARK: - Leaving a page before it has loaded

    @Test(arguments: [
        Paging(mode: .single),
        Paging(mode: .single, direction: .rtl),
        Paging(mode: .doubleSpread, direction: .rtl),
        Paging(mode: .single, loadsWhileAway: true),
        Paging(mode: .doubleSpread, direction: .rtl, loadsWhileAway: true),
        Paging(mode: .single, stepsAway: 5),
        Paging(mode: .single, memoryRunsLow: true),
        Paging(mode: .doubleSpread, direction: .rtl, loadsWhileAway: true, memoryRunsLow: true),
    ])
    func pageLeftWhileLoadingShowsItsImageOnReturn(paging: Paging) async throws {
        let later = Set(6..<20)
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: later,
            layoutMode: paging.mode,
            readingDirection: paging.direction
        )
        try await reader.wait { $0.display(of: 4) == .image }
        try reader.step(.forward) { $0.page >= 6 }
        let target = reader.page
        try await Task.sleep(for: .milliseconds(50))
        #expect(reader.display(of: target) == .spinner)

        for _ in 0..<paging.stepsAway {
            reader.step(.backward)
            try await Task.sleep(for: .milliseconds(50))
        }
        if paging.loadsWhileAway {
            reader.release(later)
            try await Task.sleep(for: .milliseconds(200))
        }
        if paging.memoryRunsLow {
            NotificationCenter.default.post(
                name: UIApplication.didReceiveMemoryWarningNotification,
                object: UIApplication.shared
            )
            await reader.cache.clearAll()
            try await Task.sleep(for: .milliseconds(50))
        }
        for _ in 0..<paging.stepsAway { reader.step(.forward) }
        #expect(reader.page == target)
        reader.release(later)

        try await reader.wait { $0.display(of: target) == .image }
    }

    /// The half that had loaded is still in the cell, whatever the cache has dropped since.
    @Test func halfASpreadStaysWhileTheOtherIsAskedForAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 3,
            heldPages: Set(5..<20),
            layoutMode: .doubleSpread
        )
        reader.step(.forward)
        let pair = [5, 6]
        #expect(reader.controller.currentSnapshot.slots.contains(.pair(leading: 5, trailing: 6)))
        #expect(pair.contains(reader.page))
        reader.release([5])
        try await reader.wait { $0.images(of: 6).count == 1 }

        reader.step(.backward)
        try await Task.sleep(for: .milliseconds(50))
        await reader.cache.clearAll()
        reader.step(.forward)
        #expect(reader.images(of: 6).count == 1)
        reader.release([6])
        try await reader.wait { $0.display(of: 6) == .image }
    }

    @Test func pageScrolledAwayWhileLoadingShowsItsImageOnReturn() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 60),
            initialPage: 20,
            heldPages: [22]
        )
        try await reader.waitForHeights(of: 17...21)
        for _ in 0..<3 {
            reader.scroll(by: reader.top(of: 22) - 400)
            try await Task.sleep(for: .milliseconds(50))
            #expect(reader.display(of: 22) == .spinner)
            reader.scroll(by: reader.top(of: 22) - 900)
            try await Task.sleep(for: .milliseconds(50))
        }
        reader.scroll(by: reader.top(of: 22) - 400)
        reader.release([22])

        try await reader.wait { $0.display(of: 22) == .image }
    }

    /// The current page grows as it loads and pushes the next one off the screen with its load under way.
    @Test func pagePushedOffScreenByTheCurrentOneStillLoads() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.strip, count: 60),
            initialPage: 25,
            heldPages: [25, 26]
        )
        try await Task.sleep(for: .milliseconds(100))
        #expect(reader.display(of: 26) == .spinner)
        reader.release([25])
        try await reader.waitForHeights(of: 25...25)
        #expect(reader.top(of: 26) > 852)
        try await Task.sleep(for: .milliseconds(50))

        reader.release([26])
        try await reader.waitForHeights(of: 26...26)
        #expect(reader.savedPages == [])
        reader.scroll(by: reader.top(of: 26))
        #expect(reader.display(of: 26) == .image)
    }

    /// The cell asks for the page first here, and the prefetch window comes to it later.
    @Test func pageAskedForBeforeThePrefetchStillLoadsWhenItsCellLeaves() async throws {
        let provider = StripProvider(sizes: Array(repeating: Self.portrait, count: 10), held: [5])
        let cache = PagePrefetchCache()
        let cell = Task { try await cache.image(for: 5, editionKey: "raw", provider: provider) }
        try await waitUntil("page 5 was asked for") { provider.requestedPages.contains(5) }
        await cache.prefetch(around: 4, pageCount: 10, editionKey: "raw", provider: provider)
        cell.cancel()
        _ = try await outcome(of: cell, "the cell let go of the page")
        try await Task.sleep(for: .milliseconds(50))

        provider.release([5])
        for _ in 0..<100 where cache.cachedImage(editionKey: "raw", pageIndex: 5) == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(cache.cachedImage(editionKey: "raw", pageIndex: 5) != nil)
    }

    // MARK: - A load cancelled under a page on screen

    @Test func pageWhoseLoadIsCancelledUnderItIsAskedForAgain() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: [4],
            layoutMode: .single
        )
        try await Task.sleep(for: .milliseconds(100))
        await reader.cache.cancelAll()
        try await Task.sleep(for: .milliseconds(50))
        reader.release([4])

        try await reader.wait { $0.display(of: 4) == .image }
    }

    @Test func pageWhoseLoadIsAlwaysCancelledShowsItsError() async throws {
        let reader = try await Reader(
            pages: Array(repeating: Self.portrait, count: 20),
            initialPage: 4,
            heldPages: Set(0..<20),
            layoutMode: .single
        )
        reader.provider.fail(with: URLError(.cancelled))
        reader.release(Set(0..<20))

        try await reader.wait { $0.display(of: 4) == .error }
    }
}
#endif
