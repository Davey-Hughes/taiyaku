#if canImport(UIKit)
import CoreModels
import Foundation
import TaiyakuAPI
import Testing
import TestSupport
import ZIPFoundation
@testable import AppUI
@testable import ReaderEngine

/// What a reader sees when a volume opens, when it cannot be opened, and when a book has more than one file.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ReaderOpeningTests {
    @Test("A volume that cannot be opened says so, and Try Again opens it once the server answers")
    func tryAgainOpensTheVolume() async throws {
        let comics = try await ComicShelf(pageCounts: [3], onServer: [1])
        defer { comics.close() }
        comics.setAnswering(false, for: 1)
        try await comics.reader.open(comics.volumes[0])
        #expect(await saysThatAVolumeCannotBeOpened(comics.reader))

        comics.setAnswering(true, for: 1)
        try await comics.reader.screen.press("Try Again")
        await comics.reader.expectComic("Volume 1, page 1 of 3")
    }

    @Test("The way back from a next volume that cannot be opened leads to the end of the first")
    func wayBackLeadsToTheFirstVolume() async throws {
        let comics = try await ComicShelf(pageCounts: [3, 4], onServer: [1, 2])
        defer { comics.close() }
        comics.setAnswering(false, for: 2)
        try await comics.reader.open(comics.volumes[0], page: 2)
        await comics.reader.expectComic("Volume 1, page 3 of 3")

        try await comics.reader.comic().stepForward(animated: false)
        try await comics.reader.screen.press(ComicShelf.offerOfSecondVolume)
        #expect(await saysThatAVolumeCannotBeOpened(comics.reader))
        try await comics.reader.screen.press("Back to Vol. 1")
        await comics.reader.expectComic("Volume 1, page 3 of 3")
    }

    @Test("A book from a Taiyaku server opens as the text that the server has")
    func bookOpensAsText() async throws {
        let book = try BookOnServer()
        defer { book.reader.close() }
        try book.setText("The words of the server.")
        try await book.reader.open(book.shelf.volume)
        await book.reader.expectBook("Text: The words of the server.")
    }

    @Test("A book opens from its EPUB where the server has no text")
    func bookOpensFromItsFile() async throws {
        let book = try BookOnServer()
        defer { book.reader.close() }
        try await book.reader.open(book.shelf.volume)
        await book.reader.expectBook("EPUB: The words of the Japanese file.")
    }

    @Test("Another EPUB edition that cannot be had leaves the old one open, and opens once it can")
    func anotherEditionOpens() async throws {
        let book = try BookOnServer()
        defer { book.reader.close() }
        let english = book.shelf.server["/en/download"]
        book.shelf.server["/en/download"] = .status(500)
        try await book.reader.open(book.shelf.volume)
        await book.reader.expectBook("EPUB: The words of the Japanese file.")
        // The bars, as a tap in the middle of the page shows them.
        try #require(book.reader.bookInFront as? BookReaderViewController).onToggleHUD?()

        try await book.chooseEnglish()
        let screen = book.reader.screen
        #expect(await comes { screen.alert != nil })
        #expect(screen.labels().first == "Unable to Switch Edition")
        #expect(screen.labels().contains { $0.hasPrefix("Could not switch to “English”. ") })
        try await screen.answer("OK")
        await book.reader.expectBook("EPUB: The words of the Japanese file.")

        book.shelf.server["/en/download"] = english
        try await book.chooseEnglish()
        await book.reader.expectBook("EPUB: The words of the English file.")
    }

    private func saysThatAVolumeCannotBeOpened(_ reader: ReaderScreen) async -> Bool {
        await comes { reader.screen.labels().contains("Unable to Open Volume") }
    }
}

/// A book of a Taiyaku server, in a Japanese and an English file, and the reader to open it in. The server has no text of
/// the book until a test sets one.
@MainActor
private final class BookOnServer {
    let shelf: BookShelf
    let reader: ReaderScreen

    init() throws {
        shelf = try BookShelf()
        reader = ReaderScreen(environment: shelf.env)
        shelf.server[""] = .data(Data("""
        {"taiyaku":1,"work":{"title":"Moon Harbour","reading":"ltr"},"hub":"ja","alignments":[],"editions":{
         "ja":{"label":"Japanese","members":[{"path":"ja.epub","sha256":"ja","pages":100}],"spreads":[],"book":true},
         "en":{"label":"English","members":[{"path":"en.epub","sha256":"en","pages":100}],"spreads":[],"book":true}}}
        """.utf8), type: "application/json")
        shelf.server["/progress"] = .status(204)
        shelf.server["/ja/download"] = .data(try Self.epub("The words of the Japanese file."), type: "application/epub+zip")
        shelf.server["/en/download"] = .data(try Self.epub("The words of the English file."), type: "application/epub+zip")
    }

    func setText(_ words: String) throws {
        let edition = TaiyakuBookEdition(
            label: "Japanese", blocks: [TaiyakuBookBlock(text: words, heading: false)], documentStarts: [0]
        )
        let text = TaiyakuBookDocument(title: "Moon Harbour", hub: nil, editions: ["ja": edition], alignments: [])
        shelf.server["/book"] = .data(try JSONEncoder().encode(text), type: "application/json")
    }

    func chooseEnglish() async throws {
        try await reader.screen.press("Switch Edition")
        try await reader.screen.press("English")
    }

    private static func epub(_ words: String) throws -> Data {
        let archive = try Archive(data: BookShelf.makeEPUB(), accessMode: .update)
        let path = "c.xhtml"
        try archive.remove(#require(archive[path]))
        let page = Data("<html><body><p>\(words)</p></body></html>".utf8)
        try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(page.count)) { position, size in
            page.subdata(in: Int(position)..<Int(position) + size)
        }
        return try #require(archive.data)
    }
}
#endif
