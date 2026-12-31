#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import SwiftUI
import Testing
import UIKit
import WebKit
import ZIPFoundation
@testable import ReaderEngine

/// Tests that lay out whole readers. That holds up the main actor, so they have a target of their own, away
/// from tests that time what happens on it, and run one after another.
@Suite(.serialized)
enum ReaderOnScreenTests {
    /// The safe area that a window with this frame gives what it shows. On an iPhone every window has the screen's,
    /// wherever it stands.
    @MainActor
    static func safeArea(ofWindowWith frame: CGRect) -> UIEdgeInsets {
        let window = UIWindow(frame: frame)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        return window.safeAreaInsets
    }
}

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct ReaderTurnReportTests {
        private struct Report {
            let progress: ReadingProgress
            let began: TimeInterval
        }

        private struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            let data: Data
            let size: (width: Int, height: Int)?
            func pageData(at index: Int) async throws -> Data { data }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { size }
        }

        private var now: TimeInterval {
            ProcessInfo.processInfo.systemUptime
        }

        private func page(_ width: Int, _ height: Int) -> Data {
            let size = CGSize(width: width, height: height)
            return UIGraphicsImageRenderer(size: size).pngData { context in
                UIColor.white.setFill()
                context.fill(CGRect(origin: .zero, size: size))
            }
        }

        private func show(_ controller: UIViewController) -> UIWindow {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 600))
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.view.layoutIfNeeded()
            return window
        }

        private func wait(
            sourceLocation: SourceLocation = #_sourceLocation,
            for condition: () -> Bool
        ) async throws {
            for _ in 0..<1_500 where !condition() {
                try await Task.sleep(for: .milliseconds(20))
            }
            try #require(condition(), sourceLocation: sourceLocation)
        }

        // MARK: - Comics

        private func strip(_ editions: [Edition], editionMapper: EditionPageMapper? = nil) -> MangaReaderViewController {
            let tall = page(20, 60)
            return MangaReaderViewController(
                volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Strip", editions: editions),
                editions: editions,
                initialEditionKey: editions[0].key,
                initialPage: 5,
                preferences: ReaderPreferences(readingDirection: .ltr, layoutMode: .vertical),
                providerFactory: { StubProvider(pageCount: $0.pageCount, data: tall, size: (20, 60)) },
                editionMapper: editionMapper
            )
        }

        private func edition(_ key: String, pageCount: Int = 40) -> Edition {
            Edition(id: "v1:\(key)", key: key, label: key, pageCount: pageCount, isDefault: key == "raw", volumeID: "v1")
        }

        @Test func longStripReportsEveryPageWithTheStartOfItsScroll() async throws {
            let controller = strip([edition("raw")])
            var reports: [Report] = []
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            let window = show(controller)
            defer { window.isHidden = true }
            let strip = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
            try await Task.sleep(for: .milliseconds(300))
            reports = []

            let first = now
            controller.scrollViewWillBeginDragging(strip)
            let afterFirst = now
            for _ in 0..<6 {
                strip.contentOffset.y += 500
                try await Task.sleep(for: .milliseconds(30))
            }
            // The finger lifts and the strip runs on.
            controller.scrollViewDidEndDragging(strip, willDecelerate: true)
            for _ in 0..<6 {
                strip.contentOffset.y += 500
                try await Task.sleep(for: .milliseconds(30))
            }
            controller.scrollViewDidEndDecelerating(strip)
            #expect(reports.count >= 2)
            #expect(reports.allSatisfy { $0.began >= first && $0.began <= afterFirst })

            reports = []
            controller.scrollViewWillBeginDragging(strip)
            strip.contentOffset.y += 1500
            #expect(!reports.isEmpty)
            #expect(reports.allSatisfy { $0.began > afterFirst })

            // VoiceOver scrolls without a drag.
            try await Task.sleep(for: .milliseconds(600))
            reports = []
            let beforeUndriven = now
            for _ in 0..<6 {
                strip.contentOffset.y -= 500
            }
            #expect(!reports.isEmpty)
            #expect(reports.allSatisfy { $0.began >= beforeUndriven })
        }

        @Test func stepsAndControlsReportTheGestureThatMadeThem() async throws {
            let controller = strip([edition("raw")])
            var reports: [Report] = []
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            let window = show(controller)
            defer { window.isHidden = true }
            try await Task.sleep(for: .milliseconds(300))
            reports = []

            let beforeKey = now
            let nextPage = NSSelectorFromString("handleNextPageKey")
            controller.perform(nextPage)
            let afterKey = now
            // The strip is still moving when the held key repeats. Each of its pages takes three steps.
            for _ in 0..<5 {
                controller.perform(nextPage)
            }
            try await Task.sleep(for: .milliseconds(400))
            #expect(reports.count >= 2)
            #expect(reports.allSatisfy { $0.began >= beforeKey && $0.began <= afterKey })

            reports = []
            controller.beginTurn(at: 5)
            controller.jumpToPage(20)
            #expect(reports.map(\.progress.pageIndex) == [20])
            #expect(reports.map(\.began) == [5])
        }

        @Test func editionSwapReportsOnlyThePageItLandsOn() async throws {
            // The offset of page 30 is past the end of the shorter edition, so laying it out scrolls.
            let controller = strip([edition("raw"), edition("en", pageCount: 10)], editionMapper: { _, _, _ in 3 })
            var reports: [Report] = []
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            let window = show(controller)
            defer { window.isHidden = true }
            controller.beginTurn()
            controller.jumpToPage(30)
            try await Task.sleep(for: .milliseconds(300))
            reports = []

            controller.switchEdition(to: "en")
            try await wait { !reports.isEmpty }
            try await Task.sleep(for: .milliseconds(300))
            #expect(reports.map(\.progress.editionKey) == ["en"])
            #expect(reports.map(\.progress.pageIndex) == [3])
        }

        /// A strip of pages taller than they were taken to be, which are laid out again once they have loaded.
        private func unmeasuredStrip() -> @MainActor (Edition) -> (any PageProvider)? {
            let tall = page(20, 60)
            return { StubProvider(pageCount: $0.pageCount, data: tall, size: nil) }
        }

        @Test func stripHasNotBeenScrolledUntilSomeoneScrollsIt() async throws {
            let editions = [edition("raw")]
            let controller = MangaReaderViewController(
                volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Strip", editions: editions),
                editions: editions,
                initialEditionKey: "raw",
                initialPage: 5,
                preferences: ReaderPreferences(readingDirection: .ltr, layoutMode: .vertical),
                providerFactory: unmeasuredStrip()
            )
            var reports: [Report] = []
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            let window = show(controller)
            defer { window.isHidden = true }
            let strip = try #require(controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
            let estimatedHeight = strip.contentSize.height
            try await wait { strip.contentSize.height > estimatedHeight }
            try await Task.sleep(for: .milliseconds(700))
            #expect(!controller.hasBeenScrolled)

            // The device is turned on its side, and the server's position is gone to. The last jump is between
            // pages that have loaded, so that the strip moves without changing its length.
            window.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            controller.view.layoutIfNeeded()
            for page in [20, 21, 20, 21] {
                try await Task.sleep(for: .milliseconds(700))
                controller.applyReconciledPosition(editionKey: "raw", pageIndex: page)
            }
            try await Task.sleep(for: .milliseconds(700))
            #expect(!controller.hasBeenScrolled)

            reports = []
            controller.scrollViewWillBeginDragging(strip)
            #expect(controller.hasBeenScrolled)
            #expect(reports.isEmpty)
        }

        @Test func probeSeesAScrollInsideThePage() async throws {
            let editions = [edition("raw")]
            let probe = ReaderPositionProbe()
            let hosting = UIHostingController(rootView: MangaReaderView(
                volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Strip", editions: editions),
                editions: editions,
                initialPage: 5,
                initialPreferences: ReaderPreferences(readingDirection: .ltr, layoutMode: .vertical),
                positionProbe: probe,
                providerFactory: unmeasuredStrip(),
                pageMeasurer: nil
            ))
            let window = show(hosting)
            defer { window.isHidden = true }
            #expect(!probe.hasBeenScrolled)

            func controller(in parent: UIViewController) -> MangaReaderViewController? {
                for child in parent.children {
                    if let match = child as? MangaReaderViewController ?? controller(in: child) {
                        return match
                    }
                }
                return nil
            }
            let reader = try #require(controller(in: hosting))
            let strip = try #require(reader.view.subviews.first { $0 is UICollectionView } as? UICollectionView)
            reader.scrollViewWillBeginDragging(strip)
            #expect(probe.hasBeenScrolled)
        }

        // MARK: - Books

        /// A book of long chapters, two unless asked for more.
        ///
        /// - Parameters:
        ///   - contents: Names chapters, by their number from 1, in a table of contents. Without one the reader numbers
        ///     them.
        ///   - endings: What the last paragraph of a chapter says.
        static func archive(
            title: String = "Book",
            contents: [Int: String] = [:],
            language: String? = nil,
            lineCount: Int = 150,
            endings: [Int: String] = [:],
            chapterCount: Int = 2,
            sentencesPerLine: Int = 1
        ) throws -> EPUBArchive {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("taiyaku-turn-epub-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("test.epub")
            let paragraphs = (1...lineCount).map { line in
                let sentences = Array(repeating: "Line \(line) of a chapter long enough to scroll.", count: sentencesPerLine)
                return "<p>\(sentences.joined(separator: " "))</p>"
            }.joined()
            func chapter(_ number: Int) -> (String, Data) {
                let ending = endings[number].map { "<p>\($0)</p>" } ?? ""
                return ("OEBPS/ch\(number).xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml"><body><h1>Chapter \(number)</h1>\(paragraphs)\(ending)</body></html>
                """.utf8))
            }
            let links = contents.sorted { $0.key < $1.key }
                .map { "<li><a href=\"ch\($0.key).xhtml\">\($0.value)</a></li>" }.joined()
            let nav = ("OEBPS/nav.xhtml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
              <body><nav epub:type="toc"><ol>\(links)</ol></nav></body>
            </html>
            """.utf8))
            let navItem = contents.isEmpty
                ? ""
                : #"<item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>"#
            let numbers = 1...chapterCount
            let manifest = numbers
                .map { "<item id=\"ch\($0)\" href=\"ch\($0).xhtml\" media-type=\"application/xhtml+xml\"/>" }.joined()
            let spine = numbers.map { "<itemref idref=\"ch\($0)\"/>" }.joined()
            let entries: [(String, Data)] = [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>\(title)</dc:title><dc:identifier id="uid">urn:uuid:turn-test</dc:identifier>
                    \(language.map { "<dc:language>\($0)</dc:language>" } ?? "")
                  </metadata>
                  <manifest>
                    \(manifest)
                    \(navItem)
                  </manifest>
                  <spine>\(spine)</spine>
                </package>
                """.utf8)),
            ] + numbers.map(chapter) + (contents.isEmpty ? [] : [nav])
            let zip = try Archive(url: url, accessMode: .create)
            for (path, data) in entries {
                try zip.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                    data.subdata(in: Int(position)..<Int(position) + size)
                }
            }
            return try EPUBArchive(fileURL: url)
        }

        private func book(_ preferences: BookReaderPreferences) throws -> BookReaderViewController {
            let edition = Edition(
                id: "book-1:epub", key: "epub", label: "EPUB", pageCount: 500, isDefault: true, mediaKind: .epub,
                volumeID: "book-1"
            )
            return BookReaderViewController(
                volume: Volume(
                    id: "book-1", sourceID: "s1", seriesID: "ser1", title: "Book", mediaKind: .epub, editions: [edition]
                ),
                archive: try Self.archive(),
                editions: [edition],
                activeEditionKey: "epub",
                initialLocator: nil,
                preferences: preferences
            )
        }

        @Test func scrolledBookReportsTheStartOfTheScrollWhenItEnds() async throws {
            let controller = try book(BookReaderPreferences(pageTransition: .slide, layoutMode: .scroll))
            var reports: [Report] = []
            var isReady = false
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            let scrollView = try #require(controller.view.subviews.compactMap { $0 as? WKWebView }.first).scrollView
            try await wait { scrollView.contentSize.height > 2 * scrollView.bounds.height }

            let first = now
            controller.scrollViewWillBeginDragging(scrollView)
            let afterFirst = now
            scrollView.contentOffset.y = 300
            controller.scrollViewDidEndDragging(scrollView, willDecelerate: true)
            #expect(reports.isEmpty)
            try await Task.sleep(for: .milliseconds(100))
            scrollView.contentOffset.y = 500
            controller.scrollViewDidEndDecelerating(scrollView)
            #expect(reports.count == 1)
            #expect(reports.allSatisfy { $0.began >= first && $0.began <= afterFirst })

            // An animated step is reported when it ends.
            try await Task.sleep(for: .milliseconds(600))
            reports = []
            let beforeKey = now
            controller.perform(NSSelectorFromString("handleNextPageKey"))
            let afterKey = now
            #expect(reports.isEmpty)
            scrollView.contentOffset.y = 1_000
            controller.scrollViewDidEndScrollingAnimation(scrollView)
            #expect(reports.count == 1)
            #expect(reports.allSatisfy { $0.began >= beforeKey && $0.began <= afterKey })

            // The scrubber is let go long after it was taken hold of.
            reports = []
            controller.beginTurn(at: 5)
            controller.scrubToBookProgress(0.1)
            #expect(reports.map(\.began) == [5])
        }

        @Test func editionChangeReportsOnlyThePlaceItLandsOn() async throws {
            let controller = try book(BookReaderPreferences(pageTransition: .instant, layoutMode: .paged))
            var reports: [Report] = []
            var isReady = false
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            try await wait { controller.currentSnapshot.pagesInChapter > 3 }
            controller.turnToNextPage()
            reports = []

            controller.switchArchive(try Self.archive(), editionKey: "other", editions: [])
            try await wait { !reports.isEmpty }
            try await Task.sleep(for: .milliseconds(300))
            #expect(reports.map(\.progress.editionKey) == ["other"])
        }

        @Test func goingBackAfterAcceptingIsReported() async throws {
            let controller = try book(BookReaderPreferences(pageTransition: .instant, layoutMode: .paged))
            var reports: [Report] = []
            var isReady = false
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            try await wait { controller.currentSnapshot.pagesInChapter > 3 }

            controller.turnToNextPage()
            #expect(reports.count == 1)
            let left = try #require(reports.first?.progress.bookLocator)

            // To the next chapter, and to another page of the same one.
            for accepted in [0.9, 0.4] {
                reports = []
                controller.applyReconciledPosition(bookProgress: accepted)
                try await wait {
                    controller.isShowing(editionKey: "epub", bookProgress: accepted)
                }
                try await Task.sleep(for: .milliseconds(200))
                #expect(reports.isEmpty)

                controller.scrubToBookProgress(left.bookProgress)
                try await wait { controller.isShowing(editionKey: "epub", bookProgress: left.bookProgress) }
                try await Task.sleep(for: .milliseconds(200))
                #expect(reports.map(\.progress.bookLocator?.chapterIndex) == [left.chapterIndex])
                #expect(reports.first?.progress.bookLocator?.chapterProgress == left.chapterProgress)
            }
        }

        @Test func scrollToTopUpdatesSnapshotAndReportsProgress() async throws {
            let controller = try book(BookReaderPreferences(pageTransition: .slide, layoutMode: .scroll))
            var reports: [Report] = []
            var snapshots: [BookReaderSnapshot] = []
            var isReady = false
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            controller.onStateChange = { snapshots.append($0) }
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            let scrollView = try #require(controller.view.subviews.compactMap { $0 as? WKWebView }.first).scrollView
            try await wait { scrollView.contentSize.height > 2 * scrollView.bounds.height }

            // Scroll well into the chapter and settle so HUD and progress move off the top.
            controller.scrollViewWillBeginDragging(scrollView)
            scrollView.contentOffset.y = 600
            controller.scrollViewDidEndDragging(scrollView, willDecelerate: false)
            #expect(controller.currentSnapshot.chapterProgress > 0)
            #expect(reports.count == 1)

            // Status-bar tap scrolls back to y == 0 and triggers scrollViewDidScrollToTop.
            reports = []
            snapshots = []
            scrollView.contentOffset.y = 0
            controller.scrollViewDidScrollToTop(scrollView)

            #expect(controller.currentSnapshot.chapterProgress == 0)
            #expect(snapshots.last?.chapterProgress == 0)
            #expect(reports.count == 1)
            #expect(reports.first?.progress.bookLocator?.chapterProgress == 0)
        }

        @Test func rapidResizeDebouncesLiveStyleUpdatesIntoSingleReflow() async throws {
            let controller = try book(BookReaderPreferences(pageTransition: .instant, layoutMode: .paged))
            var isReady = false
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            let initialUpdateCount = controller.liveStyleUpdateCount

            // Drive several rapid resize frames inside the debounce window.
            for width in [420.0, 460.0, 500.0, 540.0, 600.0] {
                window.frame = CGRect(x: 0, y: 0, width: width, height: 480)
                window.layoutIfNeeded()
                controller.view.layoutIfNeeded()
            }
            #expect(controller.liveStyleUpdateCount == initialUpdateCount)

            try await wait { controller.liveStyleUpdateCount == initialUpdateCount + 1 }
            try await Task.sleep(for: .milliseconds(150))
            #expect(controller.liveStyleUpdateCount == initialUpdateCount + 1)
        }

        @Test func singleFileOver200PageChapterEmitsEveryFinalTurn() async throws {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("taiyaku-long-epub-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            let url = directory.appendingPathComponent("long.epub")
            // Enough paragraphs to exceed 200 pages in a single spine document at 400x600.
            let paragraphs = (1...2_400).map {
                "<p>Paragraph \($0) of a very long single-file chapter with enough words to paginate past two hundred pages on a standard phone viewport.</p>"
            }.joined()
            let archive = try Archive(url: url, accessMode: .create)
            let entries: [(String, Data)] = [
                ("META-INF/container.xml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
                  <rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles>
                </container>
                """.utf8)),
                ("OEBPS/content.opf", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
                  <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                    <dc:title>Long Single File</dc:title>
                    <dc:language>en</dc:language>
                    <dc:identifier id="uid">urn:uuid:long-single-file</dc:identifier>
                  </metadata>
                  <manifest>
                    <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
                  </manifest>
                  <spine><itemref idref="ch1"/></spine>
                </package>
                """.utf8)),
                ("OEBPS/ch1.xhtml", Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <html xmlns="http://www.w3.org/1999/xhtml"><body>\(paragraphs)</body></html>
                """.utf8)),
            ]
            for (path, data) in entries {
                try archive.addEntry(
                    with: path,
                    type: .file,
                    uncompressedSize: Int64(data.count),
                    provider: { position, size in
                        let start = Int(position)
                        return data.subdata(in: start..<(start + size))
                    }
                )
            }
            let epub = try EPUBArchive(fileURL: url)
            let edition = Edition(
                id: "v1:epub",
                key: "epub",
                label: "EPUB",
                pageCount: 1000,
                isDefault: true,
                mediaKind: .epub,
                volumeID: "v1"
            )
            let controller = BookReaderViewController(
                volume: Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Long", mediaKind: .epub, editions: [edition]),
                archive: epub,
                editions: [edition],
                activeEditionKey: "epub",
                initialLocator: BookLocator(chapterIndex: 0, chapterProgress: 0.97, bookProgress: 0.97),
                preferences: BookReaderPreferences(pageTransition: .instant, layoutMode: .paged)
            )
            var reports: [Report] = []
            var isReady = false
            controller.onProgressChange = { reports.append(Report(progress: $0, began: $1)) }
            controller.onFirstContentReady = { isReady = true }
            let window = show(controller)
            defer {
                controller.cleanup()
                window.isHidden = true
            }
            try await wait { isReady }
            try await wait { controller.currentSnapshot.pagesInChapter > 200 }

            let totalPages = controller.currentSnapshot.pagesInChapter
            let startPage = totalPages - 3
            let startProgress = Double(startPage) / Double(totalPages - 1)
            controller.scrubToBookProgress(startProgress)
            try await wait { controller.currentSnapshot.pageInChapter == startPage }
            reports = []

            // Turn from N-3 -> N-2 (delta < 0.005, not yet completed) and N-2 -> N-1 (final page).
            controller.beginTurn()
            controller.turnToNextPage()
            #expect(controller.currentSnapshot.pageInChapter == totalPages - 2)
            #expect(reports.count == 1)
            #expect(reports.last?.progress.isCompleted == false)

            controller.beginTurn()
            controller.turnToNextPage()
            #expect(controller.currentSnapshot.pageInChapter == totalPages - 1)
            #expect(reports.count == 2)
            #expect(reports.last?.progress.isCompleted == true)
        }
    }
}
#endif
