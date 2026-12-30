#if canImport(UIKit)
import ArchiveReader
import CoreModels
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine
@testable import TaiyakuAPI

extension ReaderOnScreenTests {
    /// Lays the readers out on the smallest iPhone that runs iOS 17, at every text size.
    @Suite
    @MainActor
    struct ServerPositionOfferLayoutTests {
        private struct StubProvider: PageProvider, Sendable {
            let pageCount: Int
            func pageData(at index: Int) async throws -> Data { Data() }
            func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? { (20, 30) }
        }

        nonisolated private static let portrait = CGSize(width: 375, height: 667)
        nonisolated private static let landscape = CGSize(width: 667, height: 375)

        private static let textSizes: [UIContentSizeCategory] = [
            .extraSmall, .small, .medium, .large, .extraLarge, .extraExtraLarge, .extraExtraExtraLarge,
            .accessibilityMedium, .accessibilityLarge, .accessibilityExtraLarge, .accessibilityExtraExtraLarge,
            .accessibilityExtraExtraExtraLarge,
        ]

        private func offer(
            _ locator: BookLocator? = nil,
            pageIndex: Int = 1_149,
            isFinished: Bool,
            editionLabel: String? = nil
        ) -> ServerPositionOffer {
            ServerPositionOffer(
                position: ReadingProgress(
                    volumeID: "v1", editionKey: "raw", pageIndex: pageIndex, totalPages: 1_200, isCompleted: isFinished,
                    bookLocator: locator
                ),
                editionLabel: editionLabel,
                onAccept: {},
                onDismiss: {}
            )
        }

        private func editions(_ mediaKind: MediaKind) -> [Edition] {
            [("raw", "Japanese"), ("en", "English, Second Printing")].map { key, label in
                Edition(
                    id: "v1:\(key)", key: key, label: label, pageCount: 1_200, isDefault: key == "en",
                    mediaKind: mediaKind, volumeID: "v1"
                )
            }
        }

        private func controller<C: UIViewController>(_ type: C.Type, in parent: UIViewController) -> C? {
            for child in parent.children {
                if let match = child as? C ?? controller(type, in: child) {
                    return match
                }
            }
            return nil
        }

        /// Whether two frames are one surface's. A 3x screen can round the same surface a third of a point
        /// wider in one layout pass than in the next.
        private static func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
            [a.minX - b.minX, a.maxX - b.maxX, a.minY - b.minY, a.maxY - b.maxY].allSatisfy { abs($0) < 1 }
        }

        /// The surfaces of `new` that `old` has not got.
        private static func added(to old: [CGRect], in new: [CGRect]) -> [CGRect] {
            new.filter { surface in !old.contains { isSame($0, surface) } }
        }

        /// The rounded surfaces on screen: the buttons, the bars, the notice and the offer.
        private func surfaces(in view: UIView) -> [CGRect] {
            var found: [CGRect] = []
            func walk(_ layer: CALayer) {
                let frame = layer.convert(layer.bounds, to: view.layer)
                if layer.cornerRadius > 0, frame.width > 20, frame.height > 20,
                   !found.contains(where: { Self.isSame($0, frame) })
                {
                    found.append(frame)
                }
                layer.sublayers?.forEach(walk)
            }
            walk(view.layer)
            return found
        }

        /// Waits for the sizes the readers measure to come back round to their layout.
        private func settle(_ hosting: UIViewController) async throws {
            var last: [CGRect] = []
            var unchangedPasses = 0
            for _ in 0..<200 where unchangedPasses < 3 {
                let now = surfaces(in: hosting.view)
                unchangedPasses = now == last ? unchangedPasses + 1 : 0
                last = now
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                CATransaction.flush()
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        private func show(_ view: some View, size: CGSize) -> (UIWindow, UIViewController) {
            let hosting = UIHostingController(rootView: view)
            hosting.traitOverrides.horizontalSizeClass = .compact
            hosting.traitOverrides.verticalSizeClass = size.width > size.height ? .compact : .regular
            let window = UIWindow(frame: CGRect(origin: .zero, size: size))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            return (window, hosting)
        }

        @Observable
        final class Model {
            var offer: ServerPositionOffer?
        }

        private struct Host<Reader: View>: View {
            let model: Model
            let reader: (ServerPositionOffer?) -> Reader

            var body: some View {
                reader(model.offer)
                    .transaction {
                        $0.animation = nil
                        $0.disablesAnimations = true
                    }
            }
        }

        /// Finds the offer, and then a notice, as what each adds to the screen.
        private func checkEveryTextSize(
            _ hosting: UIViewController,
            model: Model,
            offer: ServerPositionOffer,
            toggleBars: () -> Void,
            showNotice: () -> Void,
            pill: () -> CGRect? = { nil }
        ) async throws {
            var withOffer: [String: [CGRect]] = [:]
            var offerFrames: [String: CGRect] = [:]
            var hadBars = false
            for (hasBars, showsNotice) in [(false, false), (true, false), (true, true), (false, true)] {
                if hasBars != hadBars {
                    if !showsNotice {
                        model.offer = nil
                        try await settle(hosting)
                    }
                    toggleBars()
                    try await settle(hosting)
                    hadBars = hasBars
                }
                for textSize in Self.textSizes {
                    let name = "\(textSize.rawValue), bars \(hasBars)"
                    hosting.traitOverrides.preferredContentSizeCategory = textSize
                    if showsNotice {
                        showNotice()
                        try await settle(hosting)
                        let added = Self.added(to: withOffer[name, default: []], in: surfaces(in: hosting.view))
                        let notice = try #require(added.first, "\(name)")
                        #expect(added.count == 1, "\(name): \(added)")
                        let offerFrame = try #require(offerFrames[name])
                        #expect(!notice.intersects(offerFrame), "\(name): notice \(notice) over \(offerFrame)")
                        continue
                    }

                    model.offer = nil
                    try await settle(hosting)
                    let before = surfaces(in: hosting.view)
                    model.offer = offer
                    try await settle(hosting)
                    let after = surfaces(in: hosting.view)
                    // The offer can move the edition pill, which it does not add.
                    let pill = pill()
                    let added = Self.added(to: before, in: after)
                        .filter { surface in pill.map { !Self.isSame($0, surface) } ?? true }
                    // In the top bar the offer also leaves the edition picker, to its right, another width.
                    let frame = try #require(added.min { $0.minX < $1.minX }, "\(name)")
                    withOffer[name] = after
                    offerFrames[name] = frame

                    #expect(hosting.view.bounds.contains(frame), "\(name): \(frame)")
                    for other in after where !Self.isSame(other, frame) {
                        #expect(!other.intersects(frame), "\(name): \(other) under \(frame)")
                    }
                    if hasBars, let pill {
                        // Beside the offer the pill would take the width that its text needs.
                        #expect(pill.minY >= frame.maxY || pill.maxY <= frame.minY, "\(name): \(pill) beside \(frame)")
                    }
                    // With all the height it wants, an offer this wide would be no taller, so no text is cut off.
                    let unconfined = ServerPositionOfferPill(offer: offer, isOverMedia: true)
                        .environment(\.dynamicTypeSize, try #require(DynamicTypeSize(textSize)))
                    let whole = UIHostingController(rootView: unconfined)
                        .sizeThatFits(in: CGSize(width: frame.width + 1, height: .infinity))
                    #expect(frame.height > whole.height - 1, "\(name): \(frame) for \(whole)")
                }
            }
        }

        @Test(arguments: [false, true])
        func volumeBannerStaysBelowTheOffer(hasBars: Bool) async throws {
            let offerHeight: CGFloat = 73
            let banner = VolumeBoundaryBannerOverlay(
                state: .startOfSeries(currentShortLabel: "Vol. 1"),
                anchor: VolumeBoundaryAnchor(normalizedX: 0.1, normalizedY: 0.02),
                showHUD: hasBars,
                topHUDHeight: 60,
                bottomHUDHeight: 200,
                bottomFloatMargin: 20,
                offerHeight: offerHeight,
                onConfirmTransition: {}
            )
            let (window, hosting) = show(banner, size: Self.portrait)
            defer { window.isHidden = true }
            try await settle(hosting)
            let frame = try #require(surfaces(in: hosting.view).first)
            let offerTop = hasBars ? 60 + ServerPositionOfferRoom.gap : 16
            #expect(frame.minY >= offerTop + offerHeight)
        }

        @Test(arguments: [portrait, landscape], [false, true])
        func offerIsClearOfTheComicsControls(size: CGSize, isFinished: Bool) async throws {
            let editions = editions(.comic)
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "A Long Title, Volume 12", editions: editions
            )
            let model = Model()
            let view = Host(model: model) { offer in
                MangaReaderView(
                    volume: volume,
                    editions: editions,
                    initialPage: 9,
                    serverPositionOffer: offer,
                    providerFactory: { _ in StubProvider(pageCount: 1_200) },
                    pageMeasurer: nil
                )
            }
            let (window, hosting) = show(view, size: size)
            defer { window.isHidden = true }
            try await settle(hosting)
            let reader = try #require(controller(MangaReaderViewController.self, in: hosting))
            try await checkEveryTextSize(
                hosting,
                model: model,
                offer: offer(isFinished: isFinished),
                toggleBars: { reader.onToggleHUD?() },
                showNotice: { reader.onNotice?("Could not load 'Japanese'. Check your connection.") }
            )
        }

        @Test(arguments: [portrait, landscape])
        func crossEditionOfferIsClearOfTheComicsControls(size: CGSize) async throws {
            let editions = editions(.comic)
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "A Long Title, Volume 12", editions: editions
            )
            let model = Model()
            let view = Host(model: model) { offer in
                MangaReaderView(
                    volume: volume,
                    editions: editions,
                    initialPage: 9,
                    serverPositionOffer: offer,
                    providerFactory: { _ in StubProvider(pageCount: 1_200) },
                    pageMeasurer: nil
                )
            }
            let (window, hosting) = show(view, size: size)
            defer { window.isHidden = true }
            try await settle(hosting)
            let reader = try #require(controller(MangaReaderViewController.self, in: hosting))
            let crossEditionOffer = offer(pageIndex: 89, isFinished: false, editionLabel: "Japanese")
            #expect(crossEditionOffer.title == "Continue from page 90 (Japanese)")
            try await checkEveryTextSize(
                hosting,
                model: model,
                offer: crossEditionOffer,
                toggleBars: { reader.onToggleHUD?() },
                showNotice: { reader.onNotice?("Could not load 'Japanese'. Check your connection.") }
            )
        }

        @Test(arguments: [portrait, landscape], [false, true])
        func offerIsClearOfTheBooksControls(size: CGSize, isFinished: Bool) async throws {
            let editions = editions(.epub)
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Book", mediaKind: .epub, editions: editions
            )
            let archive = try ReaderTurnReportTests.archive()
            let model = Model()
            let view = Host(model: model) { offer in
                BookReaderView(
                    volume: volume,
                    archive: archive,
                    editions: editions,
                    activeEditionKey: "raw",
                    serverPositionOffer: offer
                )
            }
            let (window, hosting) = show(view, size: size)
            defer { window.isHidden = true }
            try await settle(hosting)
            let reader = try #require(controller(BookReaderViewController.self, in: hosting))
            defer { reader.cleanup() }
            try await checkEveryTextSize(
                hosting,
                model: model,
                offer: offer(
                    BookLocator(chapterIndex: 1, chapterProgress: 0.5, bookProgress: 0.75),
                    isFinished: isFinished
                ),
                toggleBars: { reader.onToggleHUD?() },
                showNotice: { reader.onNotice?("End of book") }
            )
        }

        /// The `/book` reader in Compare, with its edition pill.
        private func withCompareReader(
            size: CGSize,
            check: @MainActor (
                UIViewController, TaiyakuBookReaderViewController, Model, _ pill: @MainActor () -> CGRect?
            ) async throws -> Void
        ) async throws {
            let editions = [("en", "English"), ("raw", "Japanese")].map { key, label in
                Edition(
                    id: "v1:\(key)", key: key, label: label, pageCount: 1_200, isDefault: key == "en", mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10), volumeID: "v1"
                )
            }
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Book", mediaKind: .epub, editions: editions
            )
            let text = String(repeating: "Readable prose sentence for the offer. ", count: 16)
            let blocks = (0..<14).map { _ in
                TaiyakuBookBlock(text: text, heading: false, sentences: [[0, text.utf16.count]])
            }
            let book = TaiyakuBookDocument(
                title: "Book",
                hub: "en",
                editions: [
                    "en": TaiyakuBookEdition(label: "English", language: "en", blocks: blocks, documentStarts: [0]),
                    "raw": TaiyakuBookEdition(label: "Japanese", language: "ja", blocks: blocks, documentStarts: [0]),
                ],
                alignments: []
            )
            var preferences = BookReaderPreferences.default
            preferences.editionViewMode = .compare
            let model = Model()
            var pill: CGRect?
            var isReady = false
            let view = Host(model: model) { offer in
                TaiyakuBookReaderView(
                    volume: volume,
                    book: book,
                    editions: editions,
                    activeEditionKey: "en",
                    initialCompanionEditionKey: "raw",
                    initialPreferences: preferences,
                    serverPositionOffer: offer,
                    imageLoader: { _, _, _ in nil },
                    onFirstContentReady: { isReady = true }
                )
            }
            .onPreferenceChange(EditionPairPillFrameKey.self) { frame in
                MainActor.assumeIsolated { pill = frame }
            }
            let (window, hosting) = show(view, size: size)
            defer { window.isHidden = true }
            for _ in 0..<400 where !isReady { try await Task.sleep(for: .milliseconds(25)) }
            try #require(isReady)
            try await settle(hosting)
            let reader = try #require(controller(TaiyakuBookReaderViewController.self, in: hosting))
            defer { reader.cleanup() }
            try await check(hosting, reader, model) { pill }
        }

        @Test(arguments: [portrait, landscape])
        func offerIsClearOfTheEditionPill(size: CGSize) async throws {
            try await withCompareReader(size: size) { hosting, reader, model, pill in
                try await checkEveryTextSize(
                    hosting,
                    model: model,
                    offer: offer(
                        BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.75),
                        isFinished: true
                    ),
                    toggleBars: { reader.onToggleHUD?() },
                    showNotice: { reader.onNotice?("Could not load 'Japanese'. Check your connection.") },
                    pill: pill
                )
            }
        }

        /// A window this short has no room for the offer between the bars, so it goes in the top one.
        @Test("The edition pill leaves the buttons' row to an offer in the top bar")
        func offerInTheTopBarMovesTheEditionPillDown() async throws {
            // The bars stand between the safe area's top and the window's bottom, which are to be 200 pt apart.
            let frame = CGRect(x: 0, y: 0, width: 900, height: 200)
            let top = ReaderOnScreenTests.safeArea(ofWindowWith: frame).top
            try await withCompareReader(size: CGSize(width: 900, height: 200 + top)) { hosting, reader, model, pill in
                try #require(hosting.view.safeAreaInsets.top == top)
                reader.onToggleHUD?()
                try await settle(hosting)
                let before = surfaces(in: hosting.view)
                let inRow = try #require(pill())
                #expect(inRow.minY < top + 20, "pill=\(inRow)")

                model.offer = offer(
                    BookLocator(chapterIndex: 0, chapterProgress: 0.5, bookProgress: 0.75),
                    isFinished: true
                )
                try await settle(hosting)
                let below = try #require(pill())
                let frame = try #require(
                    Self.added(to: before, in: surfaces(in: hosting.view))
                        .filter { !Self.isSame($0, below) }
                        .min { $0.minX < $1.minX }
                )
                #expect(frame.minY < top + 20, "The offer is not in the top bar: \(frame)")
                #expect(below.minY >= frame.maxY, "pill=\(below) offer=\(frame)")
            }
        }

        @Test
        func offerOnDrawnFiresOnceWhenPillAppears() async throws {
            let editions = editions(.comic)
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Volume 1", editions: editions
            )
            let model = Model()
            var drawnCount = 0
            let view = Host(model: model) { offer in
                MangaReaderView(
                    volume: volume,
                    editions: editions,
                    initialPage: 9,
                    serverPositionOffer: offer,
                    providerFactory: { _ in StubProvider(pageCount: 1_200) },
                    pageMeasurer: nil
                )
            }
            let (window, hosting) = show(view, size: Self.portrait)
            defer { window.isHidden = true }
            try await settle(hosting)
            #expect(drawnCount == 0)

            model.offer = ServerPositionOffer(
                position: ReadingProgress(volumeID: "v1", editionKey: "raw", pageIndex: 150, totalPages: 1_200),
                onAccept: {},
                onDismiss: {},
                onDrawn: { drawnCount += 1 }
            )
            try await settle(hosting)
            #expect(drawnCount == 1)
        }

        @Observable
        final class BookSwitchModel {
            var archive: EPUBArchive
            var editionKey: String
            var reconciledTarget: ReconciledReaderTarget?

            init(archive: EPUBArchive, editionKey: String) {
                self.archive = archive
                self.editionKey = editionKey
            }
        }

        private struct BookSwitchHost: View {
            let volume: Volume
            let editions: [Edition]
            let model: BookSwitchModel
            let onFirstContentReady: @MainActor () -> Void
            let onProgress: @MainActor (ReadingProgress, TimeInterval?) -> Void

            var body: some View {
                BookReaderView(
                    volume: volume,
                    archive: model.archive,
                    editions: editions,
                    activeEditionKey: model.editionKey,
                    reconciledTarget: model.reconciledTarget,
                    onProgressChange: onProgress,
                    onFirstContentReady: onFirstContentReady
                )
            }
        }

        @Test
        func bookSwitchArchiveWithFinishTargetSuppressesProgress() async throws {
            let editions = editions(.epub)
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Book", mediaKind: .epub, editions: editions
            )
            let firstArchive = try ReaderTurnReportTests.archive()
            let secondArchive = try ReaderTurnReportTests.archive()
            let model = BookSwitchModel(archive: firstArchive, editionKey: "raw")
            var emittedProgress: [ReadingProgress] = []
            var isReady = false
            let view = BookSwitchHost(
                volume: volume,
                editions: editions,
                model: model,
                onFirstContentReady: { isReady = true },
                onProgress: { progress, _ in emittedProgress.append(progress) }
            )
            let (window, hosting) = show(view, size: Self.portrait)
            defer { window.isHidden = true }
            let deadline = ContinuousClock.now + .seconds(5)
            while !isReady && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(isReady)
            let reader = try #require(controller(BookReaderViewController.self, in: hosting))
            defer { reader.cleanup() }
            emittedProgress.removeAll()

            // Switch archive and apply finish reconciledTarget in a single SwiftUI update.
            model.reconciledTarget = ReconciledReaderTarget(
                editionKey: "en",
                pageIndex: 1_199,
                landAtEnd: true,
                bookProgress: 1.0
            )
            model.editionKey = "en"
            model.archive = secondArchive
            let switchDeadline = ContinuousClock.now + .seconds(5)
            while !reader.isShowing(editionKey: "en", bookProgress: 1.0) && ContinuousClock.now < switchDeadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(250))

            #expect(reader.isShowing(editionKey: "en", bookProgress: 1.0))
            #expect(reader.currentSnapshot.activeEditionKey == "en")
            #expect(reader.currentSnapshot.chapterIndex == max(0, secondArchive.spine.count - 1))
            #expect(emittedProgress.isEmpty)
        }

        @Observable
        final class ComicMountModel {
            var latestReported: ReadingProgress?
            var showHUDToggleCount = 0
        }

        private struct ComicMountHost: View {
            let volume: Volume
            let editions: [Edition]
            let reconciledTarget: ReconciledReaderTarget
            let model: ComicMountModel
            let onProgress: @MainActor (ReadingProgress, TimeInterval?) -> Void

            var body: some View {
                let _ = model.showHUDToggleCount
                let _ = model.latestReported
                MangaReaderView(
                    volume: volume,
                    editions: editions,
                    initialEditionKey: reconciledTarget.editionKey,
                    initialPage: reconciledTarget.pageIndex,
                    landAtEnd: false,
                    reconciledTarget: reconciledTarget,
                    providerFactory: { _ in StubProvider(pageCount: 20) },
                    onProgressChange: onProgress,
                    pageMeasurer: nil
                )
            }
        }

        @Test
        func mangaFirstMountConsumesReconciledTargetWithoutSnapBack() async throws {
            let comicEd = Edition(
                id: "v1:raw", key: "raw", label: "Japanese", pageCount: 20, isDefault: true, mediaKind: .comic, volumeID: "v1"
            )
            let volume = Volume(
                id: "v1", sourceID: "s1", seriesID: "ser1", title: "Mixed", mediaKind: .comic, editions: [comicEd]
            )
            // Case A: stepping back before SwiftUI's first updateUIViewController pass must not snap back to page 19.
            do {
                let target = ReconciledReaderTarget(
                    editionKey: "raw",
                    pageIndex: 19,
                    landAtEnd: true,
                    bookProgress: nil
                )
                let model = ComicMountModel()
                var emittedProgress: [ReadingProgress] = []
                let view = ComicMountHost(
                    volume: volume,
                    editions: [comicEd],
                    reconciledTarget: target,
                    model: model,
                    onProgress: { progress, _ in
                        emittedProgress.append(progress)
                        model.latestReported = progress
                    }
                )
                let (window, hosting) = show(view, size: Self.portrait)
                defer { window.isHidden = true }
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                CATransaction.flush()

                let reader = try #require(controller(MangaReaderViewController.self, in: hosting))
                #expect(reader.currentSnapshot.currentPageIndex == 19)
                #expect(emittedProgress.isEmpty)

                // Step back immediately after mount before updateUIViewController runs.
                reader.beginTurn()
                reader.stepBackward(animated: false)
                #expect(reader.currentSnapshot.currentPageIndex == 18)
                model.showHUDToggleCount += 1
                try await settle(hosting)

                #expect(emittedProgress.count == 1)
                #expect(emittedProgress[0].pageIndex == 18)
                #expect(reader.currentSnapshot.currentPageIndex == 18)
            }

            // Case B: switching from EPUB (session.landAtEnd == false) to a comic edition whose pageCount was 0
            // (target.pageIndex == 0, target.landAtEnd == true) must mount on the comic's last page immediately.
            do {
                let unhydratedEd = Edition(
                    id: "v1:raw", key: "raw", label: "Japanese", pageCount: 0, isDefault: true, mediaKind: .comic, volumeID: "v1"
                )
                let target = ReconciledReaderTarget(
                    editionKey: "raw",
                    pageIndex: 0,
                    landAtEnd: true,
                    bookProgress: nil
                )
                let model = ComicMountModel()
                var emittedProgress: [ReadingProgress] = []
                let view = ComicMountHost(
                    volume: volume,
                    editions: [unhydratedEd],
                    reconciledTarget: target,
                    model: model,
                    onProgress: { progress, _ in
                        emittedProgress.append(progress)
                        model.latestReported = progress
                    }
                )
                let (window, hosting) = show(view, size: Self.portrait)
                defer { window.isHidden = true }
                hosting.view.setNeedsLayout()
                hosting.view.layoutIfNeeded()
                CATransaction.flush()

                let reader = try #require(controller(MangaReaderViewController.self, in: hosting))
                #expect(reader.currentSnapshot.currentPageIndex == 19)
                #expect(emittedProgress.isEmpty)

                reader.beginTurn()
                reader.stepBackward(animated: false)
                model.showHUDToggleCount += 1
                try await settle(hosting)

                #expect(emittedProgress.count == 1)
                #expect(reader.currentSnapshot.currentPageIndex == 18)
            }
        }
    }
}
#endif
