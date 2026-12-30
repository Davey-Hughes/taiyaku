#if canImport(UIKit)
import CoreModels
import Testing
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

@MainActor
@Suite("Menu of a held link in a /book book")
struct BookLinkMenuTests {
    /// Without a menu of the reader's own WebKit loads the page to show it as a preview.
    @Test("A link to the web gets the reader's own menu", arguments: ["https://books.example/page", "HTTP://books.example"])
    func webLink(address: String) throws {
        let url = try #require(URL(string: address))
        #expect(TaiyakuBookReaderViewController.menuWithoutPreview(forLink: url) != nil)
    }

    @Test("The reader's web view asks the reader for the menu")
    func webViewAsksTheReader() throws {
        let edition = TaiyakuBookEdition(
            label: "en", language: "en", blocks: [TaiyakuBookBlock(text: "Text.", heading: false)], documentStarts: [0]
        )
        let reader = TaiyakuBookReaderViewController(
            volumeID: "v1",
            book: TaiyakuBookDocument(title: "Book", hub: "en", editions: ["en": edition], alignments: []),
            editions: [
                Edition(
                    id: "v1:en", key: "en", label: "en", pageCount: 1, isDefault: true, mediaKind: .epub,
                    downloadState: .remote, volumeID: "v1"
                ),
            ],
            activeEditionKey: "en",
            companionEditionKey: nil,
            isOffline: false,
            initialLocator: nil,
            preferences: BookReaderPreferences(),
            imageLoader: { _, _, _ in nil }
        )
        reader.loadViewIfNeeded()
        let webView = try #require(reader.view.subviews.compactMap { $0 as? WKWebView }.first)
        #expect(webView.uiDelegate === reader)
        reader.cleanup()
    }

    @Test("Anything else keeps WebKit's menu", arguments: [nil, "\(TaiyakuBookHTMLGenerator.scheme)://book/#b3", "mailto:reader@books.example"])
    func noWebLink(address: String?) {
        #expect(TaiyakuBookReaderViewController.menuWithoutPreview(forLink: address.flatMap(URL.init(string:))) == nil)
    }
}
#endif
