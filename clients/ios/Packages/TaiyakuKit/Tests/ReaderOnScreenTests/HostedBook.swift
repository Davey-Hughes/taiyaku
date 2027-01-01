#if canImport(UIKit)
import CoreModels
import SwiftUI
import Testing
import TestSupport
import UIKit
import WebKit
@testable import ReaderEngine
@testable import TaiyakuAPI

/// An ebook reader in a window, at the size of an iPhone, with what it tells the app.
///
/// The words on the page and in a note are read from their web views, and all else from `screen`. Close it when the test
/// ends, also when it fails.
@MainActor
final class HostedBook {
    enum Reader: CaseIterable, CustomTestStringConvertible, Sendable {
        case book, epub
        var testDescription: String { self == .book ? "/book reader" : "EPUB reader" }
    }

    enum Side: CaseIterable, Sendable {
        case previous, next
    }

    /// What the reader has told the app.
    final class Reports {
        var isReady = false
        var preferences: [BookReaderPreferences] = []
        /// The places that the reader has reported for the app to save.
        var places: [BookLocator] = []
        var chosenEditions: [String] = []
        /// The volumes beside this one that the reader has asked for.
        var askedForVolumes: [Side] = []
        var closings = 0

        func note(_ progress: ReadingProgress) {
            if let place = progress.bookLocator { places.append(place) }
        }
    }

    static let editions = [("en", "English"), ("ja", "Japanese")].map { key, label in
        Edition(
            id: "v1:\(key)", key: key, label: label, pageCount: 20, isDefault: key == "en", mediaKind: .epub,
            downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10), volumeID: "v1"
        )
    }

    /// The volumes before and after this one, as the app names them to the reader.
    private static let volumesBeside: [Side: NextVolumeHint] = [
        .previous: NextVolumeHint(
            volumeID: "v0", currentShortLabel: "Vol. 2", nextShortLabel: "Vol. 1", nextVolumeTitle: "The Calm"
        ),
        .next: NextVolumeHint(
            volumeID: "v2", currentShortLabel: "Vol. 2", nextShortLabel: "Vol. 3", nextVolumeTitle: "The Thaw"
        ),
    ]

    let screen: HostedScreen
    let reports: Reports
    private let root: UIViewController
    private let removeFiles: () -> Void

    /// The reader of a server's text, open at the start of the English edition unless `locator` says otherwise.
    static func open(
        blocks: [TaiyakuBookBlock],
        at locator: BookLocator? = nil,
        preferences: BookReaderPreferences = BookReaderPreferences(pageTransition: .instant),
        size: CGSize = CGSize(width: 402, height: 874),
        imageLoader: @escaping TaiyakuBookImageLoader = { _, _, _ in nil }
    ) async throws -> HostedBook {
        let edition = TaiyakuBookEdition(label: "English", language: "en", blocks: blocks, documentStarts: [0])
        let reports = Reports()
        return try await HostedBook(
            TaiyakuBookReaderView(
                volume: volume,
                book: TaiyakuBookDocument(title: "Moon Harbour", hub: "en", editions: ["en": edition], alignments: []),
                editions: [editions[0]],
                activeEditionKey: "en",
                initialLocator: locator,
                initialPreferences: preferences,
                nextVolumeHint: volumesBeside[.next],
                previousVolumeHint: volumesBeside[.previous],
                imageLoader: imageLoader,
                onProgressChange: { progress, _ in reports.note(progress) },
                onPreferencesChange: { reports.preferences.append($0) },
                onAdvanceToNextVolume: { reports.askedForVolumes.append(.next) },
                onRetreatToPreviousVolume: { reports.askedForVolumes.append(.previous) },
                onFirstContentReady: { reports.isReady = true },
                onDismiss: { reports.closings += 1 }
            ),
            reports: reports, size: size, removeFiles: {}
        )
    }

    /// Either reader with a book of two chapters, "The Harbour" and "The Storm", each some pages long, open on its first
    /// page or its last.
    static func open(
        _ reader: Reader,
        atEnd: Bool = false,
        preferences: BookReaderPreferences = BookReaderPreferences(pageTransition: .instant),
        size: CGSize = CGSize(width: 402, height: 874)
    ) async throws -> HostedBook {
        guard reader == .epub else {
            let blocks = ["The Harbour", "The Storm"].flatMap { chapter in
                [TaiyakuBookBlock(text: chapter, heading: true, sentences: [[0, chapter.utf16.count]])]
                    + (1...12).map { prose("\(chapter), paragraph \($0).") }
            }
            let end = BookLocator(
                chapterIndex: 1, chapterProgress: 1, bookProgress: 1,
                blockIndex: blocks.count - 1, charOffsetInBlock: blocks[blocks.count - 1].text.utf16.count - 1
            )
            return try await open(blocks: blocks, at: atEnd ? end : nil, preferences: preferences, size: size)
        }
        let archive = try ReaderOnScreenTests.ReaderTurnReportTests.archive(
            title: "Moon Harbour", contents: [1: "The Harbour", 2: "The Storm"], language: "en",
            // Without this the book ends, at the size of an iPhone, on a page without words. A page is known by its words.
            endings: [2: "The boats are home."]
        )
        let reports = Reports()
        return try await HostedBook(
            BookReaderView(
                volume: volume,
                archive: archive,
                editions: editions,
                activeEditionKey: "en",
                initialLocator: atEnd ? BookLocator(chapterIndex: 1, chapterProgress: 1, bookProgress: 1) : nil,
                initialPreferences: preferences,
                nextVolumeHint: volumesBeside[.next],
                previousVolumeHint: volumesBeside[.previous],
                onProgressChange: { progress, _ in reports.note(progress) },
                onPreferencesChange: { reports.preferences.append($0) },
                onSelectEdition: { reports.chosenEditions.append($0.key) },
                onAdvanceToNextVolume: { reports.askedForVolumes.append(.next) },
                onRetreatToPreviousVolume: { reports.askedForVolumes.append(.previous) },
                onFirstContentReady: { reports.isReady = true },
                onDismiss: { reports.closings += 1 }
            ),
            reports: reports, size: size,
            removeFiles: { try? FileManager.default.removeItem(at: archive.fileURL.deletingLastPathComponent()) }
        )
    }

    /// A paragraph that fills a good part of a page.
    static func prose(_ opening: String) -> TaiyakuBookBlock {
        let text = opening + String(repeating: " The boats came in before the wind did.", count: 12)
        return TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
    }

    private static let volume = Volume(
        id: "v1", sourceID: "s1", seriesID: "ser1", title: "Moon Harbour", mediaKind: .epub, editions: editions
    )

    private init(
        _ view: some View, reports: Reports, size: CGSize, removeFiles: @escaping () -> Void
    ) async throws {
        self.reports = reports
        self.removeFiles = removeFiles
        screen = HostedScreen(view, size: size)
        root = screen.front
        let isOpen = await comes { reports.isReady && self.controller != nil }
        if !isOpen { close() }
        try #require(isOpen, "The book does not open")
    }

    func close() {
        text?.cleanup()
        epub?.cleanup()
        screen.close()
        removeFiles()
    }

    /// The controller in the reader of a server's text, and that in the reader of an EPUB.
    var text: TaiyakuBookReaderViewController? { controller as? TaiyakuBookReaderViewController }
    var epub: BookReaderViewController? { controller as? BookReaderViewController }

    /// Whether the reader is in front, with no sheet or picture over it.
    var isInFront: Bool { screen.front === root }

    /// Brings up the reader's menu, as a tap in the middle of the page does, unless it is there.
    func showMenu() async throws {
        if !screen.labels().contains("Close Reader") {
            text?.onToggleHUD?()
            epub?.onToggleHUD?()
        }
        try await screen.waitFor("Close Reader")
    }

    /// Goes on by a page, and gives the place that is then on the screen.
    func turnPage() async -> String {
        let start = await restingPlace()
        turn(to: .next)
        let place = await restingPlace { $0 != start }
        #expect(place != start, "The page does not turn")
        return place
    }

    /// Asks for the page beside this one, and does not wait for it.
    func turn(to side: Side) {
        switch side {
        case .previous:
            text?.turnToPreviousPage()
            epub?.turnToPreviousPage()
        case .next:
            text?.turnToNextPage()
            epub?.turnToNextPage()
        }
    }

    /// Where the book stands: the opening words of each paragraph on the page, and before them the chapter of an EPUB, whose
    /// chapters have the same lines.
    func place() async -> String {
        // The web views before the last hold chapters loaded ahead.
        guard let page = webViews(in: root.view).last(where: \.isUserInteractionEnabled) else { return "no page" }
        let paragraphs = await answer(of: page, to: """
        Array.from(document.querySelectorAll('h1, h2, p')).filter(function(element) {
          var box = element.getBoundingClientRect();
          return box.right > 1 && box.bottom > 1 && box.left < innerWidth - 1 && box.top < innerHeight - 1;
        }).map(function(element) { return element.innerText.slice(0, 30); }).join(' | ')
        """)
        return epub.map { "\($0.currentSnapshot.chapterIndex + 1): \(paragraphs)" } ?? paragraphs
    }

    /// The place where the book has come to rest, once it is one that is `wanted`, or else where it rests after ten seconds.
    /// Right after a jump the place that was left can be read once more, since the page's own process and the scroll view
    /// tell each other late where they are. O1001, a page turn that is lost right after a jump, fits that.
    func restingPlace(where wanted: (String) -> Bool = { _ in true }) async -> String {
        var last = await place()
        var since = ContinuousClock.now
        let deadline = since + .seconds(10)
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
            let now = await place()
            if now != last { (last, since) = (now, .now) }
            if wanted(now), ContinuousClock.now - since >= .milliseconds(300) { break }
        }
        return last
    }

    /// The font and the size of the paragraphs in the book, such as "Georgia, 18px".
    func type() async -> String {
        guard let page = webViews(in: root.view).last(where: \.isUserInteractionEnabled) else { return "no page" }
        return await answer(of: page, to: """
        (function() {
          var style = getComputedStyle(document.querySelector('p'));
          return style.fontFamily.split(',')[0].replace(/["']/g, '') + ', ' + style.fontSize;
        })()
        """)
    }

    /// The words of the note in the sheet in front.
    func note() async -> String {
        guard !isInFront, let note = webViews(in: screen.front.view).first else { return "no note" }
        return await answer(of: note, to: "document.body.innerText.trim()")
    }

    /// Follows the first link in the note.
    func followLinkInNote() async throws {
        let note = try #require(webViews(in: screen.front.view).first)
        _ = try await note.evaluateJavaScript("document.querySelector('a[data-link]').click()")
    }

    private var controller: UIViewController? {
        func reader(in controller: UIViewController) -> UIViewController? {
            if controller is TaiyakuBookReaderViewController || controller is BookReaderViewController { return controller }
            return controller.children.lazy.compactMap(reader).first
        }
        return reader(in: root)
    }

    private func webViews(in view: UIView) -> [WKWebView] {
        (view as? WKWebView).map { [$0] } ?? view.subviews.flatMap(webViews)
    }

    private func answer(of page: WKWebView, to script: String) async -> String {
        do {
            return try await page.evaluateJavaScript(script) as? String ?? "no words"
        } catch {
            return "words that cannot be read: \(error)"
        }
    }
}
#endif
