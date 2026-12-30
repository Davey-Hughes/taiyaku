#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// A scrolling book laid out anew goes back to the place that the reader scrolled or jumped to last.
    ///
    /// Read from the web page: the reader's snapshot names that place wherever the text stands.
    @Suite
    @MainActor
    struct BookScrolledPlaceTests {
        enum Start: CaseIterable, Sendable {
            case startOfAParagraph
            case insideAParagraph
        }

        enum Change: CaseIterable, Sendable {
            case turn
            case textSize
            case font
            case theme
        }

        @Test(arguments: ["en", "ja"], Start.allCases)
        func changesThereAndBackKeepThePlace(_ edition: String, _ start: Start) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)

            for (block, change) in zip([12, 16, 20, 24], Change.allCases) {
                let target = try await reader.offset(of: block, start)
                reader.scroll(to: target)
                try await waitForTheRead(of: target, by: reader)
                let place = try await reader.firstPlace(at: target)
                try #require(place.block == block, "\(change)")
                #expect((place.character == 0) == (start == .startOfAParagraph), "\(change): \(place)")

                var firsts: [[Place]] = []
                for round in 1...3 {
                    var both: [Place] = []
                    for isBack in [false, true] {
                        try await makeAndWait(change, isBack: isBack, in: reader)
                        let distance = try await reader.distanceFromTheStart(of: place)
                        #expect(abs(distance - 24) <= 1, "\(change) \(round), back \(isBack): \(distance)")
                        both.append(try await reader.firstPlace())
                    }
                    firsts.append(both)
                }
                #expect(firsts.allSatisfy { $0 == firsts[0] }, "\(change): \(firsts)")
            }
        }

        /// UIKit goes on telling of a scroll that runs on while the window turns. The offsets then belong to lines of
        /// the new length.
        @Test(arguments: ["en", "ja"], [Change.turn, .textSize])
        func aScrollJustBeforeAChangeWins(_ edition: String, _ change: Change) async throws {
            for isDecelerating in [false, true] {
                let reader = Reader(edition)
                defer { reader.close() }
                try await open(reader)
                let target = try await reader.offset(of: 24, .insideAParagraph)
                let place = try await reader.firstPlace(at: target)

                let before = await reader.styleCalls()
                reader.scroll(to: target, isDecelerating: isDecelerating)
                reader.make(change, isBack: false)
                if change == .turn {
                    reader.tellOfAScroll(isDecelerating: isDecelerating)
                    reader.tellOfTheEndOfAScroll()
                }
                try await waitForAStylePass(after: before, in: reader)

                let distance = try await reader.distanceFromTheStart(of: place)
                #expect(abs(distance - 24) <= 1, "running on \(isDecelerating): \(distance)")
                #expect(reader.controller.currentSnapshot.blockIndex == place.block)
                #expect(reader.savedBlocks.allSatisfy { $0 == place.block }, "\(reader.savedBlocks)")
            }
        }

        /// A line that the edge cuts is no place, so what follows it is, the other edition's text too.
        @Test(arguments: [("en", nil), ("ja", nil), ("en", "ja")] as [(String, String?)])
        func aCutLastLineOfAParagraphKeepsTheTextAfterIt(_ edition: String, _ companion: String?) async throws {
            let reader = Reader(edition, companion: companion)
            defer { reader.close() }
            try await open(reader)
            let isVertical = reader.controller.currentSnapshot.isVertical
            func edges(_ edition: String, _ block: Int) -> (start: String, end: String) {
                let box = "document.querySelector('[data-edition=\"\(edition)\"][data-block=\"\(block)\"]').getBoundingClientRect()"
                return isVertical
                    ? ("window.innerWidth - \(box).right", "window.innerWidth - \(box).left")
                    : ("\(box).top", "\(box).bottom")
            }
            let next = companion.map { edges($0, 12) } ?? edges(edition, 13)
            let target = try await (reader.number("\(edges(edition, 12).end) + placeTest.scrolled()") - 6).rounded()
            // No line of the paragraph is whole on the page, and it has its start as its place.
            try #require(try await reader.firstPlace(at: target) == Place(block: 12, character: 0))
            reader.scroll(to: target)
            try await waitForTheRead(of: target, by: reader)

            for isBack in [false, true] {
                try await makeAndWait(.textSize, isBack: isBack, in: reader)
                let distance = try await reader.number(next.start)
                #expect(abs(distance - 24) <= 1, "back \(isBack): \(distance)")
            }
        }

        @Test func aJumpJustAfterAScrollWins() async throws {
            let reader = Reader("en")
            defer { reader.close() }
            try await open(reader)
            let target = try await reader.offset(of: 24, .insideAParagraph)

            let before = await reader.styleCalls()
            reader.scroll(to: target)
            reader.controller.scrubToBookProgress(0.2)
            let place = Place(block: reader.controller.currentSnapshot.blockIndex, character: 0)
            try #require(place.block > 0 && place.block < 20)
            reader.make(.textSize, isBack: false)
            try await waitForAStylePass(after: before, in: reader)

            let distance = try await reader.distanceFromTheStart(of: place)
            #expect(abs(distance - 24) <= 1, "\(distance)")
        }

        @Test(arguments: ["en", "ja"], [false, true])
        func pagedLayoutAndBackKeepsThePlace(_ edition: String, _ isScrollRead: Bool) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            let target = try await reader.offset(of: 24, .insideAParagraph)
            let place = try await reader.firstPlace(at: target)
            reader.scroll(to: target)
            if isScrollRead {
                try await waitForTheRead(of: target, by: reader)
            }

            for layout in [BookLayoutMode.paged, .scroll, .paged, .scroll] {
                reader.change { $0.layoutMode = layout }
                try await wait { reader.controller.isDocumentReadyForTesting }
                try await reader.installHelpers()
                try await waitUntilTheScrollViewRests(in: reader)
                let distance = try await reader.distanceFromTheStart(of: place)
                if layout == .paged {
                    #expect(distance >= 0 && distance < reader.window.bounds.width, "paged: \(distance)")
                } else {
                    #expect(abs(distance - 24) <= 1, "scrolled: \(distance)")
                }
            }
        }

        /// VoiceOver, a hardware key and WebKit itself scroll without a finger.
        @Test(arguments: ["en", "ja"], [Change.turn, .textSize, .theme])
        func aMoveWithoutAFingerIsKept(_ edition: String, _ change: Change) async throws {
            for isRead in [false, true] {
                let reader = Reader(edition)
                defer { reader.close() }
                try await open(reader)
                let target = try await reader.offset(of: 24, .insideAParagraph)
                let place = try await reader.firstPlace(at: target)

                let before = await reader.styleCalls()
                reader.move(to: target)
                if isRead {
                    try await waitForTheRead(of: target, by: reader)
                }
                reader.make(change, isBack: false)
                try await waitForAStylePass(after: before, in: reader)

                let distance = try await reader.distanceFromTheStart(of: place)
                #expect(abs(distance - 24) <= 1, "read \(isRead): \(distance)")
                #expect(reader.controller.currentSnapshot.blockIndex == place.block)
                #expect(!reader.savedBlocks.isEmpty)
                #expect(reader.savedBlocks.allSatisfy { $0 == place.block }, "\(reader.savedBlocks)")
            }
        }

        /// The scroll view follows the web page to a jump's place, and that is no move of the reader's.
        @Test(arguments: ["en", "ja"], [Change.turn, .textSize])
        func aJumpIsKeptThroughAChange(_ edition: String, _ change: Change) async throws {
            for hasArrived in [false, true] {
                let reader = Reader(edition)
                defer { reader.close() }
                try await open(reader)

                var before = await reader.styleCalls()
                let reads = await reader.placesRead()
                reader.controller.navigateToBlock(24)
                if hasArrived {
                    try await wait { reader.savedBlocks == [24] }
                    try await waitUntilTheScrollViewRests(in: reader)
                }
                for isBack in [false, true] {
                    reader.make(change, isBack: isBack)
                    try await waitForAStylePass(after: before, in: reader)
                    before = await reader.styleCalls()
                    // Longer than the reader leaves a scroll before it reads the place.
                    try await Task.sleep(for: .milliseconds(200))

                    let distance = try await reader.distanceFromTheStart(of: Place(block: 24, character: 0))
                    #expect(abs(distance - 24) <= 1, "arrived \(hasArrived), back \(isBack): \(distance)")
                    #expect(reader.controller.currentSnapshot.blockIndex == 24)
                }
                #expect(await reader.placesRead() == reads, "a place was read though the reader did not scroll")
                #expect(reader.savedBlocks == [24])
            }
        }

        /// How far the read of the scroll's place is when the document goes.
        enum ReadBeforeAReload: CaseIterable, Sendable {
            case notAskedFor, askedFor, overtakenByAnotherReload
        }

        enum Reload: CaseIterable, Sendable {
            case otherEdition, swap, otherCompanion, newCopyOfTheBook
        }

        @Test(arguments: Reload.allCases, ReadBeforeAReload.allCases)
        func aScrollNotReadYetOutlivesAReload(_ reload: Reload, _ read: ReadBeforeAReload) async throws {
            let reader = Reader("en", companion: reload == .swap || reload == .otherCompanion ? "ja" : nil)
            defer { reader.close() }
            try await open(reader)
            let target = try await reader.offset(of: 24, .insideAParagraph)
            let place = try await reader.firstPlace(at: target)

            reader.scroll(to: target)
            if read == .askedFor {
                reader.tellOfTheEndOfAScroll()
            }
            reader.reload(reload)
            if read == .overtakenByAnotherReload {
                reader.reload(.newCopyOfTheBook)
            }
            try #require(!reader.controller.isDocumentReadyForTesting)
            try #require(reader.controller.currentSnapshot.blockIndex != 24, "the web page had answered already")
            try await wait { reader.controller.isDocumentReadyForTesting }
            try await reader.installHelpers()
            try await waitUntilTheScrollViewRests(in: reader)

            if reload == .swap, read != .overtakenByAnotherReload {
                // The page stays at the scroll, cut through the English paragraph, and the place is read from it. In
                // stacked rows the Japanese paragraph has moved above that one.
                let place = try await reader.firstPlace()
                #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
                #expect([24, 25].contains(place.block), "\(place)")
                #expect(reader.controller.currentSnapshot.blockIndex == place.block)
                #expect(reader.savedBlocks == [place.block])
                let paragraph = "document.querySelector('[data-edition=\"en\"][data-block=\"24\"]').getBoundingClientRect()"
                #expect(try await reader.number("\(paragraph).top") < 0)
                #expect(try await reader.number("\(paragraph).bottom") > 0)
                return
            }

            // Another edition knows the paragraph, but not the character.
            let isSameEdition = reload == .otherCompanion || reload == .newCopyOfTheBook
            let expected = isSameEdition ? place : Place(block: 24, character: 0)
            #expect(reader.controller.currentSnapshot.activeEditionKey == (isSameEdition ? "en" : "ja"))
            let distance = try await reader.distanceFromTheStart(of: expected)
            #expect(abs(distance - 24) <= 1, "\(distance)")
            #expect(reader.controller.currentSnapshot.blockIndex == 24)
            #expect(reader.savedBlocks == [24])
        }

        @Test func aJumpAfterAReloadWinsOverTheScrollBeforeIt() async throws {
            let reader = Reader("en")
            defer { reader.close() }
            try await open(reader)
            reader.scroll(to: try await reader.offset(of: 24, .insideAParagraph))
            reader.reload(.newCopyOfTheBook)
            reader.controller.navigateToBlock(12)
            try #require(!reader.controller.isDocumentReadyForTesting)
            try await wait { reader.controller.isDocumentReadyForTesting }
            try await reader.installHelpers()
            try await waitUntilTheScrollViewRests(in: reader)

            let distance = try await reader.distanceFromTheStart(of: Place(block: 12, character: 0))
            #expect(abs(distance - 24) <= 1, "\(distance)")
            #expect(reader.controller.currentSnapshot.blockIndex == 12)
            #expect(reader.savedBlocks == [12])
        }

        @Test(arguments: [false, true])
        func aLoadThatSavesNothingLeavesTheReportOfTheOneBeforeIt(_ isARestart: Bool) async throws {
            let reader = Reader("en", companion: "ja")
            defer { reader.close() }
            try await open(reader)
            reader.reload(.swap)
            if isARestart {
                reader.tellOfALostWebProcess()
            } else {
                reader.reload(.newCopyOfTheBook)
            }
            try #require(!reader.controller.isDocumentReadyForTesting)
            try await wait { reader.controller.isDocumentReadyForTesting }
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(reader.savedBlocks == [6])
        }

        @Test func aNewCopyOfTheBookSavesNothingByItself() async throws {
            let reader = Reader("en")
            defer { reader.close() }
            try await open(reader)
            // A place that has not been reported: one that has is not reported twice, whatever the load does.
            reader.controller.applyReconciledPosition(editionKey: "en", blockIndex: 12, bookProgress: nil)
            try await waitUntilTheScrollViewRests(in: reader)
            let distance = try await reader.distanceFromTheStart(of: Place(block: 12, character: 0))
            try #require(abs(distance - 24) <= 1, "\(distance)")
            try #require(reader.savedBlocks.isEmpty)

            reader.reload(.newCopyOfTheBook)
            try await wait { reader.controller.isDocumentReadyForTesting }
            try await reader.installHelpers()
            try await waitUntilTheScrollViewRests(in: reader)
            #expect(reader.controller.currentSnapshot.blockIndex == 12)
            #expect(reader.savedBlocks.isEmpty, "\(reader.savedBlocks)")
        }

        /// The web page can still have the offset before the scroll when it is asked for the place.
        @Test(arguments: ["en", "ja"])
        func aScrollToTheEndJustBeforeAChangeFinishesTheBook(_ edition: String) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            let before = await reader.styleCalls()
            reader.scroll(to: reader.farthestOffset)
            reader.make(.textSize, isBack: false)
            try await waitForAStylePass(after: before, in: reader)
            #expect(reader.finishes == [true])
        }

        /// The scroll view can pass the end on its way to the reader's place, when the text has become shorter.
        @Test(arguments: ["en", "ja"])
        func theEndCountsAsShownOnlyWhileItIs(_ edition: String) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            func showsTheEnd() -> Bool {
                reader.controller.isShowing(editionKey: edition, blockIndex: nil, bookProgress: nil, isCompleted: true)
            }
            let place = reader.scrolled
            try #require(!showsTheEnd())
            // Until the book has been moved, one set to the end of a vertical text goes back.
            reader.move(to: place + 100)
            reader.move(to: reader.farthestOffset)
            #expect(showsTheEnd())
            reader.move(to: place)
            #expect(!showsTheEnd(), "back at the place")
        }

        // MARK: - The offset 0 after a load

        /// WebKit can set the scroll view to 0 for a new document after the reader is ready. In a vertical book that
        /// is the end.
        @Test(arguments: ["en", "ja"], [false, true])
        func aBookSetToOffsetZeroAfterALoadGoesBack(_ edition: String, _ isLoadedAnew: Bool) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            if isLoadedAnew {
                reader.reload(.newCopyOfTheBook)
                try #require(!reader.controller.isDocumentReadyForTesting)
                try await open(reader)
            }
            let place = reader.scrolled

            reader.setToOffsetZero()

            #expect(abs(reader.scrolled - place) <= 1, "at \(reader.scrolled), not \(place)")
            #expect(!reader.controller.isShowing(editionKey: edition, blockIndex: nil, bookProgress: nil, isCompleted: true))
            // Longer than the reader leaves a scroll before it reads the place.
            try await Task.sleep(for: .milliseconds(400))
            try await waitUntilTheScrollViewRests(in: reader)
            #expect(reader.savedBlocks.isEmpty, "\(reader.savedBlocks), finished \(reader.finishes)")
            #expect(reader.controller.currentSnapshot.blockIndex == 6)
            let distance = try await reader.distanceFromTheStart(of: Place(block: 6, character: 0))
            #expect(abs(distance - 24) <= 1, "\(distance)")
        }

        /// The reader's own moves, and those that may be.
        enum OwnMove: CaseIterable, Sendable {
            case drag, jump, step, key, assistance, moveInSteps
        }

        @Test(arguments: ["en", "ja"], OwnMove.allCases)
        func offsetZeroAfterAMoveIsTheReaders(_ edition: String, _ move: OwnMove) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            let place = reader.scrolled
            switch move {
            case .drag:
                reader.beginDrag()
            case .jump:
                reader.controller.navigateToBlock(16)
                try await wait { reader.savedBlocks == [16] }
                try await waitUntilTheScrollViewRests(in: reader)
            case .step:
                // A scroll view animates nothing in the window of a test. The place is read once the step is over.
                let reads = await reader.placesRead()
                reader.controller.turnToNextPage()
                var isOver = false
                for _ in 0..<600 where !isOver {
                    try await Task.sleep(for: .milliseconds(25))
                    isOver = await reader.placesRead() > reads
                }
                try #require(isOver)
                try await waitUntilTheScrollViewRests(in: reader)
            case .key:
                // The page's message comes before this answer.
                _ = await reader.controller.evaluateBridgeJSForTesting(
                    "document.body.dispatchEvent(new KeyboardEvent('keydown', { key: 'Home', bubbles: true }))"
                )
            case .assistance:
                reader.controller.canAssistanceScroll = { true }
            case .moveInSteps:
                reader.move(to: place + (edition == "ja" ? 50 : -50))
            }

            reader.setToOffsetZero()

            let zero = edition == "ja" ? reader.farthestOffset : 0
            #expect(abs(reader.scrolled - zero) <= 1, "taken back to \(reader.scrolled)")
            try await waitForTheRead(of: zero, by: reader)
            #expect(reader.finishes.last == (edition == "ja"))
        }

        @Test func aStepToTheStartFromWithinAScreenIsTheReaders() async throws {
            let reader = Reader("en", openingAt: 1)
            defer { reader.close() }
            try await open(reader)
            try #require(reader.scrolled > 2 && reader.scrolled < Double(reader.window.bounds.height))

            reader.setToOffsetZero()

            #expect(reader.scrolled == 0)
            try await wait { reader.savedBlocks == [0] }
        }

        @Test(arguments: ["en", "ja"])
        func aBookSetToOffsetZeroAgainAndAgainStaysAndSavesNothing(_ edition: String) async throws {
            let reader = Reader(edition)
            defer { reader.close() }
            try await open(reader)
            let place = reader.scrolled
            var returns = 0
            for _ in 0..<10 {
                reader.setToOffsetZero()
                guard abs(reader.scrolled - place) <= 1 else { break }
                returns += 1
            }

            // WebKit may have used one up for the document itself.
            #expect((1...BookPagedRest.landingReturns).contains(returns), "\(returns) times")
            let zero = edition == "ja" ? reader.farthestOffset : 0
            #expect(abs(reader.scrolled - zero) <= 1)
            try await Task.sleep(for: .milliseconds(400))
            #expect(reader.savedBlocks.isEmpty, "\(reader.savedBlocks), finished \(reader.finishes)")
            #expect(reader.controller.currentSnapshot.blockIndex == 6)

            // The reader's next move is saved like any other.
            let target = try await reader.offset(of: 24, .insideAParagraph)
            reader.scroll(to: target)
            try await waitForTheRead(of: target, by: reader)
            #expect(reader.savedBlocks == [24])
        }

        // MARK: - Helpers

        struct Place: Equatable {
            let block: Int
            let character: Int
        }

        private func open(_ reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
            let snapshot = reader.controller.currentSnapshot
            let isByItself = reader.controller.preferences.editionViewMode == .oneEdition
            try #require(
                snapshot.isVertical == (snapshot.activeEditionKey == "ja" && isByItself),
                "only the Japanese edition by itself is vertical",
                sourceLocation: sourceLocation
            )
            try await reader.installHelpers()
            try await waitUntilTheScrollViewRests(in: reader, sourceLocation: sourceLocation)
            reader.savedBlocks.removeAll()
            reader.finishes.removeAll()
        }

        private func makeAndWait(
            _ change: Change,
            isBack: Bool,
            in reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let before = await reader.styleCalls()
            reader.make(change, isBack: isBack)
            try await waitForAStylePass(after: before, in: reader, sourceLocation: sourceLocation)
        }

        private func waitForAStylePass(
            after count: Int,
            in reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            var isDone = false
            for _ in 0..<600 where !isDone {
                try await Task.sleep(for: .milliseconds(25))
                isDone = await reader.styleCalls() > count
            }
            try #require(isDone, sourceLocation: sourceLocation)
            try await waitUntilTheScrollViewRests(in: reader, sourceLocation: sourceLocation)
        }

        /// Waits until the reader has had the web page note the place at `offset`.
        private func waitForTheRead(
            of offset: Double,
            by reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let place = try await reader.firstPlace(at: offset)
            var isRead = false
            for _ in 0..<600 where !isRead {
                try await Task.sleep(for: .milliseconds(25))
                isRead = try await reader.lastPlaceRead() == place
            }
            try #require(isRead, "\(place)", sourceLocation: sourceLocation)
            try await waitUntilTheScrollViewRests(in: reader, sourceLocation: sourceLocation)
            let onScreen = try await reader.number("placeTest.scrolled()")
            try #require(abs(onScreen - offset) <= 1, sourceLocation: sourceLocation)
        }

        /// The web page and the scroll view take each other's offsets a few frames late.
        private func waitUntilTheScrollViewRests(
            in reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            var last = -1.0
            var still = 0
            for _ in 0..<600 where still < 4 {
                try await Task.sleep(for: .milliseconds(25))
                let onScreen = try await reader.number("placeTest.scrolled()")
                still = onScreen == last && abs(onScreen - reader.scrolled) <= 1 ? still + 1 : 0
                last = onScreen
            }
            try #require(still == 4, sourceLocation: sourceLocation)
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<600 where !condition() {
                try await Task.sleep(for: .milliseconds(25))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        /// Stands for the web view's own scroll view while a finger moves it or it runs on.
        private final class MovingScrollView: UIScrollView {
            var runsOn = false
            override var isDragging: Bool { !runsOn }
            override var isDecelerating: Bool { runsOn }
        }

        @MainActor
        private final class Reader {
            nonisolated static let blockCount = 40
            /// A phone's, whose lines are shorter than the widest that the reader sets. A turn breaks them elsewhere.
            private static let upright = CGSize(width: 402, height: 874)

            let controller: TaiyakuBookReaderViewController
            let window: UIWindow
            var savedBlocks: [Int] = []
            var finishes: [Bool] = []

            init(_ edition: String, companion: String? = nil, openingAt block: Int = 6) {
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: Self.book,
                    editions: Self.editions,
                    activeEditionKey: edition,
                    companionEditionKey: companion,
                    isOffline: false,
                    initialLocator: BookLocator(
                        chapterIndex: 0, chapterProgress: 0, bookProgress: 0, blockIndex: block, charOffsetInBlock: 0
                    ),
                    preferences: BookReaderPreferences(
                        layoutMode: .scroll, editionViewMode: companion == nil ? .oneEdition : .compare
                    ),
                    imageLoader: { _, _, _ in nil }
                )
                window = UIWindow(frame: CGRect(origin: .zero, size: Self.upright))
                controller.onProgressChange = { [weak self] progress, _ in
                    self?.savedBlocks.append(progress.bookLocator?.blockIndex ?? -1)
                    self?.finishes.append(progress.isCompleted)
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            private var webView: WKWebView {
                controller.view.subviews.compactMap { $0 as? WKWebView }[0]
            }

            private var scrollView: UIScrollView { webView.scrollView }

            private var isVertical: Bool { controller.currentSnapshot.isVertical }

            private var farthest: CGFloat { max(0, scrollView.contentSize.width - scrollView.bounds.width) }

            /// How far the scroll view is into the text, from the right in a vertical book.
            var scrolled: Double {
                Double(isVertical ? farthest - scrollView.contentOffset.x : max(scrollView.contentOffset.x, scrollView.contentOffset.y))
            }

            var farthestOffset: Double {
                Double(isVertical ? farthest : scrollView.contentSize.height - scrollView.bounds.height)
            }

            func scroll(to offset: Double, isDecelerating: Bool = false) {
                beginDrag()
                move(to: offset)
                tellOfAScroll(isDecelerating: isDecelerating)
            }

            func beginDrag() {
                controller.scrollViewWillBeginDragging(scrollView)
            }

            /// Where WebKit sets the scroll view for a new document, without a finger.
            func setToOffsetZero() {
                scrollView.contentOffset = .zero
            }

            /// The scroll view tells its delegate of this too, but without a drag.
            func move(to offset: Double) {
                scrollView.contentOffset = isVertical ? CGPoint(x: farthest - offset, y: 0) : CGPoint(x: 0, y: offset)
            }

            func reload(_ reload: Reload) {
                switch reload {
                case .otherEdition: controller.selectActiveEdition("ja")
                case .swap: controller.swapEditions()
                case .otherCompanion: controller.selectCompanionEdition("de")
                case .newCopyOfTheBook:
                    controller.updateBookDocument(Self.book, editions: Self.editions, isOffline: false)
                }
            }

            func tellOfALostWebProcess() {
                controller.webViewWebContentProcessDidTerminate(webView)
            }

            func tellOfAScroll(isDecelerating: Bool) {
                let moving = MovingScrollView(frame: scrollView.frame)
                moving.contentSize = scrollView.contentSize
                moving.contentOffset = scrollView.contentOffset
                moving.runsOn = isDecelerating
                controller.scrollViewDidScroll(moving)
            }

            func tellOfTheEndOfAScroll() {
                controller.scrollViewDidEndDecelerating(scrollView)
            }

            func make(_ change: Change, isBack: Bool) {
                switch change {
                case .turn:
                    window.frame.size = isBack ? Self.upright : CGSize(width: Self.upright.height, height: Self.upright.width)
                    window.layoutIfNeeded()
                case .textSize:
                    self.change { $0.fontSize = isBack ? 18 : 25 }
                case .font:
                    self.change { $0.fontFamily = isBack ? .iowanOldStyle : .verdana }
                case .theme:
                    self.change { $0.theme = isBack ? .warmPaper : .sepia }
                }
            }

            func change(_ edit: (inout BookReaderPreferences) -> Void) {
                var preferences = controller.preferences
                edit(&preferences)
                controller.applyPreferences(preferences)
            }

            func installHelpers() async throws {
                let isInstalled = await controller.evaluateBridgeJSForTesting("""
                window.placeTest = {
                  passes: 0,
                  reads: 0,
                  lastRead: null,
                  vertical: \(isVertical),
                  scrolled: function () {
                    return this.vertical ? -window.scrollX : Math.max(window.scrollX, window.scrollY);
                  },
                  // The reader puts a paragraph's own edge at the place, and further in a character's.
                  start: function (block, character) {
                    var paragraph = document.querySelector('[data-edition="\(controller.currentSnapshot.activeEditionKey)"][data-block="' + block + '"]');
                    var rect = paragraph.getClientRects()[0];
                    if (character > 0) {
                      var walker = document.createTreeWalker(paragraph, NodeFilter.SHOW_TEXT);
                      var node = walker.nextNode();
                      while (character >= node.nodeValue.length) {
                        character -= node.nodeValue.length;
                        node = walker.nextNode();
                      }
                      var range = document.createRange();
                      range.setStart(node, character);
                      range.setEnd(node, character + 1);
                      rect = range.getClientRects()[0];
                    }
                    if (this.vertical) { return window.innerWidth - rect.right; }
                    return \(controller.preferences.layoutMode == .paged) ? rect.left : rect.top;
                  }
                };
                var applyStyle = window.__taiyakuBookBridge.applyStyle;
                window.__taiyakuBookBridge.applyStyle = function () {
                  placeTest.passes += 1;
                  return applyStyle.apply(this, arguments);
                };
                var savePlace = window.__taiyakuBookBridge.savePlace;
                window.__taiyakuBookBridge.savePlace = function () {
                  placeTest.reads += 1;
                  placeTest.lastRead = savePlace.apply(this, arguments);
                  return placeTest.lastRead;
                };
                true
                """)
                try #require(isInstalled as? Bool == true)
            }

            func styleCalls() async -> Int {
                (await controller.evaluateBridgeJSForTesting("placeTest.passes") as? NSNumber)?.intValue ?? -1
            }

            /// How often the reader has asked for a place.
            func placesRead() async -> Int {
                (await controller.evaluateBridgeJSForTesting("placeTest.reads") as? NSNumber)?.intValue ?? -1
            }

            func lastPlaceRead() async throws -> Place? {
                let anchor = await controller.evaluateBridgeJSForTesting("placeTest.lastRead") as? [String: Any]
                return try anchor.map(Self.place)
            }

            func number(_ expression: String) async throws -> Double {
                let value = await controller.evaluateBridgeJSForTesting(expression) as? NSNumber
                return try #require(value?.doubleValue, "\(expression)")
            }

            /// How far to scroll for the start of `block` to be at the edge, or for one of its later lines to be cut
            /// there.
            func offset(of block: Int, _ start: Start) async throws -> Double {
                let edge = try await number("placeTest.start(\(block), 0) + placeTest.scrolled()")
                return (start == .startOfAParagraph ? edge : edge + 75).rounded(.up)
            }

            func distanceFromTheStart(of place: Place) async throws -> Double {
                try await number("placeTest.start(\(place.block), \(place.character))")
            }

            /// The first place on screen, or on it once the book is scrolled to `offset`.
            func firstPlace(at offset: Double? = nil) async throws -> Place {
                let position = offset.map { "\($0)" } ?? ""
                let anchor = await controller.evaluateBridgeJSForTesting(
                    "window.__taiyakuBookBridge.computeAnchor(\(position))"
                ) as? [String: Any]
                return try Self.place(#require(anchor))
            }

            private static func place(_ anchor: [String: Any]) throws -> Place {
                Place(
                    block: try #require(anchor["blockIndex"] as? NSNumber).intValue,
                    character: try #require(anchor["charOffsetInBlock"] as? NSNumber).intValue
                )
            }

            private static let book: TaiyakuBookDocument = {
                func edition(_ language: String, _ label: String, _ sentence: String) -> TaiyakuBookEdition {
                    let blocks = (0..<blockCount).map { index in
                        let text = "\(index). " + String(repeating: sentence, count: 16)
                        return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
                    }
                    return TaiyakuBookEdition(
                        label: label,
                        language: language,
                        // Without it a Japanese edition is set horizontally.
                        pageProgressionDirection: language == "ja" ? "rtl" : nil,
                        blocks: blocks,
                        documentStarts: [0]
                    )
                }
                return TaiyakuBookDocument(
                    title: "Scrolled",
                    hub: "en",
                    editions: [
                        "en": edition("en", "English", "Readable prose sentence for the scrolled place. "),
                        "ja": edition("ja", "Japanese", "港町の朝は早く、船が静かに出ていく。"),
                        "de": edition("de", "German", "Ein lesbarer Satz für die Stelle im Text. "),
                    ],
                    alignments: ["ja", "de"].map { key in
                        let blocks = (0..<blockCount).map { [$0, $0 + 1, $0, $0 + 1] }
                        return TaiyakuBookAlignment(to: key, links: blocks, sentences: blocks)
                    }
                )
            }()

            private static let editions = [("en", "English"), ("ja", "Japanese"), ("de", "German")].map { key, label in
                Edition(
                    id: "v1:\(key)", key: key, label: label, pageCount: blockCount, isDefault: key == "en",
                    mediaKind: .epub, downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }
        }
    }
}
#endif
