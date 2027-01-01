#if canImport(UIKit)
import CoreModels
import SwiftUI
import Testing
import TestSupport
import UIKit
import WebKit
@testable import AppUI
@testable import ReaderEngine

/// The app's root view in a window, with the reader over it, opened as the app opens it.
///
/// During a change of volume two readers are up. `comic` gives the one that takes input, and waits while none does.
/// Close it when the test ends, also when it fails.
@MainActor
final class ReaderScreen {
    let environment: AppEnvironment
    let screen: HostedScreen

    init(environment: AppEnvironment) {
        self.environment = environment
        screen = HostedScreen(RootNavigationView(environment: environment))
    }

    func close() {
        screen.close()
    }

    /// Returns once the reader covers the screen, which can be before it has a page to show, and also when all it has to
    /// show is that the volume cannot be opened. `page` counts from 0.
    func open(
        _ volume: Volume, editionKey: String? = nil, page: Int? = nil, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let root = screen.front
        environment.openReader(volume: volume, editionKey: editionKey, page: page)
        try await wait(orFail: "The reader does not open", sourceLocation: sourceLocation) {
            screen.front !== root && screen.alert == nil
        }
    }

    /// The comic that takes input, once there is one. Right after a press that starts a change of volume it can still be
    /// the comic that is left: wait first for something that only the next one shows.
    func comic(sourceLocation: SourceLocation = #_sourceLocation) async throws -> MangaReaderViewController {
        try await wait(orFail: "No comic takes input", sourceLocation: sourceLocation) { comicInFront != nil }
        return try #require(comicInFront, sourceLocation: sourceLocation)
    }

    /// The comic that takes input, if there is one now.
    var comicInFront: MangaReaderViewController? {
        readers(MangaReaderViewController.self).first { $0.isActiveSession }
    }

    /// The reader of a book that is not a comic, if one is in front: `TaiyakuBookReaderViewController` for the text that a
    /// server has, `BookReaderViewController` for an EPUB.
    var bookInFront: UIViewController? {
        readers(TaiyakuBookReaderViewController.self).first ?? readers(BookReaderViewController.self).first
    }

    /// Expects the comic in front to come to show this place, painted, such as "English, page 2 of 3".
    func expectComic(_ place: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await comes { self.comicPlace == place }
        #expect(comicPlace == place, sourceLocation: sourceLocation)
    }

    /// Expects a book to come to show these words, after "Text: " in the reader of a server's text and after "EPUB: " in
    /// that of an EPUB.
    func expectBook(_ words: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        _ = await comes { await self.bookWords() == words }
        let shown = await bookWords()
        #expect(shown == words, sourceLocation: sourceLocation)
    }

    private var comicPlace: String {
        guard let comic = comicInFront else { return "no comic that takes input" }
        let snapshot = comic.currentSnapshot
        let place = "\(snapshot.editionLabel), page \(snapshot.currentPageIndex + 1) of \(snapshot.totalPages)"
        return comic.hasPainted(editionKey: snapshot.editionKey, page: snapshot.currentPageIndex) ? place : "\(place), not painted"
    }

    private func bookWords() async -> String {
        func pages(in view: UIView) -> [WKWebView] {
            guard !view.isHidden, view.alpha > 0 else { return [] }
            return (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(pages)
        }
        guard let book = bookInFront else { return "no book" }
        let kind = book is BookReaderViewController ? "EPUB" : "Text"
        guard let page = pages(in: book.view).first else { return "\(kind) without a page" }
        do {
            let words = try await page.evaluateJavaScript("document.body.innerText") as? String
            return "\(kind): \((words ?? "").trimmingCharacters(in: .whitespacesAndNewlines))"
        } catch {
            return "\(kind) whose words cannot be read: \(error)"
        }
    }

    private func readers<Reader: UIViewController>(_ kind: Reader.Type) -> [Reader] {
        func readers(in controller: UIViewController) -> [Reader] {
            if let reader = controller as? Reader { return [reader] }
            return controller.children.flatMap(readers)
        }
        return readers(in: screen.front).filter { $0.viewIfLoaded?.window != nil }
    }

    /// Fails with what is on the screen when the condition does not hold within ten seconds.
    private func wait(orFail failure: String, sourceLocation: SourceLocation, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            try #require(
                ContinuousClock.now < deadline, "\(failure). On the screen: \(screen.labels())", sourceLocation: sourceLocation
            )
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Answers for the pictures of pages, which neither `CatalogServer` nor `ProgressServerStub` has. It has to come first
/// among the protocols of a session.
final class PagesOfPictures: URLProtocol, @unchecked Sendable {
    static let page: Data = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 20, height: 30), format: format).pngData { context in
            UIColor.gray.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 30))
        }
    }()

    override class func canInit(with request: URLRequest) -> Bool { request.url?.path.contains("/pages/") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let headers = ["Content-Type": "image/png"]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.page)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
