#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import AppUI
@testable import ReaderEngine
import Storage
import TaiyakuAPI

/// What the app keeps and sends when a book opens and nobody has turned a page yet.
@Suite(.serialized, .timeLimit(.minutes(2)))
@MainActor
struct BookOpeningSaveTests {
    typealias Reader = BookLastPageSaveTests.Reader

    @Test func aFinishedBookStaysFinishedUntilAPageIsTurned() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        try await finish(volume, in: harness)
        let sent = harness.server.puts.count

        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        try #require(reader.reported?.bookLocator?.blockIndex == 0 && reader.reported?.isCompleted == false)
        session.close()
        await session.serverCheck?.value
        await harness.env.waitForPendingProgressSyncs()

        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
        #expect(harness.server.puts.count == sent)
        #expect(harness.server.isFinished("en"))
    }

    @Test func theFirstTurnInAFinishedBookIsSaved() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        try await finish(volume, in: harness)

        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        let opened = reader.reported
        reader.controller.turnToNextPage()
        try await reader.wait { reader.reported != opened }
        await harness.env.waitForPendingProgressSyncs()

        let place = try #require(reader.reported)
        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == false)
        #expect(stored?.pageIndex == place.pageIndex)
        #expect(harness.server.puts.last?.body.slot == place.pageIndex)
        #expect(!harness.server.isFinished("en"))
    }

    @Test func aNewBookIsBegunByItsFirstTurn() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        await harness.env.waitForPendingProgressSyncs()

        #expect(try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en") == nil)
        #expect(harness.server.puts.isEmpty)

        let opened = reader.reported
        reader.controller.turnToNextPage()
        try await reader.wait { reader.reported != opened }
        await harness.env.waitForPendingProgressSyncs()

        #expect(try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en") != nil)
        #expect(harness.server.puts.count == 1)
    }

    /// In the middle of a book the page has another number in the new view, and the reader reports it.
    @Test func aNewViewSavesNothingBeforeTheFirstTurn() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 20)
        let session = try await harness.openReader(volume, edition: "en", at: 10, isBook: true)
        let reader = Reader(volume, rows: 20, english: 20)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        try await reader.changeToOneEdition()
        session.close()
        await session.serverCheck?.value
        await harness.env.waitForPendingProgressSyncs()

        #expect(try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en") == nil)
        #expect(harness.server.puts.isEmpty)
    }

    /// No turn could finish it.
    @Test(arguments: [BookLayoutMode.paged, .scroll])
    func aBookOnOnePageIsFinishedByOpeningIt(layoutMode: BookLayoutMode) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 1)
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 1, english: 1, layoutMode: layoutMode)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        await harness.env.waitForPendingProgressSyncs()

        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
        #expect(harness.server.isFinished("en"))
    }

    /// The reader is told of the start of such a drag before it is ready, and does not take it for a turn then.
    @Test func aScrollThatBeganBeforeTheBookWasReadyIsSaved() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 40)
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 40, english: 10, layoutMode: .scroll)
        defer { reader.close() }
        reader.report(to: session)
        let web = reader.controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first
        let scrollView = try #require(web).scrollView
        try #require(!reader.controller.isDocumentReadyForTesting)
        reader.controller.scrollViewWillBeginDragging(scrollView)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        let opened = reader.reported

        let held = try heldScrollView(of: reader)
        held.contentOffset.y = 900
        reader.controller.scrollViewDidScroll(held)
        try await reader.wait { reader.reported != opened }
        await harness.env.waitForPendingProgressSyncs()

        let place = try #require(reader.reported)
        try #require(place.pageIndex > 0)
        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.pageIndex == place.pageIndex)
        #expect(harness.server.puts.last?.body.slot == place.pageIndex)
    }

    enum WayOn: CaseIterable, Sendable {
        case turn, swipe, step, pull
    }

    /// In a larger window than before, the place a book was left at can be on its last page.
    @Test(arguments: WayOn.allCases)
    func aBookThatOpensAtItsEndIsFinishedByReadingOn(way: WayOn) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 21)
        let session = try await harness.openReader(volume, edition: "en", at: 20, isBook: true)
        let isPaged = way == .turn || way == .swipe
        let reader = Reader(volume, rows: 21, english: 21, at: 20, layoutMode: isPaged ? .paged : .scroll)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        try #require(reader.reported?.isCompleted == true)
        await harness.env.waitForPendingProgressSyncs()
        try #require(harness.server.puts.isEmpty)
        #expect(try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en") == nil)

        switch way {
        case .turn, .step: reader.controller.turnToNextPage()
        case .swipe: try reader.swipe(.pastTheEnd)
        case .pull:
            let held = try heldScrollView(of: reader)
            reader.controller.scrollViewWillBeginDragging(held)
            held.contentOffset.y = held.contentSize.height - held.bounds.height + 60
            reader.controller.scrollViewDidScroll(held)
            try await Task.sleep(for: .milliseconds(500))
        }
        await harness.env.waitForPendingProgressSyncs()

        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
        #expect(harness.server.puts.count == 1)
        #expect(harness.server.isFinished("en"))
    }

    /// The place is a text block, so the report is the same as that of the opening.
    @Test func aScrollInsideTheFirstTextBlockBeginsABook() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 10)
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 40, english: 10, layoutMode: .scroll)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }

        let held = try heldScrollView(of: reader)
        reader.controller.scrollViewWillBeginDragging(held)
        held.contentOffset.y += 24
        reader.controller.scrollViewDidScroll(held)
        try await Task.sleep(for: .milliseconds(500))
        await harness.env.waitForPendingProgressSyncs()

        try #require(reader.reported?.pageIndex == 0)
        #expect(try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en") != nil)
        #expect(harness.server.puts.count == 1)
        #expect(session.hasMoved)
    }

    enum Nowhere: CaseIterable, Sendable {
        case touchInPages, pullInPages, touch, pull
        /// A scrolling book opens a margin below its top, and these go up there without a finger.
        case toTheTop, stepBack
    }

    /// The report of the next view has the time of the last move.
    @Test(arguments: Nowhere.allCases)
    func whatLeadsNowhereTakesNoFinish(way: Nowhere) async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 5)
        try await finish(volume, in: harness)
        let sent = harness.server.puts.count
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let isPaged = way == .touchInPages || way == .pullInPages
        let reader = Reader(volume, rows: 12, english: 5, layoutMode: isPaged ? .paged : .scroll)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }

        let held = try heldScrollView(of: reader)
        if !isPaged { try #require(held.contentOffset.y > 2) }
        switch way {
        case .touchInPages, .pullInPages:
            reader.controller.scrollViewWillBeginDragging(held)
            if way == .pullInPages { held.contentOffset.x = -200 }
            var target = CGPoint.zero
            reader.controller.scrollViewWillEndDragging(held, withVelocity: .zero, targetContentOffset: &target)
        case .touch, .pull:
            reader.controller.scrollViewWillBeginDragging(held)
            if way == .pull { held.contentOffset.y = -60 }
            reader.controller.scrollViewDidScroll(held)
            held.isHeld = false
            if way == .pull { held.contentOffset.y = 0 }
            reader.controller.scrollViewDidEndDragging(held, willDecelerate: false)
        case .toTheTop:
            held.isHeld = false
            held.contentOffset.y = 0
            reader.controller.scrollViewDidScroll(held)
        case .stepBack:
            reader.controller.turnToPreviousPage()
        }
        try await Task.sleep(for: .milliseconds(500))
        var preferences = reader.controller.preferences
        preferences.editionViewMode = .oneEdition
        reader.controller.applyPreferences(preferences)
        try await Task.sleep(for: .milliseconds(1000))
        try await reader.wait { reader.controller.isDocumentReadyForTesting }
        await harness.env.waitForPendingProgressSyncs()

        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
        #expect(harness.server.puts.count == sent)
    }

    @Test func largerTextTakesNoFinishFromABookOnOnePage() async throws {
        let harness = try await ProbeHarness()
        defer { harness.cleanup() }
        let volume = try harness.addMultiEditionVolume(isBook: true, pageCount: 8)
        let session = try await harness.openReader(volume, edition: "en", isBook: true)
        let reader = Reader(volume, rows: 8, english: 8, fontSize: 12)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.wait { reader.reported != nil }
        try #require(reader.controller.currentSnapshot.pageCount == 1)

        try await reader.changeFontSize(to: 34)
        try #require(reader.controller.currentSnapshot.pageCount > 1)
        await harness.env.waitForPendingProgressSyncs()

        let stored = try harness.env.progressStore.fetchProgress(volumeID: volume.id, editionKey: "en")
        #expect(stored?.isCompleted == true)
        #expect(harness.server.isFinished("en"))
    }

    /// The reader's own scroll view stays put: without a finger on it, its move would count as VoiceOver's.
    private func heldScrollView(of reader: Reader) throws -> HeldScrollView {
        let web = reader.controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first
        let scrollView = try #require(web).scrollView
        let held = HeldScrollView(frame: scrollView.frame)
        held.contentSize = scrollView.contentSize
        held.contentOffset = scrollView.contentOffset
        return held
    }

    /// A scroll view with a finger on it.
    private final class HeldScrollView: UIScrollView {
        var isHeld = true
        override var isDragging: Bool { isHeld }
    }

    private func finish(_ volume: Volume, in harness: ProbeHarness) async throws {
        let session = try await harness.openReader(volume, edition: "en", at: 0, isBook: true)
        let reader = Reader(volume, rows: 12, english: 5)
        defer { reader.close() }
        reader.report(to: session)
        try await reader.open()
        try await reader.goToTheLastPage(bySwipe: false)
        await harness.env.waitForPendingProgressSyncs()
        session.close()
        await harness.env.waitForPendingProgressSyncs()
        try #require(harness.server.isFinished("en"))
    }
}
#endif
