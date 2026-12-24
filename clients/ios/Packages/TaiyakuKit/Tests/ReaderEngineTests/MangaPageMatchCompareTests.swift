#if canImport(UIKit)
import CoreModels
import TaiyakuAPI
import Testing
import UIKit

@testable import ReaderEngine

/// The companion in Compare Editions, lined up with the page beside it:
/// docs/superpowers/specs/2026-12-21-page-matching-design.md.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MangaPageMatchCompareTests {
    /// Raw page 3 is English page 4 there.
    private typealias Volume = MangaPageMatchFlipTests
    private nonisolated static let tablet = CGSize(width: 1024, height: 768)

    private struct Unavailable: Error {}

    private let held = HeldMeasure()
    private let cache = PageMatchCache(store: nil)
    /// With the pages' own shapes: whichever of the two loads first, the companion is drawn the same.
    private let matched = PageMeasurement.matched(
        score: 0.9, s: 1.1, dx: 0.02, dy: -0.03, aspectA: 80.0 / 120.0, aspectB: 90.0 / 120.0
    )
    private let matchedFit = PageFit(s: 1.1, dx: 0.02, dy: -0.03, aspectA: 80.0 / 120.0)
    private let typicalFit = PageFit(s: 1.2, dx: 0.01, dy: 0.02, aspectA: nil)

    private func pair(_ read: (String, Int), _ shown: (String, Int)) -> PageMatchPair {
        PageMatchPair(a: Volume.ref(read.0, read.1), b: Volume.ref(shown.0, shown.1))
    }

    /// Gives the raw and English files a typical correction, `typicalFit` for any odd raw page.
    private func measureAnotherPage() {
        cache.put(
            .matched(score: 0.9, s: 1.2, dx: 0.01, dy: 0.02, aspectA: 0.6, aspectB: 0.7),
            for: pair(("raw", 5), ("en", 6))
        )
    }

    /// Measures nothing by itself, unless it is given a rest that ends.
    private func open(
        at page: Int = 3,
        providers: [String: StripProvider] = Volume.providers(),
        workDetail: TaiyakuWorkDetail = Volume.detail(),
        viewport: CGSize = tablet,
        readingDirection: ReadingDirection = .rtl,
        prefetchCache: PagePrefetchCache? = nil,
        rest: Duration = .seconds(3600)
    ) throws -> CompareReaderFixture {
        try CompareReaderFixture.make(
            editions: Volume.editions,
            providers: providers,
            workDetail: workDetail,
            initialPage: page,
            viewport: viewport,
            readingDirection: readingDirection,
            prefetchCache: prefetchCache,
            pageMeasurer: PageMeasurer(cache: cache, measure: held.measure),
            rest: rest
        )
    }

    /// Pages at hand before a reader opens, which knows nothing of their shapes.
    private func cacheHolding(
        _ pages: [(edition: String, page: Int)],
        of providers: [String: StripProvider]
    ) async throws -> PagePrefetchCache {
        let prefetchCache = PagePrefetchCache()
        for (edition, page) in pages {
            let provider = try #require(providers[edition])
            _ = try await prefetchCache.image(for: page, editionKey: edition, provider: provider)
            try #require(prefetchCache.cachedPage(editionKey: edition, pageIndex: page) != nil)
        }
        return prefetchCache
    }

    private func turn(_ fixture: CompareReaderFixture, _ step: MangaNavigationStep) {
        switch step {
        case .forward: fixture.controller.stepForward(animated: false)
        case .backward: fixture.controller.stepBackward(animated: false)
        }
        fixture.collectionView.layoutIfNeeded()
    }

    /// Turns the page and waits for both of the next one's: until one shows, the turn cover keeps those before them on
    /// screen.
    private func turnOn(
        _ fixture: CompareReaderFixture,
        to page: Int,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        turn(fixture, .forward)
        try await waitForPair(page, in: fixture, at: location)
        try await waitUntil("the pages before them have left the screen", at: location) {
            fixture.controller.turnCover == nil
        }
    }

    /// The cell of the page the reader is on, once both of its pages are in.
    @discardableResult
    private func waitForPair(
        _ page: Int,
        in fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws -> MangaPageCell {
        try await waitUntil("page \(page) and its companion are shown", at: location) {
            guard fixture.controller.currentSnapshot.currentPageIndex == page,
                  let cell = fixture.cell(forActivePage: page)
            else { return false }
            return cell.image(forSide: .left) != nil && cell.image(forSide: .right) != nil
        }
        return try #require(fixture.cell(forActivePage: page), sourceLocation: location)
    }

    private func companionSide(_ fixture: CompareReaderFixture) -> MangaPageSide {
        fixture.controller.currentSnapshot.readingDirection == .rtl ? .left : .right
    }

    /// Checks where both pages' art is painted. The read page is as it always is. By the design the companion's art is
    /// `fit.s` times as high, meets it at the seam and is off the middle by `fit.dy`, in the read page's heights.
    /// Without a `fit` it is as it always is too.
    private func expectPair(
        _ read: String,
        beside companion: String,
        by fit: PageFit?,
        in cell: MangaPageCell,
        of fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) throws {
        let pane = CGSize(width: cell.bounds.width / 2, height: cell.bounds.height)
        func art(_ edition: String) throws -> CGSize {
            let size = try #require(Volume.sizes[edition], sourceLocation: location)
            let scale = min(pane.width / size.width, pane.height / size.height)
            return CGSize(width: size.width * scale, height: size.height * scale)
        }
        func expect(_ size: CGSize, on side: MangaPageSide, middle: CGFloat, _ what: String) throws {
            let wanted = CGRect(
                x: side == .left ? pane.width - size.width : pane.width,
                y: middle - size.height / 2,
                width: size.width,
                height: size.height
            )
            let got = try #require(cell.artFrame(forSide: side), sourceLocation: location)
            let apart = [
                got.minX - wanted.minX, got.minY - wanted.minY, got.width - wanted.width, got.height - wanted.height,
            ]
            #expect(
                apart.allSatisfy { abs($0) < 0.01 },
                "\(what): got \(got), wanted \(wanted)",
                sourceLocation: location
            )
        }

        let side = companionSide(fixture)
        let readArt = try art(read)
        var companionArt = try art(companion)
        var middle = pane.height / 2
        try expect(readArt, on: side == .left ? .right : .left, middle: middle, "the read page")
        if let fit {
            let height = readArt.height * fit.s
            companionArt = CGSize(width: companionArt.width / companionArt.height * height, height: height)
            middle -= fit.dy * readArt.height
        }
        try expect(companionArt, on: side, middle: middle, "the companion")
    }

    // MARK: - Which page is lined up

    @Test(arguments: [ReadingDirection.rtl, .ltr])
    func theCompanionIsLinedUpAndTheActivePageIsPlain(_ direction: ReadingDirection) async throws {
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        let fixture = try open(readingDirection: direction)
        defer { fixture.tearDown() }
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    /// The first page's cell is where the collection view starts, so it is in view before the reader has come to its
    /// place, and does not appear again after that.
    @Test(arguments: [false, true])
    func openingOnTheFirstPageLinesUpItsCompanion(arePagesAtHand: Bool) async throws {
        let providers = Volume.providers()
        let prefetchCache = try await cacheHolding(arePagesAtHand ? [("raw", 0), ("en", 1)] : [], of: providers)
        cache.put(matched, for: pair(("raw", 0), ("en", 1)))
        let fixture = try open(at: 0, providers: providers, readingDirection: .ltr, prefetchCache: prefetchCache)
        defer { fixture.tearDown() }
        let cell = try await waitForPair(0, in: fixture)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    @Test func aCompanionThatLoadsLaterIsLinedUpAsItAppears() async throws {
        let providers = Volume.providers()
        providers["en"]?.hold([4])
        let fixture = try open(providers: providers)
        defer { fixture.tearDown() }
        try await waitUntil("the read page is shown") {
            fixture.cell(forActivePage: 3)?.image(forSide: .right) != nil
        }
        // Later than its cell came into view.
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        providers["en"]?.release([4])
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    /// The shape of the page read is not known yet, and its measurement tells it.
    @Test func aCompanionThatLoadsBeforeThePageReadIsLinedUp() async throws {
        let providers = Volume.providers()
        providers["raw"]?.hold([3])
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        // Panes narrower than the pages, where a page's shape decides how high it is.
        let fixture = try open(providers: providers, viewport: CGSize(width: 1024, height: 1366))
        defer { fixture.tearDown() }
        try await waitUntil("the companion is in") { fixture.cell(forActivePage: 3)?.companion != nil }
        providers["raw"]?.release([3])
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    @Test func aCompanionLoadedByItsRetryButtonIsLinedUp() async throws {
        let providers = Volume.providers()
        providers["en"]?.fail(pages: [4], with: Unavailable())
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        let fixture = try open(providers: providers)
        defer { fixture.tearDown() }
        try await waitUntil("the companion has failed") {
            fixture.cell(forActivePage: 3)?.showsError(forSide: .left) == true
        }
        providers["en"]?.fail(pages: [4], with: nil)
        fixture.cell(forActivePage: 3)?.onRetrySide?(.left)
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    /// The collection view shows a cell it kept without asking for its pages again, so the choice made as they were
    /// put in it can be out of date.
    @Test(arguments: [ReadingDirection.rtl, .ltr])
    func aCellFilledAheadTakesAMeasurementMadeBeforeItIsShown(_ direction: ReadingDirection) async throws {
        let fixture = try open(readingDirection: direction)
        defer { fixture.tearDown() }
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: nil, in: cell, of: fixture)
        try await turnOn(fixture, to: 4)
        try #require(cell.pages == [3] && !fixture.collectionView.visibleCells.contains(cell))
        let filled = cell.configurationToken

        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        turn(fixture, .backward)
        try #require(fixture.collectionView.visibleCells.contains(cell))
        // Filled again, it would show nothing of this.
        try #require(cell.configurationToken == filled)
        try expectPair("raw", beside: "en", by: matchedFit, in: cell, of: fixture)
    }

    @Test func swappingEditionsLinesUpTheNewCompanion() async throws {
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        let fixture = try open()
        defer { fixture.tearDown() }
        try await waitForPair(3, in: fixture)

        fixture.controller.swapActiveAndCompanion()
        fixture.collectionView.layoutIfNeeded()
        let cell = try await waitForPair(4, in: fixture)
        #expect(fixture.controller.currentSnapshot.editionKey == "en")
        let turnedRound = PageFit(
            s: 1 / matchedFit.s, dx: -matchedFit.dx / matchedFit.s, dy: -matchedFit.dy / matchedFit.s, aspectA: nil
        )
        try expectPair("en", beside: "raw", by: turnedRound, in: cell, of: fixture)
    }

    /// The page read is the same one, so what was chosen for the companion before could be taken for this one's.
    @Test func choosingAnotherCompanionLinesUpThatOne() async throws {
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        cache.put(
            .matched(score: 0.8, s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0, aspectB: 84.0 / 120.0),
            for: pair(("raw", 3), ("fr", 3))
        )
        let fixture = try open()
        defer { fixture.tearDown() }
        try await expectPair("raw", beside: "en", by: matchedFit, in: waitForPair(3, in: fixture), of: fixture)

        fixture.controller.setCompanionEdition(to: "fr")
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the French page is in") { fixture.cell(forActivePage: 3)?.companion?.page == 3 }
        let fit = PageFit(s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0)
        try await expectPair("raw", beside: "fr", by: fit, in: waitForPair(3, in: fixture), of: fixture)
    }

    /// The usual correction needs the shape of the page read, which two pages at hand both bring with them.
    @Test func aPairAtHandTakesTheUsualCorrection() async throws {
        let providers = Volume.providers()
        let prefetchCache = try await cacheHolding([("raw", 3), ("en", 4)], of: providers)
        measureAnotherPage()
        let fixture = try open(providers: providers, prefetchCache: prefetchCache)
        defer { fixture.tearDown() }
        try await expectPair("raw", beside: "en", by: typicalFit, in: waitForPair(3, in: fixture), of: fixture)
    }

    enum PlainCompanion: CaseIterable {
        case spread, widePage, widePageAtHand, widePageRetried
    }

    /// The page cache reports the size of what it decodes in its own time, which can be after the page is in its cell.
    @Test(arguments: PlainCompanion.allCases)
    func aSpreadAndAWidePageArePlainBesideThePageRead(_ kind: PlainCompanion) async throws {
        let providers = Volume.providers(sizes: kind == .spread ? [:] : ["en": [4: Volume.wide]])
        let prefetchCache = try await cacheHolding(
            kind == .widePageAtHand ? [("raw", 3), ("en", 4)] : [], of: providers
        )
        let detail = kind != .spread ? Volume.detail() : Volume.detail(spreads: ["en": [4]], firstSix: [
            TaiyakuRunEntry(a: "0-2", b: "1-3"),
            TaiyakuRunEntry(a: "3", b: "4R"),
            TaiyakuRunEntry(a: "4-5", b: "5-6"),
        ])
        measureAnotherPage()
        // Far enough away that nothing about raw page 3 is loaded before the cache has stopped reporting sizes.
        let fixture = try open(at: 9, providers: providers, workDetail: detail, prefetchCache: prefetchCache)
        defer { fixture.tearDown() }
        try await waitForPair(9, in: fixture)
        try #require(providers["en"]?.requestedPages.contains(4) == (kind == .widePageAtHand))
        await prefetchCache.setDimensionsHandler(nil)

        // The page read is in first, so that its shape is known.
        switch kind {
        case .spread, .widePage: providers["en"]?.hold([4])
        case .widePageRetried: providers["en"]?.fail(pages: [4], with: Unavailable())
        case .widePageAtHand: break
        }
        fixture.controller.jumpToPage(3)
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the read page is shown") {
            fixture.cell(forActivePage: 3)?.image(forSide: .right) != nil
        }
        if kind == .widePageRetried {
            try await waitUntil("the companion has failed") {
                fixture.cell(forActivePage: 3)?.showsError(forSide: .left) == true
            }
            providers["en"]?.fail(pages: [4], with: nil)
            fixture.cell(forActivePage: 3)?.onRetrySide?(.left)
        } else {
            providers["en"]?.release([4])
        }

        let cell = try await waitForPair(3, in: fixture)
        #expect(cell.companion?.page == 4)
        #expect(cell.correction(forSide: .left) == nil)
        #expect(cell.correction(forSide: .right) == nil)
    }

    // MARK: - A page on screen does not move

    /// The collection view fills the cell again while a window turns, inside the animation that turns it.
    @Test func aCompanionDoesNotSlideIntoPlaceWhileTheWindowTurns() async throws {
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        let fixture = try open(viewport: CGSize(width: 1366, height: 1024))
        defer { fixture.tearDown() }
        let filled = try await waitForPair(3, in: fixture).configurationToken

        let probe = UIView()
        fixture.window.addSubview(probe)
        UIView.animate(withDuration: 60) {
            probe.transform = CGAffineTransform(scaleX: 2, y: 2)
            fixture.collectionView.reloadData()
            fixture.resizeWindow(to: CGSize(width: 1024, height: 1366))
        }
        // Without these there is nothing to see here.
        try #require(Volume.transformAnimations(of: probe).isEmpty == false)
        let turned = try #require(fixture.cell(forActivePage: 3))
        try #require(turned.configurationToken != filled)
        try #require(turned.bounds.size == CGSize(width: 1024, height: 1366))
        try expectPair("raw", beside: "en", by: matchedFit, in: turned, of: fixture)

        let pages = Volume.pageViews(in: turned.contentView)
        try #require(pages.count == 2)
        #expect(pages.map { Volume.transformAnimations(of: $0) } == [[], []])
    }

    /// A cell that is kept is laid out for the new size inside that animation.
    @Test func aCompanionTurnsWithTheWindowFromWhereItWas() async throws {
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        let fixture = try open(viewport: CGSize(width: 1366, height: 1024))
        defer { fixture.tearDown() }
        let kept = try await waitForPair(3, in: fixture)
        let companion = try #require(Volume.pageViews(in: kept.contentView).first { !$0.transform.isIdentity })
        let linedUp = companion.transform

        UIView.animate(withDuration: 60) {
            fixture.resizeWindow(to: CGSize(width: 1024, height: 1366))
        }
        #expect(fixture.cell(forActivePage: 3) === kept)
        try expectPair("raw", beside: "en", by: matchedFit, in: kept, of: fixture)
        Volume.expectTransform(try Volume.transformAtStart(of: companion), linedUp)
    }

    @Test func theCompanionNeverWaits() async throws {
        let fixture = try open(rest: .zero)
        defer { fixture.tearDown() }
        let first = pair(("raw", 3), ("en", 4))
        try await waitUntil("the pair is being measured") { held.started == [first] }
        // Both are in while it is.
        let cell = try await waitForPair(3, in: fixture)
        try expectPair("raw", beside: "en", by: nil, in: cell, of: fixture)

        fixture.controller.rest = .seconds(3600)
        try await held.end(first, .success(matched))
        try await waitUntil("the measurement is kept") { cache.measurement(for: first) != nil }
        // Time for a redrawing that should not come.
        try await Task.sleep(for: .milliseconds(150))
        #expect(try await waitForPair(3, in: fixture) === cell)
        try expectPair("raw", beside: "en", by: nil, in: cell, of: fixture)
    }

    enum FilledAgain: CaseIterable {
        case turnedRound, forANewDetail, forAnotherSize
    }

    /// Whatever fills the cell again while the reader stays, the companion is drawn as it was when it appeared.
    @Test(arguments: FilledAgain.allCases, [false, true])
    func aCompanionInViewStaysAsItIs(_ filledAgain: FilledAgain, wasLinedUp: Bool) async throws {
        let providers = Volume.providers()
        if wasLinedUp { measureAnotherPage() }
        // A typical correction needs the shape of the read page, so its companion comes after it.
        providers["en"]?.hold([4])
        let fixture = try open(providers: providers)
        defer { fixture.tearDown() }
        try await waitUntil("the read page is shown") {
            fixture.cell(forActivePage: 3)?.image(forSide: .right) != nil
        }
        providers["en"]?.release([4])
        let first = wasLinedUp ? typicalFit : nil
        try await expectPair("raw", beside: "en", by: first, in: waitForPair(3, in: fixture), of: fixture)

        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        switch filledAgain {
        case .turnedRound:
            fixture.controller.setReadingDirection(.ltr)
        case .forANewDetail:
            // Only the last pages have other companions by it.
            fixture.controller.updateConfiguration(
                editions: Volume.editions,
                workDetail: Volume.detail(lastThree: "7-9"),
                providerFactory: { providers[$0.key] },
                editionMapper: nil,
                onProgressChange: nil
            )
        case .forAnotherSize:
            fixture.resizeWindow(to: CGSize(width: 1366, height: 1024))
        }
        fixture.collectionView.layoutIfNeeded()
        try await expectPair("raw", beside: "en", by: first, in: waitForPair(3, in: fixture), of: fixture)

        // Come back to, it is another drawing of the page.
        try await turnOn(fixture, to: 4)
        turn(fixture, .backward)
        try await expectPair("raw", beside: "en", by: matchedFit, in: waitForPair(3, in: fixture), of: fixture)
    }

    /// The turn cover keeps both on screen while the pages turned to are loading.
    @Test(arguments: [false, true])
    func aCompanionTurnedStraightBackToStaysAsItIs(wasLinedUp: Bool) async throws {
        let providers = Volume.providers()
        if wasLinedUp { measureAnotherPage() }
        providers["raw"]?.hold([4])
        providers["en"]?.hold([4, 5])
        let fixture = try open(providers: providers)
        defer { fixture.tearDown() }
        try await waitUntil("the read page is shown") {
            fixture.cell(forActivePage: 3)?.image(forSide: .right) != nil
        }
        providers["en"]?.release([4])
        let first = wasLinedUp ? typicalFit : nil
        try await expectPair("raw", beside: "en", by: first, in: waitForPair(3, in: fixture), of: fixture)

        turn(fixture, .forward)
        try #require(fixture.controller.turnCover?.pages == [3])
        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        turn(fixture, .backward)
        let cell = try await waitForPair(3, in: fixture)
        #expect(fixture.controller.turnCover == nil)
        try expectPair("raw", beside: "en", by: first, in: cell, of: fixture)
    }

    /// The companion chosen meanwhile has not been on screen, though here it has the same page number as the one that
    /// still is.
    @Test func anotherCompanionChosenWhileTheNextPageLoadsIsLinedUpForItself() async throws {
        let providers = Volume.providers()
        for provider in providers.values { provider.hold([8]) }
        cache.put(matched, for: pair(("raw", 7), ("en", 7)))
        cache.put(
            .matched(score: 0.8, s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0, aspectB: 84.0 / 120.0),
            for: pair(("raw", 7), ("fr", 7))
        )
        let fixture = try open(at: 7, providers: providers, workDetail: Volume.detail(lastThree: "7-9"))
        defer { fixture.tearDown() }
        try await expectPair("raw", beside: "en", by: matchedFit, in: waitForPair(7, in: fixture), of: fixture)

        turn(fixture, .forward)
        fixture.controller.setCompanionEdition(to: "fr")
        fixture.collectionView.layoutIfNeeded()
        try #require(fixture.controller.turnCover?.pages == [7])
        turn(fixture, .backward)
        let fit = PageFit(s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0)
        try await expectPair("raw", beside: "fr", by: fit, in: waitForPair(7, in: fixture), of: fixture)
    }

    /// The cells are filled from the new edition before the turn cover goes up over them, and the pages it shows are
    /// still the old one's. French pages have the raw ones' numbers.
    @Test func aPlaceTakenFromAnotherDeviceLinesUpItsOwnCompanion() async throws {
        let providers = Volume.providers()
        for key in ["raw", "fr"] { providers[key]?.hold([4]) }
        cache.put(
            .matched(score: 0.8, s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0, aspectB: 84.0 / 120.0),
            for: pair(("raw", 3), ("fr", 3))
        )
        let fixture = try open(providers: providers)
        defer { fixture.tearDown() }
        fixture.controller.setCompanionEdition(to: "fr")
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the French page is in") { fixture.cell(forActivePage: 3)?.companion?.page == 3 }
        let fit = PageFit(s: 0.95, dx: -0.01, dy: 0.04, aspectA: 80.0 / 120.0)
        try await expectPair("raw", beside: "fr", by: fit, in: waitForPair(3, in: fixture), of: fixture)

        fixture.controller.applyReconciledPosition(editionKey: "fr", pageIndex: 4)
        fixture.collectionView.layoutIfNeeded()
        try #require(fixture.controller.turnCover?.pages == [3])
        turn(fixture, .backward)
        let turnedRound = PageFit(s: 1 / fit.s, dx: -fit.dx / fit.s, dy: -fit.dy / fit.s, aspectA: nil)
        try await expectPair("fr", beside: "raw", by: turnedRound, in: waitForPair(3, in: fixture), of: fixture)
    }

    /// Another layout has taken the companion off the screen in between, though the reader is still at its page.
    @Test func aCompanionComparedAgainIsLinedUpAnew() async throws {
        let fixture = try open()
        defer { fixture.tearDown() }
        try await expectPair("raw", beside: "en", by: nil, in: waitForPair(3, in: fixture), of: fixture)

        cache.put(matched, for: pair(("raw", 3), ("en", 4)))
        fixture.controller.setLayoutMode(.single)
        fixture.collectionView.layoutIfNeeded()
        fixture.controller.setLayoutMode(.compare)
        fixture.collectionView.layoutIfNeeded()
        try await expectPair("raw", beside: "en", by: matchedFit, in: waitForPair(3, in: fixture), of: fixture)
    }

    /// A page swiped to has appeared before it is the reader's.
    @Test func aCompanionSwipedToStaysAsItAppeared() async throws {
        let fixture = try open(readingDirection: .ltr)
        defer { fixture.tearDown() }
        try await waitForPair(3, in: fixture)
        fixture.collectionView.contentOffset.x = Self.tablet.width * 4
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the next page and its companion are in view") {
            fixture.cell(forActivePage: 4)?.companion != nil
        }
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 3)

        cache.put(matched, for: pair(("raw", 4), ("en", 5)))
        fixture.controller.scrollViewDidEndDecelerating(fixture.collectionView)
        try await expectPair("raw", beside: "en", by: nil, in: waitForPair(4, in: fixture), of: fixture)
        fixture.controller.setReadingDirection(.rtl)
        fixture.collectionView.layoutIfNeeded()
        try await expectPair("raw", beside: "en", by: nil, in: waitForPair(4, in: fixture), of: fixture)
    }
}
#endif
