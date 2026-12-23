#if canImport(UIKit)
import CoreModels
import TaiyakuAPI
import Testing
import UIKit

@testable import ReaderEngine

/// Measuring the pages about the place the reader stays at: docs/superpowers/specs/2026-12-21-page-matching-design.md.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct MangaPageMatchAheadTests {
    /// Raw pages 0 to 5 are English pages 1 to 6 there, raw page 6 has no counterpart, and 7 to 9 are 8 to 10.
    private typealias Volume = MangaPageMatchFlipTests
    private nonisolated static let tablet = CGSize(width: 1024, height: 768)
    /// Longer than any test takes.
    private nonisolated static let never = Duration.seconds(3600)

    private let held = HeldMeasure()
    private let cache = PageMatchCache(store: nil)
    private let matched = PageMeasurement.matched(score: 0.9, s: 1.1, dx: 0.02, dy: -0.03, aspectA: 0.5, aspectB: 0.75)

    private func pair(_ read: Int, _ shown: Int, in edition: String = "en") -> PageMatchPair {
        PageMatchPair(a: Volume.ref("raw", read), b: Volume.ref(edition, shown))
    }

    private func measurer() -> PageMeasurer {
        PageMeasurer(cache: cache, measure: held.measure)
    }

    private func open(
        at page: Int = 3,
        companion: String = "en",
        providers: [String: StripProvider] = Volume.providers(),
        omitting omitted: Set<String> = [],
        workDetail: TaiyakuWorkDetail? = Volume.detail(),
        layoutMode: PageLayoutMode = .single,
        prefetchCache: PagePrefetchCache? = nil,
        pageMeasurer: PageMeasurer?,
        rest: Duration? = .zero,
        notificationCenter: NotificationCenter = .default
    ) throws -> CompareReaderFixture {
        try CompareReaderFixture.make(
            editions: Volume.editions,
            providers: providers,
            workDetail: workDetail,
            initialCompanionEditionKey: companion,
            initialPage: page,
            viewport: layoutMode == .compare ? Self.tablet : Volume.phone,
            layoutMode: layoutMode,
            readingDirection: .ltr,
            omitProviderKeys: omitted,
            prefetchCache: prefetchCache,
            pageMeasurer: pageMeasurer,
            rest: rest,
            notificationCenter: notificationCenter
        )
    }

    private func waitForPage(
        _ page: Int,
        in fixture: CompareReaderFixture,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        try await waitUntil("page \(page) is shown", at: location) {
            fixture.controller.currentSnapshot.currentPageIndex == page
                && fixture.cell(forActivePage: page)?.image(forPage: page) != nil
        }
    }

    /// Time for anything that should not start to do so.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(150))
    }

    /// Answers the pairs in this order, each once it is started, and checks that nothing else ever is.
    private func expectMeasured(
        _ pairs: [PageMatchPair],
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        for pair in pairs {
            try await held.end(pair, .success(matched), at: location)
        }
        try await waitUntil("the last pair is kept", at: location) {
            pairs.last.map { cache.measurement(for: $0) != nil } ?? true
        }
        try await settle()
        #expect(held.started == pairs, sourceLocation: location)
    }

    // MARK: - What is measured, and when

    @Test func theRestIsTheDesigns() throws {
        let fixture = try open(pageMeasurer: nil, rest: nil)
        defer { fixture.tearDown() }
        #expect(fixture.controller.rest == .milliseconds(150))
    }

    @Test(arguments: [PageLayoutMode.single, .compare])
    func measuresThePlaceTheTwoAfterAndTheOneBefore(_ mode: PageLayoutMode) async throws {
        let fixture = try open(layoutMode: mode, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
        // Each edition is opened once, whether the reader or measuring needed it first.
        #expect(fixture.providersMade.keys == ["raw", "en"])
    }

    @Test func measuresAgainstTheCompanionTheReaderChose() async throws {
        let fixture = try open(companion: "fr", pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await expectMeasured([(3, 3), (4, 4), (5, 5), (2, 2)].map { pair($0, $1, in: "fr") })
    }

    @Test func pagesWithoutACounterpartAreLeftOut() async throws {
        let fixture = try open(at: 5, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await expectMeasured([pair(5, 6), pair(7, 8), pair(4, 5)])
    }

    @Test func turningQuicklyMeasuresOnlyWhereItStops() async throws {
        let fixture = try open(at: 0, pageMeasurer: measurer(), rest: Self.never)
        defer { fixture.tearDown() }
        try await waitForPage(0, in: fixture)

        // Rests that would be over at once, each ended by the next turn.
        fixture.controller.rest = .zero
        for _ in 0..<2 { fixture.controller.stepForward(animated: false) }
        fixture.controller.rest = Self.never
        fixture.controller.stepForward(animated: false)
        try await waitForPage(3, in: fixture)
        try await settle()
        #expect(held.started.isEmpty)

        fixture.controller.rest = .zero
        for _ in 0..<2 { fixture.controller.stepForward(animated: false) }
        try await expectMeasured([pair(5, 6), pair(7, 8), pair(4, 5)])
    }

    /// The reader waits for that page, whatever else is in: a companion can come before it.
    @Test(arguments: [PageLayoutMode.single, .compare])
    func nothingIsMeasuredUntilThePlaceShowsItsPage(_ mode: PageLayoutMode) async throws {
        let providers = Volume.providers()
        providers["raw"]?.hold([3])
        let fixture = try open(providers: providers, layoutMode: mode, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        // The pages about it are not asked for until it is in.
        try await waitUntil("the page is being loaded") { providers["raw"]?.requestedPages.contains(3) == true }
        if mode == .compare {
            try await waitUntil("its companion is in") { fixture.cell(forActivePage: 3)?.companion != nil }
        }
        try await settle()
        #expect(held.started.isEmpty)

        providers["raw"]?.release([3])
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
    }

    /// The reader waits for nothing more there, and the pages around it can still be lined up.
    @Test(arguments: [PageLayoutMode.single, .compare])
    func aPageThatCannotBeHadDoesNotKeepTheOthersFromBeingMeasured(_ mode: PageLayoutMode) async throws {
        struct Unavailable: Error {}
        let providers = Volume.providers()
        providers["raw"]?.fail(pages: [3], with: Unavailable())
        let fixture = try open(providers: providers, layoutMode: mode, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
        #expect(fixture.cell(forActivePage: 3)?.showsError(forPage: 3) == true)
    }

    @Test(arguments: [PageLayoutMode.doubleSpread, .vertical])
    func doubleSpreadAndVerticalMeasureNothing(_ mode: PageLayoutMode) async throws {
        let fixture = try open(layoutMode: mode, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await waitForPage(3, in: fixture)
        try await settle()
        #expect(held.started.isEmpty)
        #expect(fixture.providersMade.keys == ["raw"])

        fixture.controller.setLayoutMode(.single)
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
    }

    @Test(arguments: [PageLayoutMode.single, .compare])
    func aCompanionThatIsNotAvailableIsNotMeasured(_ mode: PageLayoutMode) async throws {
        let fixture = try open(omitting: ["en"], layoutMode: mode, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        let asked = fixture.providersMade.keys.filter { $0 == "en" }.count
        try await waitUntil("measuring has asked for the companion") {
            fixture.providersMade.keys.filter { $0 == "en" }.count > asked
        }
        try await settle()
        #expect(held.started.isEmpty)
    }

    /// Opening an edition can mean opening an archive.
    @Test func aPlaceAllMeasuredOpensNoOtherEdition() async throws {
        for (read, shown) in [(2, 3), (3, 4), (4, 5), (5, 6)] { cache.put(matched, for: pair(read, shown)) }
        let fixture = try open(pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await waitForPage(3, in: fixture)
        try await settle()
        #expect(held.started.isEmpty)
        #expect(fixture.providersMade.keys == ["raw"])
    }

    /// A place with nothing left to measure plans nothing, since an empty plan ends the wait of a flip under way.
    @Test func aPlaceAllMeasuredLeavesAFlipWaiting() async throws {
        for (read, shown) in [(2, 3), (3, 4), (4, 5), (5, 6)] { cache.put(matched, for: pair(read, shown)) }
        let providers = Volume.providers()
        providers["raw"]?.hold([3])
        let fixture = try open(providers: providers, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        fixture.controller.waitCap = Self.never
        fixture.controller.rapidPress = .zero
        fixture.controller.switchEdition(to: "fr")
        let french = pair(3, 3, in: "fr")
        try await waitUntil("the flip waits for its pair") { held.started == [french] }

        // Only now is the rest over.
        providers["raw"]?.release([3])
        try await waitForPage(3, in: fixture)
        try await settle()
        #expect(fixture.controller.currentSnapshot.editionKey == "raw")
        #expect(held.cancelled.isEmpty)

        fixture.controller.rest = Self.never
        try await held.end(french, .success(matched))
        try await waitUntil("the flip has gone on") {
            fixture.controller.currentSnapshot.editionKey == "fr"
                && fixture.cell(forActivePage: 3)?.image(forPage: 3) != nil
        }
        #expect(fixture.cell(forActivePage: 3)?.correction(forSide: .left) != nil)
    }

    enum Late: CaseIterable {
        case detail, measurer
    }

    /// The volume's detail comes from the server, which can answer after the first page is in view.
    @Test(arguments: Late.allCases)
    func theOpeningPlaceIsMeasuredOnceItCanBe(_ late: Late) async throws {
        let measurer = measurer()
        let fixture = try open(
            workDetail: late == .detail ? nil : Volume.detail(),
            pageMeasurer: late == .measurer ? nil : measurer
        )
        defer { fixture.tearDown() }
        try await waitForPage(3, in: fixture)
        try await settle()
        #expect(held.started.isEmpty)

        switch late {
        case .detail:
            fixture.controller.updateConfiguration(
                editions: Volume.editions,
                workDetail: Volume.detail(),
                providerFactory: { fixture.providers[$0.key] },
                editionMapper: nil,
                onProgressChange: nil
            )
        case .measurer:
            fixture.controller.pageMeasurer = measurer
        }
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
    }

    enum Unreadable: CaseIterable {
        case notAvailable, empty
    }

    /// Offline and without a download, say. Waiting for the page would keep the device from sleeping for as long as the
    /// reader is open.
    @Test(arguments: Late.allCases, Unreadable.allCases)
    func aReaderWithoutPagesWaitsForNone(_ late: Late, _ unreadable: Unreadable) async throws {
        let measurer = measurer()
        let empty = unreadable == .empty ? ["raw": StripProvider(sizes: [])] : [:]
        let providers = Volume.providers().merging(empty) { $1 }
        let omitted: Set<String> = unreadable == .notAvailable ? ["raw"] : []
        let fixture = try open(
            providers: providers,
            omitting: omitted,
            workDetail: late == .detail ? nil : Volume.detail(),
            pageMeasurer: late == .measurer ? nil : measurer
        )
        defer { fixture.tearDown() }
        func configure(omitting omitted: Set<String>) {
            fixture.controller.updateConfiguration(
                editions: Volume.editions,
                workDetail: Volume.detail(),
                providerFactory: { omitted.contains($0.key) ? nil : providers[$0.key] },
                editionMapper: nil,
                onProgressChange: nil
            )
        }
        switch late {
        case .detail: configure(omitting: omitted)
        case .measurer: fixture.controller.pageMeasurer = measurer
        }
        #expect(fixture.controller.restAtPlace == nil)

        guard unreadable == .notAvailable else { return }
        configure(omitting: [])
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
    }

    // MARK: - When it stops

    enum Leaving: CaseIterable {
        case aTurn, anotherLayout, anotherCompanion, matchingOff
    }

    /// Only the pair in hand is measured to its end.
    @Test(arguments: Leaving.allCases)
    func aPlaceLeftIsMeasuredNoFurther(_ leaving: Leaving) async throws {
        let fixture = try open(layoutMode: .compare, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await waitUntil("the first pair is being measured") { held.started == [pair(3, 4)] }

        fixture.controller.rest = Self.never
        switch leaving {
        case .aTurn: fixture.controller.stepForward(animated: false)
        case .anotherLayout: fixture.controller.setLayoutMode(.vertical)
        case .anotherCompanion: fixture.controller.setCompanionEdition(to: "fr")
        case .matchingOff: fixture.controller.pageMeasurer = nil
        }
        try await expectMeasured([pair(3, 4)])
        #expect(held.cancelled.isEmpty)
    }

    @Test func closingTheReaderStopsMeasuring() async throws {
        let prefetchCache = PagePrefetchCache()
        let fixture = try open(prefetchCache: prefetchCache, pageMeasurer: measurer())
        defer { fixture.tearDown() }
        try await waitUntil("the first pair is being measured") { held.started == [pair(3, 4)] }
        // The next page can still be shown once the reader has closed, so that only its closing keeps it unmeasured.
        try await waitUntil("the next page is at hand") {
            prefetchCache.cachedPage(editionKey: "raw", pageIndex: 4) != nil
        }

        fixture.controller.cancelAllWork()
        // The pair in hand fetches nothing more either.
        #expect(held.cancelled == [pair(3, 4)])
        try await held.end(pair(3, 4), .failure(CancellationError()))
        // Nor does a change of place that comes in late begin again.
        fixture.controller.stepForward(animated: false)
        try await waitForPage(4, in: fixture)
        try await settle()
        #expect(held.started == [pair(3, 4)])
    }

    /// An app that has left may be suspended at any moment, in the middle of a fetch too.
    @Test func leavingTheAppStopsMeasuringUntilTheReturn() async throws {
        let notificationCenter = NotificationCenter()
        let fixture = try open(pageMeasurer: measurer(), notificationCenter: notificationCenter)
        defer { fixture.tearDown() }
        try await waitUntil("the first pair is being measured") { held.started == [pair(3, 4)] }

        notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(held.cancelled == [pair(3, 4)])
        try await held.end(pair(3, 4), .failure(CancellationError()))
        // A place come to meanwhile waits for the return as well.
        fixture.controller.stepForward(animated: false)
        try await waitForPage(4, in: fixture)
        try await settle()
        #expect(held.started == [pair(3, 4)])

        notificationCenter.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        let place = [pair(4, 5), pair(5, 6), pair(3, 4)]
        for pair in place { try await held.end(pair, .success(matched)) }
        try await settle()
        #expect(held.started == [pair(3, 4)] + place)
    }

    /// The flip goes on without its pair, which is measured ahead once the app is back.
    @Test func aFlipWhosePageComesInOnceTheAppHasLeftStartsNothing() async throws {
        let notificationCenter = NotificationCenter()
        let providers = Volume.providers()
        providers["en"]?.hold([4])
        let fixture = try open(
            providers: providers,
            pageMeasurer: measurer(),
            rest: Self.never,
            notificationCenter: notificationCenter
        )
        defer { fixture.tearDown() }
        try await waitForPage(3, in: fixture)
        fixture.controller.waitCap = Self.never
        fixture.controller.rapidPress = .zero
        fixture.controller.switchEdition(to: "en")
        try await waitUntil("the page is asked for") { providers["en"]?.requestedPages.contains(4) == true }

        notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        providers["en"]?.release([4])
        try await waitUntil("the page is in and the flip has gone on, or waits for its pair") {
            fixture.controller.currentSnapshot.editionKey == "en" || !held.started.isEmpty
        }
        #expect(held.started.isEmpty)
        try await waitForPage(4, in: fixture)
    }

    /// The next volume's reader opens behind the one it follows, which closes only once the next one is in view.
    @Test func aReaderThatClosesLeavesTheNextOneItsPlace() async throws {
        let measurer = measurer()
        let closing = try open(pageMeasurer: measurer)
        defer { closing.tearDown() }
        try await waitUntil("the first reader's pair is being measured") { held.started == [pair(3, 4)] }
        closing.controller.rest = Self.never

        let next = try open(at: 8, pageMeasurer: measurer)
        defer { next.tearDown() }
        let plan = measurer.plans
        try await waitUntil("the next reader has planned its place") { measurer.plans > plan }
        closing.controller.cancelAllWork()
        #expect(held.cancelled.isEmpty)
        try await expectMeasured([pair(3, 4), pair(8, 9), pair(9, 10), pair(7, 8)])
    }

    enum Given: CaseIterable {
        case asItOpens, later
    }

    /// Cancel on "Opening …" closes the next volume's reader before its page is in, and the one before it is read on.
    @Test(arguments: Given.allCases)
    func aReaderThatHasAskedForNothingStopsNothingAsItCloses(_ given: Given) async throws {
        let measurer = measurer()
        let staying = try open(pageMeasurer: measurer)
        defer { staying.tearDown() }
        try await waitUntil("the first pair is being measured") { held.started == [pair(3, 4)] }

        let next = try open(at: 8, pageMeasurer: given == .later ? nil : measurer, rest: Self.never)
        defer { next.tearDown() }
        next.controller.pageMeasurer = measurer
        next.controller.cancelAllWork()
        #expect(held.cancelled.isEmpty)
        try await expectMeasured([pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)])
    }

    /// The next reader is in view for a moment before the one it follows has closed.
    @Test func aReaderThatClosesLeavesTheNextOneItsFlip() async throws {
        let measurer = measurer()
        let closing = try open(pageMeasurer: measurer)
        defer { closing.tearDown() }
        let place = [pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)]
        try await expectMeasured(place)

        // It has planned nothing of its own.
        let next = try open(pageMeasurer: measurer, rest: Self.never)
        defer { next.tearDown() }
        try await waitForPage(3, in: next)
        next.controller.waitCap = Self.never
        next.controller.rapidPress = .zero
        next.controller.switchEdition(to: "fr")
        let french = pair(3, 3, in: "fr")
        try await waitUntil("the flip waits for its pair") { held.started == place + [french] }

        closing.controller.cancelAllWork()
        #expect(held.cancelled.isEmpty)
        try await held.end(french, .success(matched))
        try await waitUntil("the flip has gone on") { next.controller.currentSnapshot.editionKey == "fr" }
        #expect(next.cell(forActivePage: 3)?.correction(forSide: .left) != nil)
    }

    /// Where every pair was measured before, a reader plans nothing, and a flip to a third edition still asks for its
    /// own. The reader before it has planned, and closes only once this one is in view.
    @Test(arguments: Given.allCases)
    func aReaderThatHasPlannedNothingStopsItsFlipAsItCloses(_ given: Given) async throws {
        let measurer = measurer()
        let first = try open(pageMeasurer: measurer)
        defer { first.tearDown() }
        let place = [pair(3, 4), pair(4, 5), pair(5, 6), pair(2, 3)]
        try await expectMeasured(place)

        let next = try open(pageMeasurer: given == .later ? nil : measurer, rest: Self.never)
        defer { next.tearDown() }
        next.controller.pageMeasurer = measurer
        first.controller.cancelAllWork()
        try await waitForPage(3, in: next)
        next.controller.waitCap = Self.never
        next.controller.rapidPress = .zero
        next.controller.switchEdition(to: "fr")
        let french = pair(3, 3, in: "fr")
        try await waitUntil("the flip waits for its pair") { held.started == place + [french] }
        // UIKit and SwiftUI each close a reader.
        first.controller.cancelAllWork()
        #expect(held.cancelled.isEmpty)

        next.controller.cancelAllWork()
        #expect(held.cancelled == [french])
        try await held.end(french, .failure(CancellationError()))
    }

    /// The measurer is the app's, and a page being fetched can take long.
    @Test func aReaderThatHasGoneIsNotHeldByItsMeasurer() async throws {
        let measurer = measurer()
        weak var reader: MangaReaderViewController?
        do {
            let fixture = try open(pageMeasurer: measurer)
            reader = fixture.controller
            try await waitUntil("the first pair is being measured") { held.started == [pair(3, 4)] }
            fixture.tearDown()
        }
        try await waitUntil("the reader has gone") { reader == nil }
        try await expectMeasured([pair(3, 4)])
    }
}
#endif
