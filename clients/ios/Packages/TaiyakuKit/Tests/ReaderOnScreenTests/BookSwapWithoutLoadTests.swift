#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// The reader swaps the editions of a Compare page without a new document, and loads one in every other view.
    @Suite
    @MainActor
    struct BookSwapWithoutLoadTests {
        enum Columns: CaseIterable, Sendable {
            case sideBySide
            case stacked

            /// Two columns need 760 points.
            var width: CGFloat { self == .sideBySide ? 1024 : 500 }
            var other: Columns { self == .sideBySide ? .stacked : .sideBySide }
        }

        enum Way: CaseIterable, Sendable {
            case swap
            case choosingTheCompanion
        }

        // MARK: - In place

        @Test(arguments: Way.allCases, [BookLayoutMode.scroll, .paged])
        func sideBySideThePageStaysAndNothingIsLoaded(_ way: Way, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            let loads = reader.controller.documentLoadCount

            for edition in ["ja", "en", "ja", "en"] {
                reader.reports.removeAll()
                reader.change(to: edition, by: way)
                try await finish(reader)

                #expect(reader.controller.documentLoadCount == loads)
                #expect(try await reader.position() == position, "with \(edition) first")
                #expect(await reader.page(says: Reader.isFirst(edition)))
                #expect(reader.controller.currentSnapshot.companionEditionKey == (edition == "en" ? "ja" : "en"))
                try await expectOneReportOfThePage(in: edition, of: reader)
            }
        }

        /// The rule that finds a missing companion would take the third edition, which the page does not hold.
        @Test(arguments: [BookEditionViewMode.compare, .interlinear])
        func amongThreeEditionsTheChosenCompanionTradesPlacesOnlyInCompare(_ mode: BookEditionViewMode) async throws {
            let reader = Reader(mode, .sideBySide, .paged)
            defer { reader.close() }
            _ = try await openInsideASentence(reader)
            try #require(reader.controller.currentSnapshot.selectableEditions.count == 3)
            let loads = reader.controller.documentLoadCount
            var companions: [String] = []
            reader.controller.onCompanionEditionChange = { companions.append($0) }

            reader.controller.selectActiveEdition("ja")
            try await finish(reader)

            let companion = mode == .compare ? "en" : "de"
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(reader.controller.currentSnapshot.companionEditionKey == companion)
            #expect(companions == [companion])
            #expect(reader.controller.documentLoadCount == loads + (mode == .compare ? 0 : 1))
        }

        @Test func theChosenCompanionLightsItsLanding() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            let lit = "document.querySelectorAll('[data-lit]').length > 0"

            reader.controller.selectActiveEdition("ja", highlightLanding: true)
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads)
            #expect(reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await reader.page(says: lit))

            reader.controller.selectActiveEdition("en")
            try await finish(reader)
            #expect(!reader.controller.currentSnapshot.hasHighlightedSentencePair)
            #expect(await !reader.page(says: lit))
        }

        /// In stacked rows the text moves, and two swaps bring it back.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func stackedTheSecondSwapReturnsToThePage(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .stacked, layout)
            defer { reader.close() }
            for block in [12, 20, 45] {
                _ = try await openInsideAParagraph(reader, near: block)
                let position = try await reader.position()
                let loads = reader.controller.documentLoadCount
                for edition in ["ja", "en", "ja", "en"] {
                    reader.reports.removeAll()
                    reader.controller.swapEditions()
                    try await finish(reader)

                    #expect(reader.controller.documentLoadCount == loads)
                    #expect(await reader.page(says: Reader.isFirst(edition)))
                    try await expectOneReportOfThePage(in: edition, of: reader)
                    if edition == "en" {
                        let distance = try await abs(reader.position() - position)
                        #expect(distance < reader.room(inPoints: 1.5), "near \(block)")
                    }
                }
            }
        }

        enum MoveOnThePage: CaseIterable, Sendable {
            case turnAndBack
            case jump
        }

        /// The page is the one that the first swap has led to, but the reader has chosen it since. The text that the
        /// swap has kept would lead to a page without the text at the top.
        @Test(arguments: MoveOnThePage.allCases)
        func aMoveOnThePageEndsTheWayBackInStackedRows(_ move: MoveOnThePage) async throws {
            let reader = Reader(.compare, .stacked, .paged)
            defer { reader.close() }
            _ = try await swapToAPageThatBeginsWithOtherText(reader)
            let position = try await reader.position()
            let top = try await reader.firstText(of: "ja")
            let english = try await reader.firstText(of: "en")

            switch move {
            case .turnAndBack:
                reader.controller.turnToNextPage()
                try await Task.sleep(for: .milliseconds(500))
                reader.controller.turnToPreviousPage()
            case .jump:
                reader.controller.navigateToBlock(english.block, charOffset: english.character)
            }
            try await Task.sleep(for: .milliseconds(500))
            try #require(try await reader.position() == position)

            reader.controller.swapEditions()
            try await finish(reader)
            #expect(
                await reader.page(says: Reader.shows(top.block, character: top.character, of: "ja")),
                "\(top) has gone"
            )
        }

        /// The size is so little different that the text which the swap has kept stands as far from the left edge as
        /// before, on a page of the same number. The page begins with other text all the same.
        @Test func aSmallChangeOfTextSizeEndsTheWayBackInStackedRows() async throws {
            let reader = Reader(.compare, .stacked, .paged)
            defer { reader.close() }
            let kept = try await swapToAPageThatBeginsWithOtherText(reader)
            let position = try await reader.position()
            let left = try await reader.number(Reader.leftEdge(of: kept, in: "en"))

            var looksTheSame = false
            for size in [18.1, 17.9] where !looksTheSame {
                reader.set { $0.fontSize = size }
                try await Task.sleep(for: .milliseconds(800))
                let leftNow = try await reader.number(Reader.leftEdge(of: kept, in: "en"))
                looksTheSame = try await reader.position() == position && abs(leftNow - left) < 0.9
            }
            try #require(looksTheSame, "every size has moved \(kept) sideways or to another page")
            let english = try await reader.firstText(of: "en")
            let japanese = try await reader.firstText(of: "ja")
            // The English text of a row comes first here.
            let (top, edition) = japanese.block < english.block ? (japanese, "ja") : (english, "en")
            try #require(top.block < kept.block, "the page begins with \(top) of \(edition)")

            reader.controller.swapEditions()
            try await finish(reader)
            #expect(
                await reader.page(says: Reader.shows(top.block, character: top.character, of: edition)),
                "\(top) of \(edition) has gone"
            )
        }

        /// The web page is asked for the place of a step a quarter of a second later, so at the swap it still has the
        /// text that the first swap has kept.
        @Test func aStepBetweenTwoStackedSwapsIsKept() async throws {
            let reader = Reader(.compare, .stacked, .scroll)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.controller.swapEditions()
            try await finish(reader)
            let step = try await reader.number("window.innerHeight") * 0.88
            let text = try await reader.firstText(after: step)

            reader.controller.turnToNextPage()
            reader.controller.swapEditions()
            try await finish(reader)
            // A step is 676 points, and the text above the page is not as long in the other order.
            #expect(try await reader.position() > position + 300)
            // That can make a whole row of difference, so only the text at the top tells that the step was no longer.
            try await expect(text, at: text.top - step, of: reader)
        }

        /// A picture makes room for itself once it has come, and the text after it moves on without a scroll. Here
        /// the first row of the book takes that room.
        @Test func roomThatAPictureTakesBetweenTwoStackedSwapsLeavesTheTextOnThePage() async throws {
            let reader = Reader(.compare, .stacked, .scroll)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            reader.controller.swapEditions()
            try await finish(reader)
            let before = try await reader.firstText(after: 0)
            try #require(await reader.page(says: """
            document.querySelector('.taiyaku-row').style.paddingTop = '700px';
            true
            """))
            try await Task.sleep(for: .milliseconds(500))
            let text = try await reader.firstText(after: 0)
            try #require(text.place != before.place, "the text has not moved")
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads)
            try await expect(text, at: text.top, of: reader)
            try await expectOneReportOfThePage(in: "en", of: reader)
        }

        /// In a window of another width the rows are stacked, or no longer so. Stacked pages go back to the place left.
        /// Every other page stays with the place that the first swap has come to. In a scrolling book that can be the
        /// place left as well, where only the foot of a Japanese line is in view.
        @Test(arguments: Columns.allCases, [BookLayoutMode.scroll, .paged])
        func aWidthForOtherColumnsBetweenTwoSwapsKeepsTheText(
            _ columns: Columns,
            _ layout: BookLayoutMode
        ) async throws {
            let reader = Reader(.compare, columns, layout)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.controller.swapEditions()
            try await finish(reader)
            let landed = try #require(reader.places.last)
            reader.resize(to: CGSize(width: columns.other.width, height: 768))
            try await Task.sleep(for: .milliseconds(800))
            reader.reports.removeAll()

            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads)
            try await expectAPage(in: "en", with: columns.other, of: reader)
            let showsLeft = await reader.page(says: Reader.shows(left.block, character: left.character, of: "en"))
            let showsLanded = await reader.page(says: Reader.shows(landed.block, character: landed.character, of: "ja"))
            switch (layout, columns.other) {
            case (.paged, .stacked): #expect(showsLeft, "\(left) has gone")
            case (.paged, .sideBySide): #expect(showsLanded, "\(landed) has gone")
            default: #expect(showsLanded || showsLeft, "\(landed) and \(left) have gone")
            }
        }

        /// Side by side the first Japanese text of the page is known before the swap. In stacked rows it isn't: the
        /// Japanese text of a row goes above the English that stays on the page, and the reader's place can be the next
        /// paragraph. The wider page then follows that place, and what was at the top before can be gone.
        @Test(arguments: Columns.allCases, [BookLayoutMode.scroll, .paged])
        func aWidthForOtherColumnsDuringASwapKeepsThePlace(_ columns: Columns, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, columns, layout)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let japanese = try await reader.firstText(of: "ja")
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) { reader.resize(to: CGSize(width: columns.other.width, height: 768)) }

            #expect(reader.controller.documentLoadCount == loads)
            try await expectAPage(in: "ja", with: columns.other, of: reader)
            let landed = try #require(reader.places.last)
            #expect([left.block, left.block + 1].contains(landed.block), "at \(landed), left \(left)")
            let text = columns == .sideBySide ? japanese : landed
            #expect(
                await reader.page(says: Reader.shows(text.block, character: text.character, of: "ja")),
                "\(text) is not on the page"
            )
        }

        /// The new size moves the text, so that only the place itself leads back to it.
        @Test func aChangeOfTextSizeBetweenTwoStackedSwapsReturnsToThePlace() async throws {
            let reader = Reader(.compare, .stacked, .paged)
            defer { reader.close() }
            for block in [12, 20, 45] {
                reader.set { $0.fontSize = 18 }
                try await Task.sleep(for: .milliseconds(800))
                let left = try await openInsideAParagraph(reader, near: block)
                reader.controller.swapEditions()
                try await finish(reader)
                reader.set { $0.fontSize = 30 }
                try await Task.sleep(for: .milliseconds(800))

                reader.controller.swapEditions()
                try await finish(reader)
                #expect(
                    await reader.page(says: Reader.shows(left.block, character: left.character, of: "en")),
                    "\(left) is not on the page"
                )
            }
        }

        /// Two things lead back: the text that the web page has kept and, in pages, the place that the reader has.
        /// Larger text ends the first, so that in pages the second is on its own.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aSentenceLitBetweenTwoStackedSwapsLeavesTheWayBack(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .stacked, layout)
            defer { reader.close() }
            for block in [12, 20, 45] {
                if layout == .paged {
                    reader.set { $0.fontSize = 18 }
                    try await Task.sleep(for: .milliseconds(800))
                }
                let left = try await openInsideAParagraph(reader, near: block)
                let position = try await reader.position()
                reader.controller.swapEditions()
                try await finish(reader)
                if layout == .paged {
                    reader.set { $0.fontSize = 30 }
                    try await Task.sleep(for: .milliseconds(800))
                }

                try await reader.light(reader.firstPlace(), of: "ja")
                reader.controller.swapEditions()
                try await finish(reader)
                if layout == .paged {
                    #expect(
                        await reader.page(says: Reader.shows(left.block, character: left.character, of: "en")),
                        "\(left) is not on the page"
                    )
                } else {
                    #expect(try await abs(reader.position() - position) < 1.5, "near \(block)")
                }
            }
        }

        /// A swap back would leave the page for the place that a swap has put down for the edition without text there.
        @Test(arguments: ["en", "ja"], Columns.allCases)
        func swapsBackAndForthKeepAPageWithoutTextOfOneEdition(_ first: String, _ columns: Columns) async throws {
            let reader = Reader(.compare, columns, .paged)
            defer { reader.close() }
            for gap in [30, 68] {
                try await open(reader, at: gap - 1)
                if first == "ja" {
                    reader.controller.swapEditions()
                    try await finish(reader)
                }
                try await turnToAPageWithoutJapaneseText(reader)
                let position = try await reader.position()
                let top = try await reader.firstText(of: "en")
                // Stacked, the second edition of a row is set smaller, so each order has pages of its own.
                var positions = [first: position]
                let loads = reader.controller.documentLoadCount

                var editions = ["en", "ja"]
                if first == "en" { editions.reverse() }
                for edition in editions + editions {
                    reader.controller.swapEditions()
                    try await finish(reader)
                    #expect(await reader.page(says: Reader.isFirst(edition)))
                    #expect(
                        await reader.page(says: Reader.shows(top.block, character: top.character, of: "en")),
                        "\(top) has gone with \(edition) first, from \(gap)"
                    )
                    let now = try await reader.position()
                    let expected = columns == .sideBySide ? position : positions[edition, default: now]
                    #expect(now == expected, "with \(edition) first, from \(gap)")
                    positions[edition] = now
                }
                #expect(reader.controller.documentLoadCount == loads)
                if first == "ja" {
                    reader.controller.swapEditions()
                    try await finish(reader)
                }
            }
        }

        /// The place that the reader left stood low on the page. In the larger size it is on a later page, and the page
        /// stays with the text at its top.
        @Test func aChangeOfTextSizeBetweenTwoSwapsKeepsThePage() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            for block in [12, 20, 45] {
                reader.set { $0.fontSize = 18 }
                try await Task.sleep(for: .milliseconds(800))
                let left = try await openAtAPlaceLowOnThePage(reader, from: block)
                reader.controller.swapEditions()
                try await finish(reader)
                reader.set { $0.fontSize = 30 }
                try await Task.sleep(for: .milliseconds(800))
                try #require(
                    await !reader.page(says: Reader.shows(left.block, character: left.character, of: "en")),
                    "\(left) is still on the page"
                )
                let position = try await reader.position()
                reader.reports.removeAll()

                reader.controller.swapEditions()
                try await finish(reader)
                #expect(try await reader.position() == position, "near \(block)")
                try await expectOneReportOfThePage(in: "en", of: reader)
            }
        }

        /// The web page answers a swap with the first text of the page, which is not the place that a jump has led to.
        /// A second swap at once comes before the web page has been asked to exchange anything.
        @Test(arguments: [false, true])
        func aPlaceLowOnThePageOutlivesTwoSwaps(_ isSecondAtOnce: Bool) async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            for block in [12, 20, 45] {
                let left = try await openAtAPlaceLowOnThePage(reader, from: block)
                try #require(try await reader.firstPlace() != left)
                let position = try await reader.position()
                let loads = reader.controller.documentLoadCount
                reader.reports.removeAll()

                reader.controller.swapEditions()
                if !isSecondAtOnce {
                    try await finish(reader)
                    #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
                }
                reader.controller.swapEditions()
                try await finish(reader)

                #expect(reader.controller.documentLoadCount == loads)
                #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
                #expect(reader.controller.currentSnapshot.blockIndex == left.block)
                #expect(reader.places.last == left)
                #expect(try await reader.position() == position, "near \(block)")
            }
        }

        /// The place that is saved is still that of the jump, and a book opened there would skip what is before it.
        @Test func largerTextAfterTwoSwapsLeadsToThePlaceOfTheJump() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            for block in [12, 20, 45] {
                reader.set { $0.fontSize = 18 }
                try await Task.sleep(for: .milliseconds(800))
                let left = try await openAtAPlaceLowOnThePage(reader, from: block)
                let top = try await reader.firstText(of: "en")
                for _ in 0..<2 {
                    reader.controller.swapEditions()
                    try await finish(reader)
                }

                reader.set { $0.fontSize = 30 }
                try await Task.sleep(for: .milliseconds(800))

                #expect(reader.places.last == left)
                #expect(
                    await reader.page(says: Reader.shows(left.block, character: left.character, of: "en")),
                    "\(left) is not on the page"
                )
                try #require(
                    await !reader.page(says: Reader.shows(top.block, character: top.character, of: "en")),
                    "the first text of the page and \(left) are on one page still"
                )
            }
        }

        /// The web page can still have the offset before the move when it is asked to exchange the sides, and the
        /// place that the reader has is the one before it.
        @Test(arguments: Columns.allCases)
        func aTurnJustBeforeASwapIsKept(_ columns: Columns) async throws {
            let reader = Reader(.compare, columns, .paged)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.reports.removeAll()

            reader.controller.turnToNextPage()
            reader.controller.swapEditions()
            try await finish(reader)
            if columns == .sideBySide {
                #expect(try await reader.position() == position + 1)
                try await expectOneReportOfThePage(in: "ja", of: reader)
            }

            reader.controller.swapEditions()
            try await finish(reader)
            if columns == .sideBySide {
                #expect(try await reader.position() == position + 1)
            }
            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            let place = try #require(reader.places.last)
            let isLater = (place.block, place.character) > (left.block, left.character)
            #expect(isLater, "at \(place), and the turn began at \(left)")
            #expect(
                await reader.page(says: Reader.shows(place.block, character: place.character, of: "en")),
                "\(place) is not on the page"
            )
        }

        @Test func aStepJustBeforeASwapIsKept() async throws {
            let reader = Reader(.compare, .sideBySide, .scroll)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            let step = try await reader.number("window.innerHeight") * 0.88
            reader.reports.removeAll()

            reader.controller.turnToNextPage()
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(try await abs(reader.position() - position - step) <= 1)
            try await expectOneReportOfThePage(in: "ja", of: reader)
        }

        @Test func aScrollJustBeforeASwapIsKept() async throws {
            let reader = Reader(.compare, .sideBySide, .scroll)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.reports.removeAll()

            try reader.scroll(by: 1200)
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(try await abs(reader.position() - position - 1200) <= 1)
            try await expectOneReportOfThePage(in: "ja", of: reader)
        }

        /// The web page would answer with the next text of the other edition, or with the start of the book.
        @Test(arguments: [34, 72], [BookLayoutMode.scroll, .paged])
        func aPageWithoutTextOfTheOtherEditionKeepsTheCounterpart(_ block: Int, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader, at: block)
            try #require(await !reader.page(says: Reader.showsText(of: "ja")))
            let position = try await reader.position()
            reader.reports.removeAll()

            reader.controller.swapEditions()
            try await finish(reader)

            // The Japanese edition goes on with its block 30 after the first gap, and ends before the second.
            let counterpart = block == 34 ? 30 : 59
            #expect(reader.controller.currentSnapshot.blockIndex == counterpart)
            #expect(reader.saved == [counterpart])
            #expect(try await reader.position() == position)

            reader.set { $0.theme = .sepia }
            try await Task.sleep(for: .milliseconds(500))
            if layout == .paged {
                #expect(try await reader.position() == position, "a change of style left the page")
            }
            #expect(await reader.page(says: Reader.shows(block, of: "en")))
        }

        /// Nothing has read the step by the time of the swap, so the place saved before is the one that it began at.
        @Test func aChangeOfStyleAfterAStepAndASwapKeepsAPageWithoutTextOfTheNewEdition() async throws {
            let reader = Reader(.compare, .sideBySide, .scroll)
            defer { reader.close() }
            try await open(reader, at: 32)
            let start = try await reader.position()
            reader.controller.turnToNextPage()
            reader.controller.swapEditions()
            try await finish(reader)
            try #require(await !reader.page(says: Reader.showsText(of: "ja")))
            let position = try await reader.position()
            // Without a step the place saved before is the right one, and the test could not fail.
            try #require(position - start > 600)

            reader.set { $0.theme = .sepia }
            try await Task.sleep(for: .milliseconds(500))
            // The first whole line comes to stand 24 points from the top. A step is 676 points.
            #expect(try await abs(reader.position() - position) < 60)
        }

        /// The document has been given the style since, so there is nothing to lay out anew.
        @Test(arguments: [false, true])
        func aChangeOfStyleBeforeASwapIsMadeOnce(_ isLaidOut: Bool) async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            try await reader.countStylePasses()
            let loads = reader.controller.documentLoadCount

            reader.set { $0.fontSize = 26 }
            if isLaidOut {
                try await Task.sleep(for: .milliseconds(500))
            }
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads)
            #expect(try await reader.number("window.stylePasses") == 1)
            #expect(try await reader.number("parseFloat(getComputedStyle(document.body).fontSize)") == 26)
            #expect(await reader.page(says: Reader.shows(left.block, of: "en")))
            #expect(await reader.page(says: Reader.isFirst("ja")))
        }

        @Test func aPageThatCannotExchangeItsSidesIsLoaded() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            try await reader.controller.breakOff("putFirst")
            reader.reports.removeAll()

            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads + 1)
            #expect(await reader.page(says: Reader.isFirst("ja")))
            #expect(await reader.page(says: Reader.shows(left.block, of: "ja")))
            #expect(reader.saved == [left.block])
        }

        // MARK: - While the sides are exchanged

        @Test(arguments: Columns.allCases, [BookLayoutMode.scroll, .paged])
        func theLastOfTwoSwapsWins(_ columns: Columns, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, columns, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) { reader.controller.swapEditions() }

            #expect(reader.controller.documentLoadCount == loads)
            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            #expect(await reader.page(says: Reader.isFirst("en")))
            #expect(try await abs(reader.position() - position) < reader.room(inPoints: 1.5))
            try await expectOneReportOfThePage(in: "en", of: reader)
        }

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aTurnDuringAnExchangeIsDropped(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.reports.removeAll()

            try await swap(reader) { reader.controller.turnToNextPage() }

            #expect(try await reader.position() == position)
            try await expectOneReportOfThePage(in: "ja", of: reader)
        }

        enum Destination: CaseIterable, Sendable {
            case jump
            case searchHit
            case slider
        }

        @Test(arguments: Destination.allCases, [BookLayoutMode.scroll, .paged])
        func aPlaceAskedForDuringAnExchangeWins(_ destination: Destination, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) {
                switch destination {
                case .jump: reader.controller.navigateToBlock(45)
                case .searchHit: reader.controller.navigateToSearchHit(Reader.searchHit(in: "ja", block: 45))
                case .slider: reader.controller.scrubToBookProgress(0.75)
                }
            }

            #expect(reader.controller.documentLoadCount == loads)
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            let block = reader.controller.currentSnapshot.blockIndex
            switch destination {
            case .jump:
                #expect(block == 45)
            case .searchHit:
                #expect(await reader.page(says: "document.querySelector('mark') !== null"))
                #expect(await reader.page(says: Reader.shows(45, of: "ja")))
            case .slider:
                #expect((40...50).contains(block), "block \(block)")
            }
            #expect(await reader.page(says: Reader.shows(block, of: "ja")))
            #expect(reader.saved == [block])
        }

        /// The jump has not begun when the sides are exchanged back, so the page does not show its place.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aJumpOutlivesASecondSwap(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            reader.reports.removeAll()

            try await swap(reader) {
                reader.controller.navigateToBlock(45)
                reader.controller.swapEditions()
            }

            #expect(await reader.page(says: Reader.shows(53, of: "en")))
            #expect(reader.controller.currentSnapshot.blockIndex == 53)
            #expect(reader.saved == [53])
        }

        enum Look: CaseIterable, Sendable {
            case theme
            case textSize
            case size
        }

        @Test(arguments: Look.allCases, [BookLayoutMode.scroll, .paged])
        func aChangeOfLookDuringAnExchangeReachesThePage(_ look: Look, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            let loads = reader.controller.documentLoadCount
            let background = "getComputedStyle(document.body).backgroundColor"
            let colorBefore = await reader.controller.evaluateBridgeJSForTesting(background) as? String
            reader.reports.removeAll()

            try await swap(reader) { reader.change(look) }

            switch look {
            case .theme:
                let color = await reader.controller.evaluateBridgeJSForTesting(background) as? String
                #expect(color != colorBefore)
                if layout == .paged {
                    #expect(try await reader.position() == position)
                }
            case .textSize:
                #expect(try await reader.number("parseFloat(getComputedStyle(document.body).fontSize)") == 26)
            case .size:
                #expect(try await reader.number("parseFloat(getComputedStyle(document.body).width)") == 860)
            }
            #expect(reader.controller.documentLoadCount == loads)
            let block = reader.controller.currentSnapshot.blockIndex
            // The row's Japanese text can end before the page begins.
            #expect([left.block, left.block + 1].contains(block), "block \(block), left \(left.block)")
            #expect(await reader.page(says: Reader.shows(block, of: "ja")))
            #expect(reader.saved == [block])
        }

        /// The place in the new edition is pages away from this page.
        @Test(arguments: Look.allCases, [BookLayoutMode.scroll, .paged])
        func aChangeOfLookDuringAnExchangeKeepsAPageWithoutTextOfTheNewEdition(
            _ look: Look,
            _ layout: BookLayoutMode
        ) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader, at: 34)
            try #require(await !reader.page(says: Reader.showsText(of: "ja")))
            // The page is laid out around its first text. What follows can go to the next one.
            let top = try await reader.firstText(of: "en")
            let position = try await reader.position()
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) { reader.change(look) }

            #expect(reader.controller.documentLoadCount == loads)
            #expect(
                await reader.page(says: Reader.shows(top.block, character: top.character, of: "en")),
                "\(top) has gone"
            )
            if look == .theme {
                #expect(try await abs(reader.position() - position) < reader.room(inPoints: 1.5))
            }
            #expect(reader.controller.currentSnapshot.blockIndex == 30)
            #expect(reader.saved == [30])
        }

        /// A long book takes longer to lay out than the reader waits for the scroll view.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aSlowChangeOfStyleIsWaitedForBeforeTheReaderIsReady(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            try await open(reader, at: 34)
            try #require(await !reader.page(says: Reader.showsText(of: "ja")))
            let loads = reader.controller.documentLoadCount
            var hasBegun = false
            try await reader.controller.during("applyStyle", heldFor: 2_000) { hasBegun = true }
            try await reader.controller.during("putFirst") { reader.change(.textSize) }

            reader.controller.swapEditions()
            try await wait { reader.controller.isDocumentReadyForTesting }
            // Both programs read the clock of the Mac, so how fast it runs them does not count.
            let ready = Date().timeIntervalSince1970 * 1_000

            try #require(hasBegun, "no new style was laid out")
            let end = try await reader.number("window.heldUntil")
            #expect(ready >= end, "ready \(end - ready) ms before the pass went on")
            #expect(reader.controller.documentLoadCount == loads)
        }

        @Test func aSwipeDuringAnExchangeIsTakenBack() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.reports.removeAll()

            try await swap(reader) { try? reader.swipeToTheNextPage() }

            #expect(try await reader.position() == position)
            try await expectOneReportOfThePage(in: "ja", of: reader)
        }

        /// The server has this position already, so nothing is saved.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func anAcceptedServerPositionDuringAnExchangeWins(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) {
                reader.controller.applyReconciledPosition(editionKey: "ja", blockIndex: 45, bookProgress: nil)
            }

            #expect(reader.controller.documentLoadCount == loads + 1)
            #expect(reader.controller.currentSnapshot.blockIndex == 45)
            #expect(await reader.page(says: Reader.shows(45, of: "ja")))
            #expect(reader.saved.isEmpty)
        }

        @Test func aReaderClosedDuringAnExchangeStaysSilent() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            var isClosed = false
            try await reader.controller.during("putFirst") {
                reader.controller.cleanup()
                isClosed = true
            }
            reader.controller.swapEditions()
            reader.reports.removeAll()

            try await wait { isClosed }
            try await Task.sleep(for: .seconds(2))

            #expect(!reader.controller.isDocumentReadyForTesting)
            #expect(reader.controller.documentLoadCount == loads)
            #expect(reader.saved.isEmpty)
        }

        /// The document is prepared by then, and on its way to the place of a jump.
        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aSwapOnTheWayToAPlaceOpensAtThatPlace(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()
            var isReady: Bool?
            try await reader.controller.during("scrollToBlock") {
                isReady = reader.controller.isDocumentReadyForTesting
                reader.controller.swapEditions()
            }

            try await swap(reader) { reader.controller.navigateToBlock(45) }

            #expect(isReady == false)
            #expect(reader.controller.documentLoadCount == loads)
            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            #expect(reader.controller.currentSnapshot.blockIndex == 53)
            #expect(await reader.page(says: Reader.shows(53, of: "en")))
            #expect(reader.saved == [53])
        }

        /// The picture takes the touches that begin on it. There is none before the web page has said where its columns
        /// stand, nor when it doesn't say, and this is the scroll of a finger then. The picture in this test makes no
        /// difference, for the test moves the scroll view itself and tells the reader of a finger.
        @Test func aScrollDuringAnExchangeIsKept() async throws {
            let reader = Reader(.compare, .sideBySide, .scroll)
            defer { reader.close() }
            _ = try await openInsideAParagraph(reader)
            let position = try await reader.position()
            reader.reports.removeAll()

            try await swap(reader) { _ = try? reader.scroll(by: 1200) }

            #expect(try await abs(reader.position() - position - 1200) <= 1)
            let place = try await reader.firstPlace()
            #expect(reader.saved.last == place.block, "saved \(reader.saved)")
            #expect(reader.controller.currentSnapshot.blockIndex == place.block)
        }

        enum Load: CaseIterable, Sendable {
            case otherCompanion
            case oneEdition
            case newCopyOfTheBook
            case lostWebProcess
        }

        @Test(arguments: Load.allCases, [BookLayoutMode.scroll, .paged])
        func aLoadDuringAnExchangeKeepsThePlace(_ load: Load, _ layout: BookLayoutMode) async throws {
            let reader = Reader(.compare, .sideBySide, layout)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            try await swap(reader) {
                switch load {
                case .otherCompanion: reader.controller.selectCompanionEdition("de")
                case .oneEdition: reader.controller.setEditionViewMode(.oneEdition)
                case .newCopyOfTheBook: reader.replaceTheBook()
                case .lostWebProcess: reader.tellOfALostWebProcess()
                }
            }

            #expect(reader.controller.documentLoadCount == loads + 1)
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            #expect(reader.controller.currentSnapshot.blockIndex == left.block)
            #expect(await reader.page(says: Reader.shows(left.block, of: "ja")))
            let comparesTheSameTwo = load == .newCopyOfTheBook || load == .lostWebProcess
            #expect(await reader.page(says: Reader.showsText(of: "en")) == comparesTheSameTwo)
            #expect(reader.saved == [left.block])
        }

        // MARK: - With a load

        @Test func aSwapWhileADocumentLoadsLoadsAnew() async throws {
            let reader = Reader(.compare, .sideBySide, .paged)
            defer { reader.close() }
            let left = try await openInsideAParagraph(reader)
            let loads = reader.controller.documentLoadCount
            reader.reports.removeAll()

            reader.replaceTheBook()
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads + 2)
            #expect(await reader.page(says: Reader.isFirst("ja")))
            #expect(await reader.page(says: Reader.shows(left.block, of: "ja")))
            #expect(reader.saved == [left.block])
        }

        @Test(arguments: [BookEditionViewMode.compare, .interlinear])
        func anEditionThatThePageDoesNotCompareIsLoaded(_ mode: BookEditionViewMode) async throws {
            let reader = Reader(mode, .sideBySide, .paged)
            defer { reader.close() }
            let left = try await openInsideASentence(reader)
            let loads = reader.controller.documentLoadCount

            if mode == .compare {
                reader.controller.selectActiveEdition("de")
            } else {
                reader.controller.swapEditions()
            }
            try await finish(reader)

            let edition = mode == .compare ? "de" : "ja"
            #expect(reader.controller.documentLoadCount == loads + 1)
            #expect(reader.controller.currentSnapshot.activeEditionKey == edition)
            #expect(await reader.page(says: Reader.shows(left.block, of: edition)))
        }

        @Test(arguments: [BookLayoutMode.scroll, .paged])
        func aLoadOpensAtTheMatchingSentence(_ layout: BookLayoutMode) async throws {
            let reader = Reader(.interlinear, .sideBySide, layout)
            defer { reader.close() }
            let left = try await openInsideASentence(reader)
            let wanted = Reader.counterpart(of: left, from: "en", to: "ja")
            reader.reports.removeAll()

            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.places == [wanted])
            #expect(await reader.page(says: Reader.shows(wanted.block, character: wanted.character, of: "ja")))
        }

        /// Each of the three is asked for before the one before it has opened. In Interlinear they are loads.
        @Test(arguments: [BookEditionViewMode.interlinear, .compare])
        func threeSwapsAtOnceKeepTheWayBack(_ mode: BookEditionViewMode) async throws {
            let reader = Reader(mode, .stacked, .paged)
            defer { reader.close() }
            let left = try await (mode == .compare ? openInsideAParagraph(reader) : openInsideASentence(reader))
            let position = try await reader.position()

            for _ in 0..<3 {
                reader.controller.swapEditions()
                #expect(!reader.controller.isDocumentReadyForTesting)
            }
            try await finish(reader)
            #expect(reader.controller.currentSnapshot.activeEditionKey == "ja")
            reader.reports.removeAll()
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            #expect(reader.places == [left])
            #expect(try await reader.position() == position)
        }

        enum Between: CaseIterable, Sendable {
            case nothing
            case turns
            case jumpToTheSamePlace
            case serverPositionAtTheSamePlace
            case sliderAtTheSamePlace
            case searchHitAndBack
            case backTwice
            case newCopyOfTheBook
        }

        @Test(arguments: Between.allCases)
        func goingBackReturnsToThePlaceUnlessTheReaderHasMoved(_ between: Between) async throws {
            let reader = Reader(.interlinear, .sideBySide, .paged)
            defer { reader.close() }
            // The slider and a position from the server lead to the start of a block.
            let isStart = between == .serverPositionAtTheSamePlace || between == .sliderAtTheSamePlace
            let left = try await openInsideASentence(reader, isStart ? 0 : 3)
            let position = try await reader.position()
            let landed = Reader.counterpart(of: left, from: "en", to: "ja")
            let mapped = Reader.counterpart(of: landed, from: "ja", to: "en")
            try #require(mapped != left, "the way back is the same as the matching sentence")
            if between == .backTwice {
                // Two places to go back to: this one in the other edition, and from there one in this edition.
                reader.controller.swapEditions()
                try await finish(reader)
                reader.controller.navigateToBlock(40, recordBackStack: true)
                try await Task.sleep(for: .milliseconds(500))
                reader.controller.swapEditions()
                try await finish(reader)
                reader.controller.navigateToBlock(left.block, charOffset: left.character, recordBackStack: true)
                try await Task.sleep(for: .milliseconds(500))
            }

            reader.controller.swapEditions()
            try await finish(reader)
            switch between {
            case .nothing:
                break
            case .turns:
                for _ in 0..<3 {
                    reader.controller.turnToNextPage()
                    try await Task.sleep(for: .milliseconds(400))
                }
            case .jumpToTheSamePlace:
                reader.controller.navigateToBlock(landed.block, charOffset: landed.character)
                try await Task.sleep(for: .milliseconds(500))
            case .serverPositionAtTheSamePlace:
                try #require(landed.character == 0)
                reader.controller.applyReconciledPosition(
                    editionKey: "ja", blockIndex: landed.block, bookProgress: nil
                )
                try await Task.sleep(for: .milliseconds(500))
            case .sliderAtTheSamePlace:
                try #require(landed.character == 0)
                // Less than a letter further, so that rounding does not lead to the block before.
                reader.controller.scrubToBookProgress(reader.controller.currentSnapshot.bookProgress + 0.0001)
                try await Task.sleep(for: .milliseconds(500))
            case .searchHitAndBack:
                reader.controller.navigateToSearchHit(Reader.searchHit(in: "en", block: 45))
                try await finish(reader)
                try #require(reader.controller.currentSnapshot.activeEditionKey == "en")
                reader.controller.navigateBack()
                try await finish(reader)
            case .backTwice:
                reader.controller.navigateBack()
                try await finish(reader)
                try #require(reader.controller.currentSnapshot.activeEditionKey == "en")
                reader.controller.navigateBack()
                try await finish(reader)
            case .newCopyOfTheBook:
                reader.replaceTheBook()
                try await finish(reader)
            }
            if between != .turns {
                try #require(reader.controller.currentSnapshot.activeEditionKey == "ja")
                try #require(reader.controller.currentSnapshot.blockIndex == landed.block)
            }
            reader.reports.removeAll()
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.currentSnapshot.activeEditionKey == "en")
            let place = try #require(reader.places.last)
            switch between {
            case .nothing:
                #expect(place == left)
                #expect(try await reader.position() == position)
            case .turns:
                #expect(place.block > left.block, "back at \(place)")
                #expect(try await reader.position() > position)
            case .jumpToTheSamePlace, .serverPositionAtTheSamePlace, .sliderAtTheSamePlace,
                 .searchHitAndBack, .backTwice, .newCopyOfTheBook:
                #expect(place == mapped)
            }
        }

        @Test func goingBackInAScrollingBookReturnsToThePlace() async throws {
            let reader = Reader(.interlinear, .sideBySide, .scroll)
            defer { reader.close() }
            let left = try await openInsideASentence(reader)
            let position = try await reader.position()
            let landed = Reader.counterpart(of: left, from: "en", to: "ja")
            try #require(Reader.counterpart(of: landed, from: "ja", to: "en") != left)
            let loads = reader.controller.documentLoadCount

            reader.controller.swapEditions()
            try await finish(reader)
            reader.reports.removeAll()
            reader.controller.swapEditions()
            try await finish(reader)

            #expect(reader.controller.documentLoadCount == loads + 2)
            #expect(reader.places == [left])
            #expect(try await abs(reader.position() - position) <= 1)
        }

        // MARK: - Helpers

        struct Place: Equatable, CustomStringConvertible {
            let block: Int
            let character: Int
            var description: String { "\(block):\(character)" }
        }

        private func open(
            _ reader: Reader,
            at block: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            try await finish(reader, sourceLocation: sourceLocation)
            reader.controller.navigateToBlock(block)
            try await Task.sleep(for: .milliseconds(500))
        }

        /// Leaves the reader at a place in the middle of a sentence, by a jump. In Interlinear every sentence begins a
        /// line of its own, so no turn or scroll leads to such a place there.
        private func openInsideASentence(
            _ reader: Reader,
            _ sentence: Int = 3,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Place {
            let edition = reader.controller.currentSnapshot.activeEditionKey
            let place = Place(block: 20, character: Reader.startOfSentence(sentence, ofBlock: 20, in: edition) + 10)
            try await finish(reader, sourceLocation: sourceLocation)
            reader.controller.navigateToBlock(place.block, charOffset: place.character)
            try await Task.sleep(for: .milliseconds(500))
            try #require(
                await reader.page(says: Reader.shows(place.block, character: place.character, of: edition)),
                sourceLocation: sourceLocation
            )
            return place
        }

        /// Leaves the reader at the start of a paragraph in the lower part of a page, by a jump.
        private func openAtAPlaceLowOnThePage(
            _ reader: Reader,
            from block: Int,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Place {
            let edition = reader.controller.currentSnapshot.activeEditionKey
            for candidate in block..<(block + 6) {
                try await open(reader, at: candidate, sourceLocation: sourceLocation)
                let place = Place(block: candidate, character: 0)
                guard try await reader.number(Reader.topEdge(of: place, in: edition)) > 450 else { continue }
                // A paragraph on another page can be as far from the top.
                try #require(
                    await reader.page(says: Reader.shows(place.block, character: 0, of: edition)),
                    sourceLocation: sourceLocation
                )
                return place
            }
            Issue.record("no paragraph begins low on a page", sourceLocation: sourceLocation)
            throw CancellationError()
        }

        /// Leaves the reader at a page of Compare that begins in the middle of a sentence, later in a paragraph.
        private func openInsideAParagraph(
            _ reader: Reader,
            near block: Int = 20,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Place {
            try await open(reader, at: block, sourceLocation: sourceLocation)
            let edition = reader.controller.currentSnapshot.activeEditionKey
            var places: [Place] = []
            for _ in 0..<12 {
                if reader.controller.preferences.layoutMode == .paged {
                    reader.controller.turnToNextPage()
                } else {
                    try reader.scroll(by: 130)
                }
                // Longer than the reader leaves a scroll before it reads the place, and than a turn's animation.
                try await Task.sleep(for: .milliseconds(500))
                let place = try await reader.firstPlace()
                places.append(place)
                let match = Reader.counterpart(of: place, from: edition, to: edition == "en" ? "ja" : "en")
                if match.character > 0, !Reader.isStartOfASentence(place, in: edition) {
                    try #require(
                        reader.controller.currentSnapshot.blockIndex == place.block,
                        sourceLocation: sourceLocation
                    )
                    return place
                }
            }
            Issue.record("no page begins inside a sentence: \(places)", sourceLocation: sourceLocation)
            throw CancellationError()
        }

        /// Swaps from a page without Japanese text that had Japanese first. The first text of that page, which this
        /// returns, then stands further down, on a page that begins with the row before.
        private func swapToAPageThatBeginsWithOtherText(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws -> Place {
            try await open(reader, at: 29, sourceLocation: sourceLocation)
            reader.controller.swapEditions()
            try await finish(reader, sourceLocation: sourceLocation)
            try await turnToAPageWithoutJapaneseText(reader, sourceLocation: sourceLocation)
            let kept = try await reader.firstText(of: "en")
            reader.controller.swapEditions()
            try await finish(reader, sourceLocation: sourceLocation)
            let top = try await reader.firstText(of: "ja")
            try #require(top.block < kept.block, "the page begins with \(top)", sourceLocation: sourceLocation)
            return kept
        }

        private func turnToAPageWithoutJapaneseText(
            _ reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            for _ in 0..<8 where await reader.page(says: Reader.showsText(of: "ja")) {
                reader.controller.turnToNextPage()
                try await Task.sleep(for: .milliseconds(500))
            }
            try #require(await !reader.page(says: Reader.showsText(of: "ja")), sourceLocation: sourceLocation)
            try #require(await reader.page(says: Reader.showsText(of: "en")), sourceLocation: sourceLocation)
        }

        /// Swaps the editions and runs `act` while the page is held at the start of the exchange.
        private func swap(
            _ reader: Reader,
            during act: @escaping @MainActor () -> Void,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            var isReady: Bool?
            try await reader.controller.during("putFirst") {
                isReady = reader.controller.isDocumentReadyForTesting
                act()
            }
            reader.controller.swapEditions()
            try await wait(sourceLocation: sourceLocation) { isReady != nil }
            #expect(isReady == false, "the exchange was over", sourceLocation: sourceLocation)
            try await finish(reader, sourceLocation: sourceLocation)
        }

        private func finish(_ reader: Reader, sourceLocation: SourceLocation = #_sourceLocation) async throws {
            try await wait(sourceLocation: sourceLocation) { reader.controller.isDocumentReadyForTesting }
            // The scroll view can report an older offset for a moment after the page has scrolled.
            try await Task.sleep(for: .milliseconds(500))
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

        private func expectOneReportOfThePage(
            in edition: String,
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            #expect(reader.reports.map(\.editionKey) == [edition], sourceLocation: sourceLocation)
            let block = try #require(reader.saved.last, sourceLocation: sourceLocation)
            #expect(reader.controller.currentSnapshot.blockIndex == block, sourceLocation: sourceLocation)
            #expect(
                await reader.page(says: Reader.shows(block, of: edition)),
                "block \(block) of \(edition) is not on the page",
                sourceLocation: sourceLocation
            )
        }

        /// The first line that begins on a page can stand most of a line down, and a swap keeps it there. The room above
        /// its letters differs a little with their size, which is not the same in the first and second edition of a row.
        private func expect(
            _ text: Reader.Text,
            at top: Double,
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            let now = try await reader.number(Reader.topEdge(of: text.place, in: text.edition))
            #expect(
                abs(now - top) <= 2,
                "\(text.place) of \(text.edition) is \(now) points from the top, not \(top)",
                sourceLocation: sourceLocation
            )
        }

        private func expectAPage(
            in edition: String,
            with columns: Columns,
            of reader: Reader,
            sourceLocation: SourceLocation = #_sourceLocation
        ) async throws {
            #expect(await reader.page(says: Reader.isFirst(edition)), sourceLocation: sourceLocation)
            let isStacked = await reader.page(says: "window.__taiyakuBookBridge.sidesOnScreen() === null")
            #expect(isStacked == (columns == .stacked), sourceLocation: sourceLocation)
            try await expectOneReportOfThePage(in: edition, of: reader, sourceLocation: sourceLocation)
        }

        /// `BookEditionPictureTests` opens the same book.
        @MainActor
        final class Reader {
            let controller: TaiyakuBookReaderViewController
            var reports: [ReadingProgress] = []
            var saved: [Int] { places.map(\.block) }
            var places: [Place] {
                reports.map {
                    Place(block: $0.bookLocator?.blockIndex ?? -1, character: $0.bookLocator?.charOffsetInBlock ?? -1)
                }
            }
            private let window: UIWindow

            init(_ mode: BookEditionViewMode, _ columns: Columns, _ layout: BookLayoutMode) {
                controller = TaiyakuBookReaderViewController(
                    volumeID: "v1",
                    book: Self.book,
                    editions: Self.editions,
                    activeEditionKey: "en",
                    companionEditionKey: "ja",
                    isOffline: false,
                    initialLocator: nil,
                    preferences: BookReaderPreferences(layoutMode: layout, editionViewMode: mode),
                    imageLoader: { _, _, _ in nil }
                )
                // At a width of 600 each sentence of the book fills one line, and no page begins inside one.
                window = UIWindow(frame: CGRect(x: 0, y: 0, width: columns.width, height: 768))
                controller.onProgressChange = { [weak self] progress, _ in
                    self?.reports.append(progress)
                }
                window.rootViewController = controller
                window.makeKeyAndVisible()
                controller.view.layoutIfNeeded()
            }

            func close() {
                controller.cleanup()
                window.isHidden = true
            }

            var webView: WKWebView? {
                controller.view.subviews.lazy.compactMap { $0 as? WKWebView }.first
            }

            func change(to edition: String, by way: Way) {
                switch way {
                case .swap: controller.swapEditions()
                case .choosingTheCompanion: controller.selectActiveEdition(edition)
                }
            }

            func set(_ change: (inout BookReaderPreferences) -> Void) {
                var preferences = controller.preferences
                change(&preferences)
                controller.applyPreferences(preferences)
            }

            func resize(to size: CGSize) {
                window.frame.size = size
                window.layoutIfNeeded()
            }

            func change(_ look: Look) {
                switch look {
                case .theme: set { $0.theme = .midnight }
                case .textSize: set { $0.fontSize = 26 }
                case .size: resize(to: CGSize(width: 860, height: 900))
                }
            }

            func replaceTheBook() {
                controller.updateBookDocument(Self.book, editions: Self.editions, isOffline: false)
            }

            func tellOfALostWebProcess() {
                guard let webView else { return }
                controller.webViewWebContentProcessDidTerminate(webView)
            }

            func scroll(by distance: Double) throws {
                let scrollView = try #require(webView).scrollView
                controller.scrollViewWillBeginDragging(scrollView)
                scrollView.contentOffset.y += distance
            }

            /// What UIKit says and does when a finger swipes to the next page.
            func swipeToTheNextPage() throws {
                let scrollView = try #require(webView).scrollView
                controller.scrollViewWillBeginDragging(scrollView)
                var target = CGPoint(x: scrollView.contentOffset.x + scrollView.bounds.width, y: 0)
                controller.scrollViewWillEndDragging(scrollView, withVelocity: .zero, targetContentOffset: &target)
                scrollView.setContentOffset(target, animated: false)
                controller.scrollViewDidEndDecelerating(scrollView)
            }

            /// Lights the sentence of `edition` that a place is in, through the menu's Highlight match.
            func light(_ place: Place, of edition: String) async throws {
                let index = Self.book.editions[edition]?.blocks[place.block].sentences.lastIndex { $0[0] <= place.character }
                let sentence = place.block * Self.sentenceCount + (try #require(index))
                try #require(await page(says: """
                (function () {
                  var sentence = document.querySelector('[data-edition="\(edition)"] [data-sentence="\(sentence)"]');
                  window.getSelection().selectAllChildren(sentence);
                  return !window.getSelection().isCollapsed;
                })()
                """))
                controller.highlightSelectedMatchForTesting()
                // The web page answers in the order it is asked, so Highlight match has its answer once this has.
                _ = await page(says: "true")
                try #require(controller.currentSnapshot.hasHighlightedSentencePair)
            }

            func countStylePasses() async throws {
                let isInstalled = await page(says: """
                (function () {
                  var applyStyle = window.__taiyakuBookBridge.applyStyle;
                  window.stylePasses = 0;
                  window.__taiyakuBookBridge.applyStyle = function () {
                    window.stylePasses += 1;
                    return applyStyle.apply(this, arguments);
                  };
                  return true;
                })()
                """)
                try #require(isInstalled)
            }

            func page(says script: String) async -> Bool {
                await controller.evaluateBridgeJSForTesting(script) as? Bool ?? false
            }

            func number(_ script: String) async throws -> Double {
                let value = await controller.evaluateBridgeJSForTesting(script) as? NSNumber
                return try #require(value?.doubleValue, "\(script)")
            }

            /// The page or, in a scrolling book, the offset. The web page and the scroll view have to agree on it.
            func position() async throws -> Double {
                let scrollView = try #require(webView).scrollView
                let isPaged = controller.preferences.layoutMode == .paged
                let inThePage = try await number(isPaged ? "window.scrollX / window.innerWidth" : "window.scrollY")
                let onScreen = isPaged
                    ? scrollView.contentOffset.x / scrollView.bounds.width
                    : scrollView.contentOffset.y
                #expect(
                    abs(inThePage - onScreen) <= room(inPoints: 1),
                    "\(inThePage) in the page, \(onScreen) on screen"
                )
                return inThePage
            }

            /// How far two answers of `position` for the same place can be apart. In pages it is only what rounding
            /// takes, for one is the page before.
            func room(inPoints points: Double) -> Double {
                controller.preferences.layoutMode == .paged ? 0.01 : points
            }

            func firstPlace() async throws -> Place {
                let found = await controller.evaluateBridgeJSForTesting("window.__taiyakuBookBridge.computeAnchor()")
                let anchor = try #require(found as? [String: Any])
                return Place(
                    block: try #require(anchor["blockIndex"] as? NSNumber).intValue,
                    character: try #require(anchor["charOffsetInBlock"] as? NSNumber).intValue
                )
            }

            /// The first character of an edition whose line begins on the page. `firstPlace` answers with character 0
            /// of a block of which only the foot of the last line is in view.
            ///
            /// - Parameter distance: How far below the top of the window to begin.
            func firstText(of edition: String, after distance: Double = 0) async throws -> Place {
                let found = try await number("""
                (function () {
                  var blocks = document.querySelectorAll('p[data-edition="\(edition)"]');
                  for (var i = 0; i < blocks.length; i++) {
                    var rect = blocks[i].getBoundingClientRect();
                    if (rect.right <= 1 || rect.bottom <= \(distance) + 1) { continue; }
                    var walker = document.createTreeWalker(blocks[i], NodeFilter.SHOW_TEXT, function (node) {
                      return node.parentNode.closest('[data-aside]') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
                    });
                    var before = 0;
                    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
                      for (var j = 0; j < node.nodeValue.length; j++) {
                        var range = document.createRange();
                        range.setStart(node, j);
                        range.setEnd(node, j + 1);
                        var character = range.getClientRects()[0];
                        if (character && character.left >= -1 && character.top >= \(distance) - 1) {
                          return Number(blocks[i].getAttribute('data-block')) * 10000 + before + j;
                        }
                      }
                      before += node.nodeValue.length;
                    }
                  }
                  return -1;
                })()
                """)
                try #require(found >= 0, "no text of \(edition) begins on the page")
                return Place(block: Int(found) / 10_000, character: Int(found) % 10_000)
            }

            /// The first text of a scrolling book in either edition, from `distance` below the top of the window.
            func firstText(after distance: Double) async throws -> Text {
                let english = try await firstText(of: "en", after: distance)
                let japanese = try await firstText(of: "ja", after: distance)
                let englishTop = try await number(Self.topEdge(of: english, in: "en"))
                let japaneseTop = try await number(Self.topEdge(of: japanese, in: "ja"))
                return englishTop < japaneseTop
                    ? Text(place: english, edition: "en", top: englishTop)
                    : Text(place: japanese, edition: "ja", top: japaneseTop)
            }

            struct Text {
                let place: Place
                let edition: String
                /// How far from the top edge of the window it stands.
                let top: Double
            }

            static func isFirst(_ edition: String) -> String {
                """
                Array.from(document.querySelectorAll('.taiyaku-row')).every(function (row) {
                  return row.children[0].getAttribute('data-edition') === '\(edition)';
                }) && document.querySelectorAll('.taiyaku-row').length > 0
                """
            }

            /// Whether any of a block is on the page, or a certain character of it.
            static func shows(_ block: Int, character: Int? = nil, of edition: String) -> String {
                """
                (function () {
                  var rect = \(rect(of: block, character: character, in: edition));
                  return !!rect && rect.right > 1 && rect.left < window.innerWidth - 1
                    && rect.bottom > 1 && rect.top < window.innerHeight - 1;
                })()
                """
            }

            /// How far from the left edge of the window a character stands.
            static func leftEdge(of place: Place, in edition: String) -> String {
                "\(rect(of: place.block, character: place.character, in: edition)).left"
            }

            /// How far from the top edge of the window a character stands.
            static func topEdge(of place: Place, in edition: String) -> String {
                "\(rect(of: place.block, character: place.character, in: edition)).top"
            }

            private static func rect(of block: Int, character: Int?, in edition: String) -> String {
                """
                (function () {
                  var block = document.querySelector('p[data-edition="\(edition)"][data-block="\(block)"]');
                  if (!block) { return null; }
                  var rect = block.getBoundingClientRect();
                  var character = \(character.map { "\($0)" } ?? "null");
                  if (character !== null) {
                    var walker = document.createTreeWalker(block, NodeFilter.SHOW_TEXT, function (node) {
                      return node.parentNode.closest('[data-aside]') ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
                    });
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
                  return rect;
                })()
                """
            }

            static func showsText(of edition: String) -> String {
                """
                Array.from(document.querySelectorAll('p[data-edition="\(edition)"]')).some(function (block) {
                  var rect = block.getBoundingClientRect();
                  return rect.right > 1 && rect.left < window.innerWidth - 1
                    && rect.bottom > 1 && rect.top < window.innerHeight - 1;
                })
                """
            }

            static func startOfSentence(_ index: Int, ofBlock block: Int, in edition: String) -> Int {
                book.editions[edition]?.blocks[block].sentences[index][0] ?? 0
            }

            static func counterpart(of place: Place, from: String, to: String) -> Place {
                let found = TaiyakuBookEngine.counterpartPlace(
                    in: book, from: from, to: to, blockIndex: place.block, utf16Offset: place.character
                )
                return Place(block: found.blockIndex, character: found.utf16Offset)
            }

            static func isStartOfASentence(_ place: Place, in edition: String) -> Bool {
                book.editions[edition]?.blocks[place.block].sentences.contains { $0[0] == place.character } ?? false
            }

            static func searchHit(in edition: String, block: Int) -> TaiyakuBookSearchHit {
                TaiyakuBookSearchHit(
                    id: "hit",
                    editionKey: edition,
                    blockIndex: block,
                    utf16Start: 0,
                    utf16End: 4,
                    excerpt: "hit",
                    matchRangeInExcerpt: 0..<3
                )
            }

            /// English blocks 30 to 37 and 68 to 75 have no Japanese text, which is more than a page each time. From
            /// block 38 on, the Japanese number is 8 lower.
            private static let book: TaiyakuBookDocument = {
                let pairs = (0..<30).map { ($0, $0) } + (38..<68).map { ($0, $0 - 8) }
                func links(_ unit: Int) -> [[Int]] {
                    let matched = pairs.flatMap { english, japanese in
                        (0..<unit).map { step in
                            let (from, to) = (english * unit + step, japanese * unit + step)
                            return [from, from + 1, to, to + 1]
                        }
                    }
                    let gaps = [
                        [30 * unit, 38 * unit, 30 * unit, 30 * unit],
                        [68 * unit, 76 * unit, 60 * unit, 60 * unit],
                    ]
                    return (matched + gaps).sorted { $0[0] < $1[0] }
                }
                func same(_ unit: Int) -> [[Int]] {
                    (0..<(76 * unit)).map { [$0, $0 + 1, $0, $0 + 1] }
                }
                return TaiyakuBookDocument(
                    title: "Sample",
                    hub: "en",
                    editions: [
                        "en": edition("English", "en", 76) { "Sentence \($1) of paragraph \($0) is made up for the swap of two editions. " },
                        "ja": edition("Japanese", "ja", 60) { "第\($0)段落の\($1)番目の文は、版の入れ替えを確かめるための文章です。" },
                        "de": edition("German", "de", 76) { "Satz \($1) im Absatz \($0) ist für den Tausch der Ausgaben erfunden. " },
                    ],
                    alignments: [
                        TaiyakuBookAlignment(to: "ja", links: links(1), sentences: links(sentenceCount)),
                        TaiyakuBookAlignment(to: "de", links: same(1), sentences: same(sentenceCount)),
                    ]
                )
            }()

            private static let sentenceCount = 8

            private static func edition(
                _ label: String,
                _ language: String,
                _ blockCount: Int,
                _ sentence: (Int, Int) -> String
            ) -> TaiyakuBookEdition {
                let blocks = (0..<blockCount).map { block in
                    var text = ""
                    var sentences: [[Int]] = []
                    for index in 0..<sentenceCount {
                        let start = text.utf16.count
                        text += sentence(block, index)
                        sentences.append([start, text.utf16.count])
                    }
                    return TaiyakuBookBlock(text: text, heading: false, sentences: sentences)
                }
                return TaiyakuBookEdition(label: label, language: language, blocks: blocks, documentStarts: [0])
            }

            private static let editions = ["en", "ja", "de"].map { key in
                Edition(
                    id: "v1:\(key)",
                    key: key,
                    label: key,
                    pageCount: 76,
                    isDefault: key == "en",
                    mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10),
                    volumeID: "v1"
                )
            }
        }
    }
}

/// What tests do to a function of the web page's bridge.
extension TaiyakuBookReaderViewController {
    /// Runs `act` once, while the page is held at the start of the next call of `function`. The end of the last hold is
    /// `window.heldUntil`.
    func during(
        _ function: String,
        heldFor milliseconds: Int = 1_000,
        _ act: @escaping @MainActor () -> Void
    ) async throws {
        let webView = try #require(view.subviews.lazy.compactMap { $0 as? WKWebView }.first)
        webView.configuration.userContentController.add(
            CallObserver(act),
            contentWorld: .world(name: "taiyaku-book-reader"),
            name: function
        )
        let isInstalled = await evaluateBridgeJSForTesting("""
        (function () {
          var bridge = window.__taiyakuBookBridge;
          var original = bridge['\(function)'];
          bridge['\(function)'] = function () {
            bridge['\(function)'] = original;
            window.webkit.messageHandlers['\(function)'].postMessage('');
            var end = Date.now() + \(milliseconds);
            while (Date.now() < end) {}
            window.heldUntil = end;
            return original.apply(this, arguments);
          };
          return true;
        })()
        """) as? Bool
        try #require(isInstalled == true)
    }

    /// Has every call of `function` fail in the document on screen.
    func breakOff(_ function: String) async throws {
        let isBroken = await evaluateBridgeJSForTesting("""
        window.__taiyakuBookBridge['\(function)'] = function () { throw new Error('no'); };
        true
        """) as? Bool
        try #require(isBroken == true)
    }
}

@MainActor
private final class CallObserver: NSObject, WKScriptMessageHandler {
    private let act: @MainActor () -> Void

    init(_ act: @escaping @MainActor () -> Void) {
        self.act = act
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        let act = act
        // The web view keeps its handlers, and this one can keep the reader.
        userContentController.removeScriptMessageHandler(forName: message.name, contentWorld: message.world)
        act()
    }
}
#endif
