#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import TestSupport
import UIKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// What the reader of a server's text opens over the page.
    ///
    /// One test of a note and one of a picture begin where the page has told the reader what was tapped, and the others
    /// where the reader has understood it. The page's own script, which finds out what is under a finger, is not checked.
    @Suite(.timeLimit(.minutes(2)))
    @MainActor
    struct BookNoteAndPictureTests {
        @Test("A footnote opens its text, a note in it opens the next, and Back returns")
        func aNoteLeadsToAnother() async throws {
            let book = try await openBookWithNotes()
            defer { book.close() }
            let page = await book.restingPlace()
            try #require(page.contains("Paragraph 0."), "\(page)")

            tap(on: ["kind": "link", "edition": "en", "block": Self.firstNote, "isNote": true], in: book)
            await expect(note: "The lamp burned oil. See the keeper.", in: book)
            await #expect(throws: Never.self) { try await book.screen.waitUntilGone("Back", beside: "Done") }

            try await book.followLinkInNote()
            await expect(note: "The keeper was a cousin.", in: book)
            #expect(await comes { book.screen.labels().contains("Back") }, "\(book.screen.labels())")
            try await book.screen.pressBarButton("Back")
            await expect(note: "The lamp burned oil. See the keeper.", in: book)
            await #expect(throws: Never.self) { try await book.screen.waitUntilGone("Back", beside: "Done") }

            try await book.screen.pressBarButton("Done")
            #expect(await comes { book.isInFront })
            let end = await book.restingPlace()
            #expect(end == page)
        }

        @Test("Go to note moves the book to the note on show, and the way back leads home")
        func goToNoteAndBack() async throws {
            let book = try await openBookWithNotes()
            defer { book.close() }
            let home = await book.turnPage()
            try #require(!home.contains("The keeper was"))
            let saved = try #require(book.reports.places.last)

            book.text?.onOpenFootnote?("en", Self.firstNote)
            await expect(note: "The lamp burned oil. See the keeper.", in: book)
            try await book.followLinkInNote()
            await expect(note: "The keeper was a cousin.", in: book)
            try await book.screen.press("Go to note")

            #expect(await comes { book.isInFront })
            let there = await book.restingPlace { $0.contains("The keeper was") }
            #expect(there.contains("The keeper was"))

            try await book.showMenu()
            let hasWayBack = await comes { book.screen.labels().contains("Return to Previous Location") }
            #expect(hasWayBack, "\(book.screen.labels())")
            try await book.screen.press("Return to Previous Location")
            let end = await book.restingPlace { $0 == home }
            #expect(end == home)
            #expect(book.reports.places.last == saved)
        }

        @Test("A picture opens full screen with its caption, and a double tap zooms in and out")
        func aPictureZooms() async throws {
            let picture = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 40)).pngData { context in
                UIColor.gray.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 30, height: 40))
            }
            let book = try await HostedBook.open(blocks: Self.blocks) { key, index, _ in
                key == "en" && index == 3 ? (picture, "image/png") : nil
            }
            defer { book.close() }

            let address = TaiyakuBookRoute.imageURL(host: "book", editionKey: "en", imageIndex: 3).absoluteString
            tap(on: ["kind": "image", "src": address, "alt": "The lamp in the window"], in: book)
            #expect(await comes { book.screen.labels().contains("The lamp in the window") }, "\(book.screen.labels())")
            #expect(await comes { pictureOnShow(in: book) != nil }, "\(book.screen.labels())")
            let shown = try #require(pictureOnShow(in: book))
            #expect(shown.zoomScale == 1)

            try doubleTap(shown)
            #expect(await comes { shown.zoomScale > 1 })
            try doubleTap(shown)
            #expect(await comes { shown.zoomScale == 1 })

            try await book.screen.press("Close Image")
            #expect(await comes { book.isInFront })
        }

        @Test("A picture that cannot be read says so", arguments: [nil, Data("not a picture".utf8)])
        func aPictureCannotBeRead(answer: Data?) async throws {
            let book = try await HostedBook.open(blocks: Self.blocks) { _, _, _ in answer.map { ($0, "image/png") } }
            defer { book.close() }

            book.text?.onOpenFigure?("en", 3, "The lamp in the window")
            let saysSo = await comes { book.screen.labels().contains { $0.hasPrefix("Image Unavailable") } }
            #expect(saysSo, "\(book.screen.labels())")
        }

        private static let (firstNote, secondNote) = (12, 24)

        /// Pages of prose with two notes among them, the first of which refers to the second.
        private static let blocks: [TaiyakuBookBlock] = (0..<30).map { index in
            switch index {
            case firstNote:
                let text = "The lamp burned oil. See the keeper."
                let link = TaiyakuBookMark.link(
                    start: 21, end: text.utf16.count, target: TaiyakuBookLinkTarget(note: true, block: secondNote)
                )
                return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]], marks: [link])
            case secondNote:
                let text = "The keeper was a cousin."
                return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
            default:
                return HostedBook.prose("Paragraph \(index).")
            }
        }

        private func openBookWithNotes() async throws -> HostedBook {
            try await HostedBook.open(blocks: Self.blocks)
        }

        /// Has the reader take in what the page says of a tap: `hit` is what the page's script found under the finger.
        private func tap(on hit: [String: Any], in book: HostedBook) {
            book.text?.routeTapPayloadForTesting(hit, at: CGPoint(x: 200, y: 300), timestampMs: 1_000)
        }

        private func expect(
            note words: String, in book: HostedBook, sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            _ = await comes { await book.note() == words }
            let shown = await book.note()
            #expect(shown == words, sourceLocation: sourceLocation)
        }

        /// The scroll view in front that zooms a picture, once there is a picture in it.
        private func pictureOnShow(in book: HostedBook) -> UIScrollView? {
            func scrollViews(in view: UIView) -> [UIScrollView] {
                ((view as? UIScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
            }
            guard !book.isInFront else { return nil }
            return scrollViews(in: book.screen.front.view).first { scrollView in
                let zoomed = scrollView.delegate?.viewForZooming?(in: scrollView) as? UIImageView
                return zoomed?.image?.size.width ?? 0 > 0 && scrollView.bounds.width > 0
            }
        }

        /// UIKit gives no way to make a recognizer of its own see a tap.
        private func doubleTap(_ scrollView: UIScrollView) throws {
            let recognizers = (scrollView.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
            let doubleTap = try #require(recognizers.first { $0.numberOfTapsRequired == 2 && $0.isEnabled })
            let handler = try #require(scrollView.delegate as? NSObject)
            handler.perform(NSSelectorFromString("handleDoubleTap:"), with: doubleTap)
        }
    }
}
#endif
