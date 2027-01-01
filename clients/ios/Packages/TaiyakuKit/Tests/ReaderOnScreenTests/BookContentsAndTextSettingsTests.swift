#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import TestSupport
@testable import ReaderEngine

extension ReaderOnScreenTests {
    /// What the menu's buttons open in the ebook readers, and what a choice there does.
    @Suite(.timeLimit(.minutes(2)))
    @MainActor
    struct BookContentsAndTextSettingsTests {
        @Test(
            "A chapter chosen in Contents opens, and the return button leads back",
            arguments: HostedBook.Reader.allCases
        )
        func aChapterFromContents(reader: HostedBook.Reader) async throws {
            let book = try await HostedBook.open(reader)
            defer { book.close() }
            let home = await book.turnPage()
            let isOpening: (String) -> Bool = { place in
                switch reader {
                // The heading itself, since each paragraph of the chapter begins with the same words. The first
                // paragraph can begin on the next page.
                case .book: place.components(separatedBy: " | ").contains("The Storm")
                // The EPUB's chapter calls itself by its number.
                case .epub: place.contains("2: Chapter 2 | Line 1 of")
                }
            }
            try #require(!isOpening(home))
            let saved = try #require(book.reports.places.last)
            try await book.showMenu()
            try await book.screen.press("Table of Contents")
            try await book.screen.press("The Storm")

            #expect(await comes { book.isInFront }, "Contents is still there")
            let there = await book.restingPlace(where: isOpening)
            #expect(isOpening(there), "\(there)")

            try await book.showMenu()
            let hasWayBack = await comes { book.screen.labels().contains("Return to Previous Location") }
            #expect(hasWayBack, "\(book.screen.labels())")
            try await book.screen.press("Return to Previous Location")
            let end = await book.restingPlace { $0 == home }
            #expect(end == home)
            #expect(book.reports.places.last == saved)
        }

        /// Of the reader of a server's text alone. The other numbers the chapters of an EPUB that names none.
        @Test("A book without contents says so")
        func aBookWithoutContents() async throws {
            let book = try await HostedBook.open(blocks: (1...10).map { HostedBook.prose("Paragraph \($0).") })
            defer { book.close() }
            try await book.showMenu()
            try await book.screen.press("Table of Contents")

            let saysSo = await comes { book.screen.labels().contains { $0.hasPrefix("No Table of Contents") } }
            #expect(saysSo, "\(book.screen.labels())")
        }

        @Test(
            "The size and the font chosen in the text settings change the page and are kept",
            arguments: HostedBook.Reader.allCases
        )
        func sizeAndFont(reader: HostedBook.Reader) async throws {
            let book = try await HostedBook.open(reader, size: Self.sizeWithAllSettings)
            defer { book.close() }
            await expect(type: "Iowan Old Style, 18px", in: book)
            try await book.showMenu()
            try await book.screen.press("Appearance Settings")

            try await book.screen.press("A+")
            await expect(type: "Iowan Old Style, 19px", in: book)
            #expect(book.reports.preferences.last?.fontSize == 19)
            try await book.screen.press("A−")
            try await book.screen.press("A−")
            await expect(type: "Iowan Old Style, 17px", in: book)
            #expect(book.reports.preferences.last?.fontSize == 17)

            try await book.screen.press("Font")
            try await book.screen.press("Georgia")
            await expect(type: "Georgia, 17px", in: book)
            #expect(book.reports.preferences.last?.fontFamily == .georgia)
            #expect(book.reports.preferences.last?.fontSize == 17)
        }

        @Test("Reset brings back the page's first look, and that is kept", arguments: HostedBook.Reader.allCases)
        func reset(reader: HostedBook.Reader) async throws {
            let chosen = BookReaderPreferences(theme: .sepia, fontFamily: .georgia, fontSize: 24, pageTransition: .instant)
            let book = try await HostedBook.open(reader, preferences: chosen, size: Self.sizeWithAllSettings)
            defer { book.close() }
            await expect(type: "Georgia, 24px", in: book)
            try await book.showMenu()
            try await book.screen.press("Appearance Settings")
            try await book.screen.press("Reset Appearance to Defaults")

            await expect(type: "Iowan Old Style, 18px", in: book)
            #expect(book.reports.preferences.last == .default)
        }

        /// The other reader has a menu for its editions, which a test cannot open.
        @Test("Switch Edition hands on the chosen edition of an EPUB")
        func switchEdition() async throws {
            let book = try await HostedBook.open(.epub)
            defer { book.close() }
            try await book.showMenu()
            try await book.screen.press("Switch Edition")
            try await book.screen.press("Japanese")

            #expect(await comes { book.isInFront }, "The list of editions is still there")
            #expect(book.reports.chosenEditions == ["ja"])
        }

        @Test("Close Reader leaves the book", arguments: HostedBook.Reader.allCases)
        func closeReader(reader: HostedBook.Reader) async throws {
            let book = try await HostedBook.open(reader)
            defer { book.close() }
            try await book.showMenu()
            #expect(book.reports.closings == 0)
            try await book.screen.press("Close Reader")
            #expect(book.reports.closings == 1)
        }

        /// A list makes only the rows that fit, and Reset is the last of the settings.
        private static let sizeWithAllSettings = CGSize(width: 402, height: 1_800)

        private func expect(
            type: String, in book: HostedBook, sourceLocation: SourceLocation = #_sourceLocation
        ) async {
            _ = await comes { await book.type() == type }
            let shown = await book.type()
            #expect(shown == type, sourceLocation: sourceLocation)
        }
    }
}
#endif
