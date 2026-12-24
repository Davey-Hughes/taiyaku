#if canImport(UIKit)
import CoreModels
import TaiyakuAPI
import Testing
import UIKit

@testable import ReaderEngine

/// The page a flip shows, lined up with the one read before it: docs/superpowers/specs/2026-12-21-page-matching-design.md.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MangaPageMatchFlipTests {
    nonisolated static let phone = CGSize(width: 393, height: 852)
    private nonisolated static let phoneSideways = CGSize(width: 852, height: 393)
    /// No two editions' pages have one shape, so each fits the screen at its own size.
    nonisolated static let sizes = [
        "raw": CGSize(width: 80, height: 120),
        "en": CGSize(width: 90, height: 120),
        "fr": CGSize(width: 84, height: 120),
    ]
    nonisolated static let wide = CGSize(width: 180, height: 120)

    private let held = HeldMeasure()
    private let cache = PageMatchCache(store: nil)
    /// Its `aspectA` is not the read page's, which the reader knows for itself.
    private let matched = PageMeasurement.matched(score: 0.9, s: 1.1, dx: 0.02, dy: -0.03, aspectA: 0.5, aspectB: 0.75)
    private let matchedFit = PageFit(s: 1.1, dx: 0.02, dy: -0.03, aspectA: 0.5)
    private let typicalFit = PageFit(s: 1.2, dx: 0.01, dy: 0.02, aspectA: nil)

    // MARK: - The volume

    /// Raw page 6 has no counterpart in English, whose cover puts its first six pages one later. The raw edition is
    /// two files, so a page's place in its file is not its place in the edition. `firstSix` pairs those six pages: a
    /// spread is two places in a run, so an edition with one among them needs runs that name its halves. `lastThree`
    /// is where the pages after raw page 6 are in English.
    static func detail(
        spreads: [String: [Int]] = [:],
        firstSix: [TaiyakuRunEntry] = [TaiyakuRunEntry(a: "0-5", b: "1-6")],
        lastThree: String = "8-10"
    ) -> TaiyakuWorkDetail {
        func edition(_ key: String, _ files: [(sha256: String, pages: Int)]) -> TaiyakuSidecarEdition {
            TaiyakuSidecarEdition(
                label: key,
                members: files.map { TaiyakuMember(path: "\($0.sha256).cbz", sha256: $0.sha256, pages: $0.pages) },
                spreads: spreads[key] ?? []
            )
        }
        return TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Vol 1", reading: .rtl),
            editions: [
                "raw": edition("raw", [("raw-1", 2), ("raw-2", 8)]),
                "en": edition("en", [("en-1", 11)]),
                "fr": edition("fr", [("fr-1", 10)]),
            ],
            hub: "raw",
            alignments: [
                TaiyakuAlignment(from: "raw", to: "en", runs: firstSix + [
                    TaiyakuRunEntry(a: "6-6", b: nil),
                    TaiyakuRunEntry(a: "7-9", b: lastThree),
                ]),
                TaiyakuAlignment(from: "raw", to: "fr", runs: [TaiyakuRunEntry(a: "0-9", b: "0-9")]),
            ]
        )
    }

    static func ref(_ edition: String, _ page: Int) -> PageRef {
        guard edition == "raw" else { return PageRef(sha256: "\(edition)-1", page: page) }
        return page < 2 ? PageRef(sha256: "raw-1", page: page) : PageRef(sha256: "raw-2", page: page - 2)
    }

    private func pair(_ read: (String, Int), _ shown: (String, Int)) -> PageMatchPair {
        PageMatchPair(a: Self.ref(read.0, read.1), b: Self.ref(shown.0, shown.1))
    }

    /// Gives the raw and English files a typical correction, `typicalFit` for any odd raw page.
    private func measureAnotherPage() {
        cache.put(
            .matched(score: 0.9, s: 1.2, dx: 0.01, dy: 0.02, aspectA: 0.6, aspectB: 0.7),
            for: pair(("raw", 5), ("en", 6))
        )
    }

    // MARK: - The reader

    static func providers(
        sizes changed: [String: [Int: CGSize]] = [:]
    ) -> [String: StripProvider] {
        func provider(_ key: String, _ count: Int) -> StripProvider {
            StripProvider(sizes: (0..<count).map { changed[key]?[$0] ?? sizes[key] ?? .zero })
        }
        return ["raw": provider("raw", 10), "en": provider("en", 11), "fr": provider("fr", 10)]
    }

    static let editions = [
        CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 10, isDefault: true),
        CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 11),
        CompareReaderFixture.makeEdition(key: "fr", label: "French", pageCount: 10),
    ]

    /// The same pages, but not the same editions to the reader.
    private static let renamedEditions: [Edition] = editions.dropLast() + [
        CompareReaderFixture.makeEdition(key: "fr", label: "Français", pageCount: 10),
    ]

    /// Measures only what a flip asks for: no rest is long enough for more.
    private func open(
        at page: Int = 3,
        providers: [String: StripProvider] = providers(),
        workDetail: TaiyakuWorkDetail? = detail(),
        viewport: CGSize = phone,
        layoutMode: PageLayoutMode = .single,
        readingDirection: ReadingDirection = .ltr,
        prefetchCache: PagePrefetchCache? = nil,
        pageMeasurer: PageMeasurer?
    ) throws -> CompareReaderFixture {
        try CompareReaderFixture.make(
            editions: Self.editions,
            providers: providers,
            workDetail: workDetail,
            initialPage: page,
            viewport: viewport,
            layoutMode: layoutMode,
            readingDirection: readingDirection,
            prefetchCache: prefetchCache,
            pageMeasurer: pageMeasurer,
            rest: .seconds(3600)
        )
    }

    /// A reader for whom no flip is rapid and none gives up, with the page read in view.
    private func reader(
        at page: Int = 3,
        providers: [String: StripProvider] = providers(),
        workDetail: TaiyakuWorkDetail? = detail(),
        viewport: CGSize = phone,
        layoutMode: PageLayoutMode = .single,
        readingDirection: ReadingDirection = .ltr,
        prefetchCache: PagePrefetchCache? = nil
    ) async throws -> CompareReaderFixture {
        let fixture = try open(
            at: page,
            providers: providers,
            workDetail: workDetail,
            viewport: viewport,
            layoutMode: layoutMode,
            readingDirection: readingDirection,
            prefetchCache: prefetchCache,
            pageMeasurer: PageMeasurer(cache: cache, measure: held.measure)
        )
        fixture.controller.waitCap = .seconds(3600)
        fixture.controller.rapidPress = .zero
        try await waitForPage(page, of: "raw", in: fixture)
        return fixture
    }

    /// The cell of the page the reader is on.
    private func cell(_ fixture: CompareReaderFixture) -> MangaPageCell? {
        fixture.cell(forActivePage: fixture.controller.currentSnapshot.currentPageIndex)
    }

    private func waitForPage(
        _ page: Int,
        of edition: String,
        in fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("page \(page) of \(edition) is shown", at: location) {
            fixture.controller.currentSnapshot.editionKey == edition
                && fixture.controller.currentSnapshot.currentPageIndex == page
                && cell(fixture)?.image(forPage: page) != nil
        }
    }

    /// Flips from raw page 3 to English page 4, lined up by `matched`.
    private func flipToEnglish(
        _ fixture: CompareReaderFixture,
        anchorAspect: Double = 80.0 / 120.0,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        fixture.controller.switchEdition(to: "en")
        try await held.end(pair(("raw", 3), ("en", 4)), .success(matched), at: location)
        try await waitForPage(4, of: "en", in: fixture, at: location)
        try expectCorrection(matchedFit, anchorAspect: anchorAspect, in: fixture, at: location)
    }

    /// Turns to an English page and waits for it: until it shows, the turn cover keeps the page before it on screen.
    private func turnOn(
        _ fixture: CompareReaderFixture,
        to page: Int,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        try await waitForPage(page, of: "en", in: fixture, at: location)
        try await waitUntil("the page before it has left the screen", at: location) {
            fixture.controller.turnCover == nil
        }
    }

    private func correction(_ fixture: CompareReaderFixture) -> PageCorrection? {
        cell(fixture)?.correction(forSide: .left)
    }

    /// The same but for rounding: a pair is kept low to high, and its correction the other way is worked out from that.
    private func expectCorrection(
        _ fit: PageFit,
        anchorAspect: Double = 80.0 / 120.0,
        in fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) throws {
        let got = try #require(correction(fixture), sourceLocation: location)
        let apart = [
            got.fit.s - fit.s, got.fit.dx - fit.dx, got.fit.dy - fit.dy, got.anchorAspect - anchorAspect,
        ]
        #expect(
            apart.allSatisfy { abs($0) < 1e-9 },
            "got \(got), wanted \(fit) by \(anchorAspect)",
            sourceLocation: location
        )
    }

    /// Checks where the art of the page in view is painted. By the design it is `fit.s` times as high as the read
    /// page's art is in the same box, and off the centre by the shift, in the read page's heights.
    private func expectArt(
        of edition: String,
        linedUpWith read: String,
        by fit: PageFit = PageFit(s: 1, dx: 0, dy: 0, aspectA: nil),
        on screen: CGSize = phone,
        in fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) throws {
        let readSize = try #require(Self.sizes[read], sourceLocation: location)
        let size = try #require(Self.sizes[edition], sourceLocation: location)
        let readHeight = min(screen.height, screen.width * readSize.height / readSize.width)
        let height = readHeight * fit.s
        let width = height * size.width / size.height
        let wanted = CGRect(
            x: screen.width / 2 - fit.dx * readHeight - width / 2,
            y: screen.height / 2 - fit.dy * readHeight - height / 2,
            width: width,
            height: height
        )
        let got = try #require(cell(fixture)?.artFrame(forSide: .left), sourceLocation: location)
        let apart = [
            got.minX - wanted.minX, got.minY - wanted.minY, got.width - wanted.width, got.height - wanted.height,
        ]
        #expect(apart.allSatisfy { abs($0) < 0.01 }, "got \(got), wanted \(wanted)", sourceLocation: location)
    }

    /// Time for anything that should not happen to do so.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    // MARK: - Which page is lined up, and with which

    @Test func aFlippedPageIsDrawnLinedUp() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, in: fixture)

        let job = try #require(held.jobs.first)
        #expect(held.jobs.count == 1)
        #expect(job.a.pageIndex == 3)
        #expect(job.b.pageIndex == 4)
        // Both pages are at hand, so neither is fetched again to be measured.
        #expect(job.a.decoded()?.width == 80)
        #expect(job.b.decoded()?.width == 90)
    }

    @Test func theReadPageIsPlainBeforeAndAfterFlippingBack() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        measureAnotherPage()
        #expect(correction(fixture) == nil)
        try expectArt(of: "raw", linedUpWith: "raw", in: fixture)

        try await flipToEnglish(fixture)
        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(3, of: "raw", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "raw", linedUpWith: "raw", in: fixture)
        #expect(held.started.count == 1)
    }

    @Test func aThirdEditionLinesUpWithThePageReadBeforeTheFlips() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        fixture.controller.switchEdition(to: "fr")
        let third = PageMeasurement.matched(score: 0.8, s: 0.95, dx: -0.01, dy: 0.04, aspectA: 0.5, aspectB: 0.7)
        try await held.end(pair(("raw", 3), ("fr", 3)), .success(third))
        try await waitForPage(3, of: "fr", in: fixture)
        let fit = PageFit(s: 0.95, dx: -0.01, dy: 0.04, aspectA: 0.5)
        try expectCorrection(fit, in: fixture)
        try expectArt(of: "fr", linedUpWith: "raw", by: fit, in: fixture)
        // Making a provider can open an archive, so measuring makes none that flipping has made.
        #expect(fixture.providersMade.keys == ["raw", "en", "fr"])
    }

    /// Raw page 6 lands on an English page whose own counterpart is raw page 7, so flipping back shows that one.
    @Test func thePageAFlipBackLandsOnIsTheOneRead() async throws {
        let fixture = try await reader(at: 6, workDetail: Self.detail(lastThree: "7-9"))
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "en")
        try await waitForPage(7, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(7, of: "raw", in: fixture)
        #expect(correction(fixture) == nil)
        #expect(held.started.isEmpty)

        fixture.controller.switchEdition(to: "en")
        try await held.end(pair(("raw", 7), ("en", 7)), .success(matched))
        try await waitForPage(7, of: "en", in: fixture)
        try expectCorrection(matchedFit, in: fixture)
    }

    @Test func aTurnAfterAFlipDrawsPlainPages() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        try await waitForPage(5, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "en", linedUpWith: "en", in: fixture)

        // The edition turned in is now the one read, and the page flipped to lines up with it.
        fixture.controller.switchEdition(to: "raw")
        try await held.end(pair(("en", 5), ("raw", 4)), .success(matched))
        try await waitForPage(4, of: "raw", in: fixture)
        try expectCorrection(matchedFit, anchorAspect: 90.0 / 120.0, in: fixture)
    }

    @Test func aPageTurnedBackToAfterAFlipIsPlain() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)
        let flipped = try #require(cell(fixture))

        try await turnOn(fixture, to: 5)
        // The collection view can keep the cell, and show it again without asking for its page.
        try #require(flipped.pages == [4])
        fixture.controller.collectionView(
            fixture.collectionView,
            willDisplay: flipped,
            forItemAt: IndexPath(item: 4, section: 0)
        )
        #expect(flipped.correction(forSide: .left) == nil)
        fixture.controller.stepBackward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        try await waitForPage(4, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "en", linedUpWith: "en", in: fixture)
    }

    /// Swiped back in, the page is drawn plain while the other one is still the reader's, and is then the one read.
    @Test func aPageSwipedBackToAfterAFlipIsTheOneRead() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        try await turnOn(fixture, to: 5)
        fixture.collectionView.contentOffset.x = Self.phone.width * 4
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 5)
        fixture.controller.scrollViewDidEndDecelerating(fixture.collectionView)
        try await waitForPage(4, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "en", linedUpWith: "en", in: fixture)

        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(3, of: "raw", in: fixture)
        let s = matchedFit.s
        let turnedRound = PageFit(s: 1 / s, dx: -matchedFit.dx / s, dy: -matchedFit.dy / s, aspectA: nil)
        try expectCorrection(turnedRound, anchorAspect: 90.0 / 120.0, in: fixture)
    }

    /// The page has not left the screen, where it must not move, so it still stands for the page read before the flip.
    @Test func aPageTurnedBackToBeforeItHasSlidAwayIsStillLinedUp() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)
        let flipped = try #require(cell(fixture))

        fixture.controller.stepForward(animated: true)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 5)
        fixture.controller.stepBackward(animated: true)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 4)
        #expect(cell(fixture) === flipped)
        try expectCorrection(matchedFit, in: fixture)

        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(3, of: "raw", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "raw", linedUpWith: "raw", in: fixture)
    }

    /// Nor has it while the turn cover shows it, in place of a page that is still loading.
    @Test func aPageTurnedStraightBackToFromOneStillLoadingIsStillLinedUp() async throws {
        let providers = Self.providers()
        providers["en"]?.hold([5])
        let fixture = try await reader(providers: providers)
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 5)
        try #require(fixture.controller.turnCover?.pages == [4])
        fixture.controller.stepBackward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        try await waitForPage(4, of: "en", in: fixture)
        #expect(fixture.controller.turnCover == nil)
        try expectCorrection(matchedFit, in: fixture)
        try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, in: fixture)

        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(3, of: "raw", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "raw", linedUpWith: "raw", in: fixture)
    }

    /// The page number stays the same, so only the edition tells one place from the other.
    @Test func aPlaceTakenFromAnotherDeviceAfterAFlipIsPlain() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "fr")
        try await held.end(pair(("raw", 3), ("fr", 3)), .success(matched))
        try await waitForPage(3, of: "fr", in: fixture)
        #expect(correction(fixture) != nil)

        fixture.controller.applyReconciledPosition(editionKey: "en", pageIndex: 3)
        fixture.collectionView.layoutIfNeeded()
        try await waitForPage(3, of: "en", in: fixture)
        #expect(correction(fixture) == nil)

        // It is now the page read.
        fixture.controller.switchEdition(to: "raw")
        try await held.end(pair(("en", 3), ("raw", 2)), .success(matched))
        try await waitForPage(2, of: "raw", in: fixture)
        try expectCorrection(matchedFit, anchorAspect: 90.0 / 120.0, in: fixture)
    }

    @Test func aChangeOfLayoutAfterAFlipDrawsPlainPages() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        for mode in [PageLayoutMode.vertical, .single] {
            fixture.controller.setLayoutMode(mode)
            fixture.collectionView.layoutIfNeeded()
            try await waitForPage(4, of: "en", in: fixture)
            #expect(correction(fixture) == nil, "in \(mode)")
        }
    }

    /// Beside a companion the flipped page is the one read, and what it was lined up with is forgotten. Here the
    /// companion on the left is drawn just as the flip drew its page there.
    @Test func aChangeOfLayoutLeavesNothingOfAFlipBehind() async throws {
        let fixture = try await reader(
            providers: Self.providers(sizes: ["en": [4: CGSize(width: 80, height: 120)]]),
            viewport: CGSize(width: 1024, height: 768),
            readingDirection: .rtl
        )
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "en")
        let same = PageMeasurement.matched(
            score: 0.9, s: 1, dx: 0, dy: 0, aspectA: 80.0 / 120.0, aspectB: 80.0 / 120.0
        )
        try await held.end(pair(("raw", 3), ("en", 4)), .success(same))
        try await waitForPage(4, of: "en", in: fixture)
        let drawn = try #require(correction(fixture))
        #expect(fixture.controller.flipAnchor == .init(editionKey: "raw", page: 3))

        fixture.controller.setLayoutMode(.compare)
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the companion is lined up") { correction(fixture) == drawn }
        #expect(fixture.controller.flipAnchor == nil)

        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        fixture.collectionView.contentOffset.x += 1024
        fixture.collectionView.layoutIfNeeded()
        let swipedTo = try #require(fixture.cell(forActivePage: 4))
        try await waitUntil("the companion is back in view") { swipedTo.correction(forSide: .left) == drawn }
        fixture.controller.scrollViewDidEndDecelerating(fixture.collectionView)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 4)
        #expect(fixture.controller.flipAnchor == nil)
    }

    /// The collection view can fill the cell again while a window turns, inside the animation that turns it.
    @Test func aLinedUpPageDoesNotSlideIntoPlaceWhileTheWindowTurns() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)
        let filled = try #require(cell(fixture)).configurationToken

        let probe = UIView()
        fixture.window.addSubview(probe)
        UIView.animate(withDuration: 60) {
            probe.transform = CGAffineTransform(scaleX: 2, y: 2)
            fixture.collectionView.reloadData()
            fixture.resizeWindow(to: Self.phoneSideways)
        }
        // Without these two there is nothing to see here.
        try #require(Self.transformAnimations(of: probe).isEmpty == false)
        let turned = try #require(cell(fixture))
        try #require(turned.configurationToken != filled)
        try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, on: Self.phoneSideways, in: fixture)

        let page = try #require(Self.pageViews(in: turned.contentView).first)
        #expect(Self.transformAnimations(of: page) == [])
    }

    /// A cell that is kept is laid out for the new size inside that animation.
    @Test func aLinedUpPageTurnsWithTheWindowFromWhereItWas() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)
        let kept = try #require(cell(fixture))
        let page = try #require(Self.pageViews(in: kept.contentView).first)
        let linedUp = page.transform
        try #require(!linedUp.isIdentity)

        UIView.animate(withDuration: 60) {
            fixture.resizeWindow(to: Self.phoneSideways)
        }
        #expect(cell(fixture) === kept)
        try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, on: Self.phoneSideways, in: fixture)
        Self.expectTransform(try Self.transformAtStart(of: page), linedUp)
    }

    static func transformAnimations(of view: UIView) -> [String] {
        (view.layer.animationKeys() ?? []).filter { $0.hasPrefix("transform") }
    }

    /// Where the one animation of its transform starts a view. More than one would lead it through another place.
    static func transformAtStart(of view: UIView) throws -> CGAffineTransform {
        let keys = transformAnimations(of: view)
        try #require(keys.count == 1, "\(keys)")
        let animation = try #require(view.layer.animation(forKey: keys[0]) as? CABasicAnimation)
        let from = try #require(animation.fromValue as? NSValue).caTransform3DValue
        return view.transform.concatenating(CATransform3DGetAffineTransform(from))
    }

    static func expectTransform(
        _ got: CGAffineTransform,
        _ wanted: CGAffineTransform,
        at location: SourceLocation = #_sourceLocation
    ) {
        let apart = [got.a - wanted.a, got.d - wanted.d, got.tx - wanted.tx, got.ty - wanted.ty]
        #expect(apart.allSatisfy { abs($0) < 0.01 }, "got \(got), wanted \(wanted)", sourceLocation: location)
    }

    static func pageViews(in view: UIView) -> [UIImageView] {
        // A spinner draws itself with an image view of its own.
        view.subviews.filter { !($0 is UIActivityIndicatorView) }.flatMap { subview in
            [subview as? UIImageView].compactMap { $0 }.filter { $0.image != nil } + pageViews(in: subview)
        }
    }

    // MARK: - Waiting

    @Test func theWaitAndTheRapidPressAreTheDesigns() throws {
        let fixture = try open(pageMeasurer: nil)
        defer { fixture.tearDown() }
        #expect(fixture.controller.waitCap == .milliseconds(500))
        #expect(fixture.controller.rapidPress == .milliseconds(350))
    }

    @Test func aFlipWaitsForItsMeasurement() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "en")
        try await waitUntil("the pair is being measured") { !held.started.isEmpty }
        try await settle()
        #expect(fixture.controller.currentSnapshot.editionKey == "raw")
        #expect(fixture.controller.currentSnapshot.isSwappingEdition)
        try expectArt(of: "raw", linedUpWith: "raw", in: fixture)

        try await held.end(pair(("raw", 3), ("en", 4)), .success(matched))
        try await waitForPage(4, of: "en", in: fixture)
        try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, in: fixture)
    }

    @Test func aFlipDoesNotWaitPastTheCap() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        measureAnotherPage()
        let pair = pair(("raw", 3), ("en", 4))
        let measurer = try #require(fixture.controller.pageMeasurer)
        let job = try #require(fixture.controller.matchJob(
            for: pair,
            anchor: .init(editionKey: "raw", page: 3),
            shown: .init(editionKey: "en", page: 4)
        ))
        // Only a pair in hand goes on being measured after the cap, and a busy machine can take longer than that to
        // start one.
        let asked = Task { await measurer.ensure(job, for: fixture.controller, upTo: .seconds(3600)) }
        defer { asked.cancel() }
        try await waitUntil("the pair is being measured") { held.started == [pair] }

        fixture.controller.waitCap = .milliseconds(100)
        fixture.controller.switchEdition(to: "en")
        try await waitForPage(4, of: "en", in: fixture)
        try expectCorrection(typicalFit, in: fixture)
        try expectArt(of: "en", linedUpWith: "raw", by: typicalFit, in: fixture)

        try await held.end(pair, .success(matched))
        try await waitUntil("the measurement is kept") { cache.measurement(for: pair) != nil }
        try expectCorrection(typicalFit, in: fixture)
        // The page stays in view while its cell is filled again.
        fixture.controller.setReadingDirection(.rtl)
        fixture.collectionView.layoutIfNeeded()
        try expectCorrection(typicalFit, in: fixture)

        // The next flip is a new drawing of the page.
        fixture.controller.switchEdition(to: "raw")
        try await waitForPage(3, of: "raw", in: fixture)
        fixture.controller.switchEdition(to: "en")
        try await waitForPage(4, of: "en", in: fixture)
        try expectCorrection(matchedFit, in: fixture)
    }

    /// Rapid by the time of the press: how long the page then takes to load does not make it less so.
    @Test func aFlipRightAfterATurnDoesNotWait() async throws {
        let providers = Self.providers()
        let fixture = try await reader(providers: providers)
        defer { fixture.tearDown() }
        measureAnotherPage()
        providers["en"]?.hold([5])
        fixture.controller.rapidPress = .seconds(3600)
        fixture.controller.stepForward(animated: false)
        // The correction needs the shape of the page read.
        try await waitForPage(4, of: "raw", in: fixture)
        fixture.controller.switchEdition(to: "en")
        fixture.controller.rapidPress = .zero
        providers["en"]?.release([5])
        try await waitForPage(5, of: "en", in: fixture)
        try expectCorrection(PageFit(s: typicalFit.s, dx: 0, dy: 0, aspectA: nil), in: fixture)

        // A change of edition is as recent a change as a turn.
        fixture.controller.rapidPress = .seconds(3600)
        fixture.controller.switchEdition(to: "fr")
        try await waitForPage(4, of: "fr", in: fixture)
        #expect(held.started.isEmpty)
    }

    /// Opening a downloaded archive takes time of its own, which must not make the press less rapid.
    @Test func aPressIsAsRapidAsItWasBeforeTheOtherEditionIsOpened() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        let (controller, providers) = (fixture.controller, fixture.providers)
        controller.updateConfiguration(
            editions: Self.editions,
            workDetail: Self.detail(),
            providerFactory: { [weak controller] edition in
                controller?.rapidPress = .zero
                return providers[edition.key]
            },
            editionMapper: nil,
            onProgressChange: nil
        )
        controller.rapidPress = .seconds(3600)
        controller.stepForward(animated: false)
        controller.switchEdition(to: "en")
        #expect(controller.rapidPress == .zero)
        try await waitForPage(5, of: "en", in: fixture)
        #expect(held.started.isEmpty)
    }

    @Test func aPageTurnedToWhileAFlipWaitsIsKept() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "en")
        let first = pair(("raw", 3), ("en", 4))
        try await waitUntil("the first pair is being measured") { held.started == [first] }
        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        try await held.end(first, .success(matched))

        let second = PageMeasurement.matched(score: 0.8, s: 0.9, dx: 0, dy: 0.01, aspectA: 0.5, aspectB: 0.75)
        try await held.end(pair(("raw", 4), ("en", 5)), .success(second))
        try await waitForPage(5, of: "en", in: fixture)
        try expectCorrection(PageFit(s: 0.9, dx: 0, dy: 0.01, aspectA: 0.5), in: fixture)
        #expect(fixture.savedProgress.entries.map(\.editionKey) == ["raw", "en"])
        #expect(fixture.savedProgress.entries.map(\.pageIndex) == [4, 5])
    }

    /// The cap is the whole flip's, however many pages the reader turns meanwhile.
    @Test func aTurnWhileAFlipWaitsDoesNotMakeItWaitAgain() async throws {
        let providers = Self.providers()
        let fixture = try await reader(providers: providers)
        defer { fixture.tearDown() }
        providers["en"]?.hold([5])
        fixture.controller.waitCap = .seconds(2)
        fixture.controller.switchEdition(to: "en")
        let first = pair(("raw", 3), ("en", 4))
        try await waitUntil("the first pair is being measured") { held.started == [first] }
        fixture.controller.stepForward(animated: false)
        try await waitUntil("the wait is over") { providers["en"]?.requestedPages.contains(5) == true }
        try await held.end(first, .success(matched))
        try await waitUntil("the first pair is kept") { cache.measurement(for: first) != nil }

        providers["en"]?.release([5])
        try await waitForPage(5, of: "en", in: fixture)
        #expect(held.started == [first])
    }

    @Test func aFlipTakenBackWhileItWaitsIsNotMade() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        fixture.controller.switchEdition(to: "en")
        try await waitUntil("the pair is being measured") { !held.started.isEmpty }
        fixture.controller.switchEdition(to: "raw")
        try await settle()
        #expect(fixture.controller.currentSnapshot.editionKey == "raw")
        #expect(!fixture.controller.currentSnapshot.isSwappingEdition)
        #expect(fixture.savedProgress.entries.isEmpty)
        try await held.end(pair(("raw", 3), ("en", 4)), .success(matched))
    }

    // MARK: - What is left as it is

    enum PlainPage: CaseIterable {
        case gap, readSpread, shownSpread, readWidePage, shownWidePage
    }

    @Test(arguments: PlainPage.allCases)
    func aGapASpreadAndAWidePageAreDrawnAsToday(_ kind: PlainPage) async throws {
        var detail = Self.detail()
        var changed: [String: [Int: CGSize]] = [:]
        switch kind {
        case .gap:
            break
        case .readSpread:
            detail = Self.detail(spreads: ["raw": [3]], firstSix: [
                TaiyakuRunEntry(a: "0-2", b: "1-3"),
                TaiyakuRunEntry(a: "3R", b: "4"),
                TaiyakuRunEntry(a: "3L", b: nil),
                TaiyakuRunEntry(a: "4-5", b: "5-6"),
            ])
        case .shownSpread:
            detail = Self.detail(spreads: ["en": [4]], firstSix: [
                TaiyakuRunEntry(a: "0-2", b: "1-3"),
                TaiyakuRunEntry(a: "3", b: "4R"),
                TaiyakuRunEntry(a: "4-5", b: "5-6"),
            ])
        case .readWidePage:
            changed = ["raw": [3: Self.wide]]
        case .shownWidePage:
            changed = ["en": [4: Self.wide]]
        }
        let fixture = try await reader(
            at: kind == .gap ? 6 : 3,
            providers: Self.providers(sizes: changed),
            workDetail: detail
        )
        defer { fixture.tearDown() }
        // The files have a correction to offer, and these pages are still drawn without one.
        measureAnotherPage()

        fixture.controller.switchEdition(to: "en")
        try await waitForPage(kind == .gap ? 7 : 4, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        #expect(held.started.isEmpty)
    }

    /// The page cache reports the size of what it decodes in its own time, which can be after the flip has the page.
    @Test func aWidePageIsKnownForOneByWhatTheFlipDecoded() async throws {
        let prefetchCache = PagePrefetchCache()
        let fixture = try await reader(
            providers: Self.providers(sizes: ["en": [4: Self.wide]]),
            prefetchCache: prefetchCache
        )
        defer { fixture.tearDown() }
        await prefetchCache.setDimensionsHandler(nil)

        fixture.controller.switchEdition(to: "en")
        try await waitForPage(4, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        #expect(held.started.isEmpty)
    }

    @Test(arguments: [PageLayoutMode.doubleSpread, .vertical])
    func doubleSpreadAndVerticalNeitherWaitNorCorrect(_ mode: PageLayoutMode) async throws {
        let fixture = try await reader(layoutMode: mode)
        defer { fixture.tearDown() }
        measureAnotherPage()

        fixture.controller.switchEdition(to: "en")
        try await waitForPage(4, of: "en", in: fixture)
        let shown = try #require(cell(fixture))
        #expect(shown.correction(forSide: .left) == nil)
        #expect(shown.correction(forSide: .right) == nil)
        #expect(held.started.isEmpty)
    }

    @Test func aLinedUpPageStaysLinedUpAfterTheWindowIsResized() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        for screen in [Self.phoneSideways, Self.phone] {
            fixture.resizeWindow(to: screen)
            try await waitForPage(4, of: "en", in: fixture)
            try expectArt(of: "en", linedUpWith: "raw", by: matchedFit, on: screen, in: fixture)
        }
    }

    @Test func withoutAMeasurerAFlipIsAsToday() async throws {
        let providers = Self.providers()
        let fixture = try open(providers: providers, pageMeasurer: nil)
        defer { fixture.tearDown() }
        let raw = try #require(providers["raw"])
        let en = try #require(providers["en"])
        try await waitForPage(3, of: "raw", in: fixture)
        try await waitUntil("the pages about it are fetched") { raw.requestedPages == Set(0...6) }

        fixture.controller.switchEdition(to: "en")
        try await waitForPage(4, of: "en", in: fixture)
        #expect(correction(fixture) == nil)
        try expectArt(of: "en", linedUpWith: "en", in: fixture)
        try await waitUntil("the pages about the new one are fetched") { en.requestedPages == Set(1...7) }
        try await settle()
        #expect(raw.requestLog.sorted() == Array(0...6))
        #expect(en.requestLog.sorted() == Array(1...7))
        #expect(providers["fr"]?.requestLog.isEmpty == true)
        #expect(fixture.providersMade.keys == ["raw", "en"])
    }

    // MARK: - What a correction is made of

    /// A page that has not loaded has no shape of its own yet.
    @Test func theReadPagesShapeIsTheMeasurementsUntilItHasLoaded() async throws {
        struct Unavailable: Error {}
        let providers = Self.providers()
        providers["raw"]?.fail(pages: [3, 5], with: Unavailable())
        let fixture = try open(
            providers: providers,
            pageMeasurer: PageMeasurer(cache: cache, measure: held.measure)
        )
        defer { fixture.tearDown() }
        fixture.controller.waitCap = .seconds(3600)
        fixture.controller.rapidPress = .zero
        try await waitUntil("the read page has failed") { cell(fixture)?.showsError == true }
        // `matched` has the shape its measuring found.
        try await flipToEnglish(fixture, anchorAspect: 0.5)

        // The files' typical correction holds no page's shape.
        let another = try open(
            at: 5,
            providers: providers,
            pageMeasurer: PageMeasurer(cache: cache, measure: held.measure)
        )
        defer { another.tearDown() }
        another.controller.waitCap = .zero
        try await waitUntil("the read page has failed") { cell(another)?.showsError == true }
        another.controller.switchEdition(to: "en")
        try await waitForPage(6, of: "en", in: another)
        #expect(cache.fit(for: pair(("raw", 5), ("en", 6))) != nil)
        #expect(correction(another) == nil)
    }

    enum Opening: CaseIterable {
        case withBoth, beforeTheDetail, beforeTheMeasurer
    }

    /// A flip takes its typical correction from memory, so what earlier sessions measured has to be there by then.
    @Test(arguments: Opening.allCases)
    func earlierMeasurementsAreReadAsTheReaderOpens(_ opening: Opening) async throws {
        let earlier = pair(("raw", 5), ("en", 6))
        let cache = PageMatchCache(store: FakeStore(holding: [earlier.aIsLow ? earlier : earlier.inverted: matched]))
        let measurer = PageMeasurer(cache: cache, measure: held.measure)
        let fixture = try open(
            workDetail: opening == .beforeTheDetail ? nil : Self.detail(),
            pageMeasurer: opening == .beforeTheMeasurer ? nil : measurer
        )
        defer { fixture.tearDown() }
        switch opening {
        case .withBoth:
            break
        case .beforeTheDetail:
            fixture.controller.updateConfiguration(
                editions: Self.editions,
                workDetail: Self.detail(),
                providerFactory: { fixture.providers[$0.key] },
                editionMapper: nil,
                onProgressChange: nil
            )
        case .beforeTheMeasurer:
            fixture.controller.pageMeasurer = measurer
        }
        try await waitUntil("the store has been read") { cache.fit(for: earlier) != nil }
    }

    /// The first flip is most likely at the page the reader opens at, and the raw edition's pages are in two files.
    @Test(arguments: [(page: 1, shown: 2), (page: 3, shown: 4)])
    func theOpeningPagesFilesAreReadFirstAndNoneOnceTheReaderCloses(page: Int, shown: Int) async throws {
        let store = FakeStore(
            holding: Dictionary(uniqueKeysWithValues: [
                pair(("raw", 1), ("en", 2)), pair(("raw", 3), ("en", 4)), pair(("raw", 3), ("fr", 3)),
            ].map { ($0.aIsLow ? $0 : $0.inverted, matched) }),
            readsWait: true
        )
        let cache = PageMatchCache(store: store)
        let opening = pair(("raw", page), ("en", shown))
        let fixture = try open(at: page, pageMeasurer: PageMeasurer(cache: cache, measure: held.measure))
        defer { fixture.tearDown() }
        try await waitUntil("the store is being read") { store.seen.loads == 1 }
        fixture.controller.cancelAllWork()
        store.letRead()
        try await waitUntil("the first pair of files is in") { cache.measurement(for: opening) != nil }

        // SwiftUI can still pass a closed reader what has changed.
        let later = FakeStore()
        fixture.controller.pageMeasurer = PageMeasurer(cache: PageMatchCache(store: later), measure: held.measure)
        try await settle()
        #expect(store.seen.read == [PageMatchFiles(opening)])
        #expect(later.seen.asked + later.seen.loads == 0)
    }

    enum Update: CaseIterable {
        case ofNothing, ofTheDetail, ofTheEditions
    }

    /// Passes the reader's configuration again, as SwiftUI does, with other providers from here on.
    private func configure(
        _ fixture: CompareReaderFixture,
        editions: [Edition],
        workDetail: TaiyakuWorkDetail,
        providers: [String: StripProvider],
        made: CompareReaderFixture.ProviderRecorder
    ) {
        fixture.controller.updateConfiguration(
            editions: editions,
            workDetail: workDetail,
            providerFactory: { edition in
                made.keys.append(edition.key)
                return providers[edition.key]
            },
            editionMapper: nil,
            onProgressChange: nil
        )
    }

    /// SwiftUI passes the configuration again at every change of state, in the middle of a flip too, and making a
    /// provider can open an archive.
    @Test(arguments: Update.allCases)
    func measuringKeepsItsProvidersUntilTheVolumeChanges(_ update: Update) async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)

        let editions = update == .ofTheEditions ? Self.renamedEditions : Self.editions
        let detail = Self.detail(spreads: update == .ofTheDetail ? ["fr": [9]] : [:])
        let later = Self.providers()
        later["fr"]?.hold([3])
        let made = CompareReaderFixture.ProviderRecorder()
        configure(fixture, editions: editions, workDetail: detail, providers: later, made: made)
        fixture.controller.switchEdition(to: "fr")
        configure(fixture, editions: editions, workDetail: detail, providers: later, made: made)
        later["fr"]?.release([3])
        try await waitUntil("the pair is being measured") { held.jobs.count == 2 }

        // The flip makes the French one, and measuring takes it from there.
        #expect(made.keys == (update == .ofNothing ? ["fr"] : ["fr", "raw"]))
        let raw = update == .ofNothing ? fixture.providers["raw"] : later["raw"]
        #expect(held.jobs.last?.a.provider as? StripProvider === raw)
        #expect(held.jobs.last?.b.provider as? StripProvider === later["fr"])
        try await held.end(pair(("raw", 3), ("fr", 3)), .success(matched))
        try await waitForPage(3, of: "fr", in: fixture)
    }

    /// The flip that did not wait left the read edition behind it, and the next one measures its page.
    @Test func measuringAfterARapidFlipOpensNoEditionAgain() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        fixture.controller.rapidPress = .seconds(3600)
        fixture.controller.stepForward(animated: false)
        try await waitForPage(4, of: "raw", in: fixture)
        fixture.controller.switchEdition(to: "en")
        try await waitForPage(5, of: "en", in: fixture)
        #expect(held.started.isEmpty)

        fixture.controller.rapidPress = .zero
        fixture.controller.switchEdition(to: "fr")
        try await held.end(pair(("raw", 4), ("fr", 4)), .success(matched))
        try await waitForPage(4, of: "fr", in: fixture)
        try expectCorrection(matchedFit, in: fixture)
        #expect(fixture.providersMade.keys == ["raw", "en", "fr"])
    }

    @Test func aPairAlreadyMeasuredOpensNoEditionToMeasureIt() async throws {
        let fixture = try await reader()
        defer { fixture.tearDown() }
        try await flipToEnglish(fixture)
        cache.put(matched, for: pair(("raw", 3), ("fr", 3)))
        let made = CompareReaderFixture.ProviderRecorder()
        // Other editions, so none of the providers measuring had is left.
        configure(
            fixture,
            editions: Self.renamedEditions,
            workDetail: Self.detail(),
            providers: Self.providers(),
            made: made
        )

        fixture.controller.switchEdition(to: "fr")
        try await waitForPage(3, of: "fr", in: fixture)
        try expectCorrection(matchedFit, in: fixture)
        #expect(made.keys == ["fr"])
        #expect(held.started.count == 1)
    }

    @Test func measuringInCompareTakesTheProvidersTheReaderHas() throws {
        let fixture = try open(
            viewport: CGSize(width: 1024, height: 768),
            layoutMode: .compare,
            pageMeasurer: PageMeasurer(cache: cache, measure: held.measure)
        )
        defer { fixture.tearDown() }
        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.companionEditionKey == "en")
        let made = fixture.providersMade.keys

        let job = try #require(fixture.controller.matchJob(
            for: pair(("raw", 3), ("en", 4)),
            anchor: .init(editionKey: "raw", page: 3),
            shown: .init(editionKey: "en", page: 4)
        ))
        #expect(job.a.provider as? StripProvider === fixture.providers["raw"])
        #expect(job.b.provider as? StripProvider === fixture.providers["en"])
        #expect(fixture.providersMade.keys == made)

        // An edition the reader does not have open is opened once.
        for page in [3, 4] {
            let job = fixture.controller.matchJob(
                for: pair(("raw", page), ("fr", page)),
                anchor: .init(editionKey: "raw", page: page),
                shown: .init(editionKey: "fr", page: page)
            )
            #expect(job?.b.pageIndex == page)
            #expect(job?.b.provider as? StripProvider === fixture.providers["fr"])
        }
        #expect(fixture.providersMade.keys == made + ["fr"])
    }
}
#endif
