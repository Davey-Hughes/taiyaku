import CoreModels
import Foundation
import TaiyakuAPI
import Testing
@testable import ReaderEngine
#if canImport(UIKit)
import UIKit
#endif

struct MangaCompareEngineTests {
    @Test func testKeyboardNavigationPolicyCompareMatchesSingleAndDoubleSpread() {
        let keys: [MangaNavigationKey] = [.leftArrow, .rightArrow, .space, .pageDown, .pageUp]
        for direction in [ReadingDirection.rtl, .ltr] {
            for key in keys {
                let compareStep = MangaKeyboardNavigationPolicy.step(
                    for: key,
                    readingDirection: direction,
                    layoutMode: .compare
                )
                let singleStep = MangaKeyboardNavigationPolicy.step(
                    for: key,
                    readingDirection: direction,
                    layoutMode: .single
                )
                let doubleStep = MangaKeyboardNavigationPolicy.step(
                    for: key,
                    readingDirection: direction,
                    layoutMode: .doubleSpread
                )
                #expect(compareStep == singleStep)
                #expect(compareStep == doubleStep)
            }
        }
    }
}

#if canImport(UIKit)
/// Drives the real reader controller in a window, on a volume with several editions.
@MainActor
struct CompareReaderFixture {
    let volume: Volume
    let editions: [Edition]
    let workDetail: TaiyakuWorkDetail?
    let providers: [String: StripProvider]
    let controller: MangaReaderViewController
    let window: UIWindow
    let collectionView: UICollectionView
    let savedProgress: ProgressRecorder
    let companionChanges: CompanionRecorder
    let initialFailures: FailureRecorder
    let providersMade: ProviderRecorder

    /// The edition of each provider the reader asked for, in turn.
    final class ProviderRecorder {
        var keys: [String] = []
    }

    final class ProgressRecorder {
        var entries: [ReadingProgress] = []
    }

    final class CompanionRecorder {
        var keys: [String] = []
    }

    final class FailureRecorder {
        var messages: [String] = []
    }

    static func makeEdition(key: String, label: String, pageCount: Int, isDefault: Bool = false) -> Edition {
        Edition(
            id: "v1:\(key)",
            key: key,
            label: label,
            pageCount: pageCount,
            isDefault: isDefault,
            mediaKind: .comic,
            volumeID: "v1"
        )
    }

    static func makeSidecarEdition(label: String, pageCount: Int) -> TaiyakuSidecarEdition {
        TaiyakuSidecarEdition(
            label: label,
            members: [TaiyakuMember(path: "\(label).cbz", sha256: "abc", pages: pageCount)],
            spreads: [],
            credits: [],
            book: false
        )
    }

    static func makeTwoEditionDetail(rawPages: Int = 4, enPages: Int = 4) -> TaiyakuWorkDetail {
        TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Vol 1", reading: .rtl),
            editions: [
                "raw": makeSidecarEdition(label: "Raw", pageCount: rawPages),
                "en": makeSidecarEdition(label: "English", pageCount: enPages),
            ],
            hub: "raw",
            alignments: [
                TaiyakuAlignment(
                    from: "raw",
                    to: "en",
                    runs: [
                        TaiyakuRunEntry(a: "0-0", b: "0-0"),
                        TaiyakuRunEntry(a: "1-1", b: nil),
                        TaiyakuRunEntry(a: "2-3", b: "1-2"),
                    ]
                ),
            ]
        )
    }

    static func makeThreeEditionDetail() -> TaiyakuWorkDetail {
        TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Vol 1", reading: .rtl),
            editions: [
                "raw": makeSidecarEdition(label: "Raw", pageCount: 4),
                "en": makeSidecarEdition(label: "English", pageCount: 4),
                "fr": makeSidecarEdition(label: "French", pageCount: 4),
            ],
            hub: "raw",
            alignments: [
                TaiyakuAlignment(
                    from: "raw",
                    to: "en",
                    runs: [
                        TaiyakuRunEntry(a: "0-0", b: "0-0"),
                        TaiyakuRunEntry(a: "1-1", b: nil),
                        TaiyakuRunEntry(a: "2-3", b: "1-2"),
                    ]
                ),
                TaiyakuAlignment(
                    from: "raw",
                    to: "fr",
                    runs: [
                        TaiyakuRunEntry(a: "0-3", b: "0-3"),
                    ]
                ),
            ]
        )
    }

    static func make(
        editions: [Edition],
        providers: [String: StripProvider],
        workDetail: TaiyakuWorkDetail?,
        initialEditionKey: String? = "raw",
        initialCompanionEditionKey: String? = nil,
        initialPage: Int = 0,
        viewport: CGSize = CGSize(width: 1024, height: 768),
        layoutMode: PageLayoutMode = .compare,
        readingDirection: ReadingDirection = .rtl,
        omitProviderKeys: Set<String> = [],
        prefetchCache: PagePrefetchCache? = nil,
        pageMeasurer: PageMeasurer? = nil,
        rest: Duration? = nil,
        notificationCenter: NotificationCenter = .default
    ) throws -> CompareReaderFixture {
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: editions)
        let savedProgress = ProgressRecorder()
        let companionChanges = CompanionRecorder()
        let initialFailures = FailureRecorder()
        let providersMade = ProviderRecorder()

        let controller = MangaReaderViewController(
            volume: volume,
            editions: editions,
            initialEditionKey: initialEditionKey,
            initialPage: initialPage,
            preferences: ReaderPreferences(readingDirection: readingDirection, layoutMode: layoutMode),
            workDetail: workDetail,
            providerFactory: { edition in
                providersMade.keys.append(edition.key)
                return omitProviderKeys.contains(edition.key) ? nil : providers[edition.key]
            },
            prefetchCache: prefetchCache,
            initialCompanionEditionKey: initialCompanionEditionKey,
            initialViewportWidth: Double(viewport.width),
            onCompanionEditionChange: { key in
                companionChanges.keys.append(key)
            },
            pageMeasurer: pageMeasurer
        )
        // Before the first page is laid out, which begins the first rest.
        if let rest { controller.rest = rest }
        controller.notificationCenter = notificationCenter
        controller.onProgressChange = { progress, _ in
            savedProgress.entries.append(progress)
        }
        controller.onInitialPageLoadFailure = { message in
            initialFailures.messages.append(message)
        }

        let window = UIWindow(frame: CGRect(origin: .zero, size: viewport))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()

        let collectionView = try #require(
            controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView
        )
        collectionView.layoutIfNeeded()

        return CompareReaderFixture(
            volume: volume,
            editions: editions,
            workDetail: workDetail,
            providers: providers,
            controller: controller,
            window: window,
            collectionView: collectionView,
            savedProgress: savedProgress,
            companionChanges: companionChanges,
            initialFailures: initialFailures,
            providersMade: providersMade
        )
    }

    func tearDown() {
        window.isHidden = true
        window.rootViewController = nil
    }

    func cell(forActivePage page: Int) -> MangaPageCell? {
        let snapshot = controller.currentSnapshot
        guard let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: page, in: snapshot.slots) else {
            return nil
        }
        let item = SpreadLayoutCalculator.displayIndex(
            forSlot: slotIdx,
            slotCount: snapshot.slots.count,
            direction: snapshot.readingDirection,
            mode: snapshot.layoutMode
        )
        return collectionView.cellForItem(at: IndexPath(item: item, section: 0)) as? MangaPageCell
    }

    func resizeWindow(to size: CGSize) {
        window.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        collectionView.layoutIfNeeded()
    }
}

@MainActor
struct MangaCompareEngineControllerTests {
    private static let pageSizes = Array(repeating: CGSize(width: 400, height: 600), count: 4)

    @Test func testTwoComicVolumeOpensInCompareModeWithCorrespondenceSlots() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        let snapshot = fixture.controller.currentSnapshot
        #expect(snapshot.layoutMode == .compare)
        #expect(snapshot.preferredLayoutMode == .compare)
        #expect(snapshot.isCompareAvailable)
        #expect(snapshot.companionEditionKey == "en")
        #expect(snapshot.companionEditionLabel == "English")
        #expect(snapshot.slots == [
            .compare(activePage: 0, companion: .aligned(pageIndex: 0, label: "English")),
            .compare(activePage: 1, companion: .gap(label: "English")),
            .compare(activePage: 2, companion: .aligned(pageIndex: 1, label: "English")),
            .compare(activePage: 3, companion: .aligned(pageIndex: 2, label: "English")),
        ])
    }

    @Test func testViewportShrinkAndWidenPreservesPreferenceAndActivePage() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 2,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)

        fixture.controller.setViewportWidth(390)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.currentSnapshot.layoutMode == .single)
        #expect(fixture.controller.currentSnapshot.preferredLayoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)
        #expect(fixture.controller.currentSnapshot.slots == [.single(0), .single(1), .single(2), .single(3)])

        fixture.controller.setViewportWidth(844)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.preferredLayoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)
        #expect(fixture.controller.currentSnapshot.slots[2] == .compare(activePage: 2, companion: .aligned(pageIndex: 1, label: "English")))

        // Also confirm real UIWindow layout changes sync viewport width in viewDidLayoutSubviews.
        fixture.resizeWindow(to: CGSize(width: 390, height: 844))
        #expect(fixture.controller.currentSnapshot.layoutMode == .single)
        #expect(fixture.controller.currentSnapshot.preferredLayoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)

        fixture.resizeWindow(to: CGSize(width: 844, height: 1024))
        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)
    }

    @Test func testSingleComicVolumeFallsBackToSingleWithoutOverwritingPreference() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let fixture = try CompareReaderFixture.make(
            editions: [raw],
            providers: ["raw": StripProvider(sizes: Self.pageSizes)],
            workDetail: nil,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        let snapshot = fixture.controller.currentSnapshot
        #expect(snapshot.layoutMode == .single)
        #expect(snapshot.preferredLayoutMode == .compare)
        #expect(!snapshot.isCompareAvailable)
        #expect(snapshot.companionEditionKey == nil)
        #expect(snapshot.companionEditionLabel == nil)
    }

    @Test func testSetCompanionEditionUpdatesSlotsAndNotifiesOnThreeComicVolume() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let fr = CompareReaderFixture.makeEdition(key: "fr", label: "French", pageCount: 4)
        let detail = CompareReaderFixture.makeThreeEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en, fr],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
                "fr": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 1,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        #expect(fixture.controller.currentSnapshot.companionEditionKey == "en")
        #expect(fixture.controller.currentSnapshot.slots[1] == .compare(activePage: 1, companion: .gap(label: "English")))

        fixture.controller.setCompanionEdition(to: "fr")
        fixture.collectionView.layoutIfNeeded()

        #expect(fixture.controller.currentSnapshot.companionEditionKey == "fr")
        #expect(fixture.controller.currentSnapshot.companionEditionLabel == "French")
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 1)
        #expect(fixture.companionChanges.keys == ["fr"])
        #expect(fixture.controller.currentSnapshot.slots[1] == .compare(activePage: 1, companion: .aligned(pageIndex: 1, label: "French")))
    }

    @Test func testSwapActiveAndCompanionMovesToAlignedPageAndWritesProgressForNewActiveOnly() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 2, // raw page 2 aligns to en page 1
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        fixture.controller.swapActiveAndCompanion()
        fixture.collectionView.layoutIfNeeded()

        #expect(fixture.controller.currentSnapshot.editionKey == "en")
        #expect(fixture.controller.currentSnapshot.companionEditionKey == "raw")
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 1)
        #expect(fixture.companionChanges.keys == ["raw"])
        #expect(fixture.savedProgress.entries.allSatisfy { $0.editionKey == "en" })

        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()

        #expect(fixture.controller.currentSnapshot.currentPageIndex == 2)
        #expect(!fixture.savedProgress.entries.isEmpty)
        #expect(fixture.savedProgress.entries.allSatisfy { $0.editionKey == "en" })
        #expect(fixture.savedProgress.entries.last?.pageIndex == 2)
    }

    @Test func testSwitchEditionTargetingCompanionSwapsSides() async throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 2,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        fixture.controller.switchEdition(to: "en")
        try await waitUntil("switchEdition swapped to en") {
            fixture.controller.currentSnapshot.editionKey == "en"
        }

        #expect(fixture.controller.currentSnapshot.companionEditionKey == "raw")
        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 1)
        #expect(fixture.controller.currentSnapshot.slots.allSatisfy {
            if case .compare = $0 { return true }
            return false
        })
        #expect(fixture.savedProgress.entries.allSatisfy { $0.editionKey == "en" })
    }

    @Test func testMissingCompanionProviderLeavesActiveReadableAndProgressActiveOnly() async throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: ["raw": StripProvider(sizes: Self.pageSizes)],
            workDetail: detail,
            initialPage: 0,
            viewport: CGSize(width: 1024, height: 768),
            readingDirection: .rtl,
            omitProviderKeys: ["en"]
        )
        defer { fixture.tearDown() }

        try await waitUntil("active page loaded while companion provider nil") {
            guard let cell = fixture.cell(forActivePage: 0) else { return false }
            return cell.image(forSide: .right) != nil && cell.showsError(forSide: .left)
        }

        let cell = try #require(fixture.cell(forActivePage: 0))
        #expect(cell.image(forSide: .right) != nil)
        #expect(!cell.showsError(forSide: .right))
        #expect(cell.showsError(forSide: .left))
        #expect(cell.retryButton(forSide: .left) != nil)
        #expect(fixture.initialFailures.messages.isEmpty)

        fixture.controller.stepForward(animated: false)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 1)
        #expect(fixture.savedProgress.entries.map(\.editionKey) == ["raw"])
        #expect(fixture.savedProgress.entries.map(\.pageIndex) == [1])
    }

    private func compareReader(
        raw: StripProvider,
        en: StripProvider,
        omitting omitted: Set<String> = []
    ) throws -> CompareReaderFixture {
        try CompareReaderFixture.make(
            editions: [
                CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true),
                CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4),
            ],
            providers: ["raw": raw, "en": en],
            workDetail: CompareReaderFixture.makeTwoEditionDetail(),
            omitProviderKeys: omitted
        )
    }

    /// Either half is enough to show, since the two are not held for each other as a pair's pages are.
    @Test(arguments: [MangaPageSide.right, .left])
    func pagesStayInViewUntilAComparedOneTurnedToHasLoaded(first: MangaPageSide) async throws {
        // Active page 2, on the right, is aligned to the companion's page 1.
        let rawProvider = StripProvider(sizes: Self.pageSizes, held: [2])
        let enProvider = StripProvider(sizes: Self.pageSizes, held: [1])
        let fixture = try compareReader(raw: rawProvider, en: enProvider)
        defer { fixture.tearDown() }
        try await waitUntil("both editions' first pages loaded") {
            guard let cell = fixture.cell(forActivePage: 0) else { return false }
            return cell.image(forSide: .right) != nil && cell.image(forSide: .left) != nil
        }

        fixture.controller.jumpToPage(2)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.turnCover?.pages == [0])

        if first == .right { rawProvider.release([2]) } else { enProvider.release([1]) }
        try await waitUntil("the cover was gone") { fixture.controller.turnCover == nil }
        let cell = try #require(fixture.cell(forActivePage: 2))
        #expect((cell.image(forSide: .right) != nil) == (first == .right))
        #expect((cell.image(forSide: .left) != nil) == (first == .left))
    }

    @Test func aCompanionInViewAloneStaysThroughTheNextTurn() async throws {
        let rawProvider = StripProvider(sizes: Self.pageSizes, held: [2, 3])
        let enProvider = StripProvider(sizes: Self.pageSizes, held: [2])
        let fixture = try compareReader(raw: rawProvider, en: enProvider)
        defer { fixture.tearDown() }
        fixture.controller.jumpToPage(2)
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the companion was in view alone") {
            guard let cell = fixture.cell(forActivePage: 2) else { return false }
            return cell.image(forSide: .left) != nil && fixture.controller.turnCover == nil
        }
        #expect(fixture.cell(forActivePage: 2)?.image(forSide: .right) == nil)

        fixture.controller.jumpToPage(3)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.turnCover?.pages == [2])
    }

    /// An edition that is not on the device shows its error on every turn, and at once.
    @Test(arguments: [true, false])
    func aCompanionsErrorDoesNotUncoverAPageStillLoading(isOffline: Bool) async throws {
        let rawProvider = StripProvider(sizes: Self.pageSizes, held: [2])
        let enProvider = StripProvider(sizes: Self.pageSizes)
        enProvider.fail(pages: [1], with: URLError(.timedOut))
        let fixture = try compareReader(raw: rawProvider, en: enProvider, omitting: isOffline ? ["en"] : [])
        defer { fixture.tearDown() }
        try await waitUntil("the first page loaded") {
            fixture.cell(forActivePage: 0)?.image(forSide: .right) != nil
        }

        fixture.controller.jumpToPage(2)
        fixture.collectionView.layoutIfNeeded()
        try await waitUntil("the companion's error was set") {
            fixture.cell(forActivePage: 2)?.showsError(forSide: .left) == true
        }
        #expect(fixture.controller.turnCover?.pages == [0])
        // Its Retry button would take a tap meant to turn the page.
        let retry = try #require(fixture.cell(forActivePage: 2)?.retryButton(forSide: .left))
        #expect(retry.isHidden)

        rawProvider.release([2])
        try await waitUntil("the active page loaded") { fixture.controller.turnCover == nil }
        #expect(fixture.cell(forActivePage: 2)?.image(forSide: .right) != nil)
        #expect(!retry.isHidden)
    }

    /// The reader is told at once about the page they read, whatever becomes of the one beside it.
    @Test(arguments: [true, false])
    func theActivePagesErrorEndsTheCover(companionFails: Bool) async throws {
        let rawProvider = StripProvider(sizes: Self.pageSizes, held: [2])
        let enProvider = StripProvider(sizes: Self.pageSizes, held: companionFails ? [] : [1])
        rawProvider.fail(pages: [2], with: URLError(.timedOut))
        if companionFails { enProvider.fail(pages: [1], with: URLError(.timedOut)) }
        let fixture = try compareReader(raw: rawProvider, en: enProvider)
        defer { fixture.tearDown() }
        try await waitUntil("the first page loaded") {
            fixture.cell(forActivePage: 0)?.image(forSide: .right) != nil
        }

        fixture.controller.jumpToPage(2)
        fixture.collectionView.layoutIfNeeded()
        #expect(fixture.controller.turnCover?.pages == [0])

        rawProvider.release([2])
        try await waitUntil("the cover was gone") { fixture.controller.turnCover == nil }
        #expect(fixture.cell(forActivePage: 2)?.showsError(forSide: .right) == true)
    }

    @Test func testCompanionOfflineErrorDoesNotDisruptActiveAndRetryIsCompanionOnlyWhenPageIndicesMatch() async throws {
        struct OfflineError: Error {}

        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let rawProvider = StripProvider(sizes: Self.pageSizes)
        let enProvider = StripProvider(sizes: Self.pageSizes)
        enProvider.fail(pages: [0], with: OfflineError())

        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: ["raw": rawProvider, "en": enProvider],
            workDetail: detail,
            initialPage: 0, // active page 0 aligns to companion page 0
            viewport: CGSize(width: 1024, height: 768),
            readingDirection: .rtl
        )
        defer { fixture.tearDown() }

        // RTL: active is right, companion is left.
        try await waitUntil("active loaded and companion failed on page 0") {
            guard let cell = fixture.cell(forActivePage: 0) else { return false }
            return cell.image(forSide: .right) != nil && cell.showsError(forSide: .left)
        }

        let cell = try #require(fixture.cell(forActivePage: 0))
        let activeImageBeforeRetry = cell.image(forSide: .right)
        let rawPage0RequestsBeforeRetry = rawProvider.requestLog.filter { $0 == 0 }.count
        let enPage0RequestsBeforeRetry = enProvider.requestLog.filter { $0 == 0 }.count
        #expect(fixture.initialFailures.messages.isEmpty)

        // Clear failure on companion and trigger retry strictly for companion side (.left).
        enProvider.fail(pages: [0], with: nil)
        cell.onRetrySide?(.left)

        try await waitUntil("companion retried and loaded on left side") {
            cell.image(forSide: .left) != nil && !cell.showsError(forSide: .left)
        }

        #expect(cell.image(forSide: .right) === activeImageBeforeRetry)
        #expect(rawProvider.requestLog.filter { $0 == 0 }.count == rawPage0RequestsBeforeRetry)
        #expect(enProvider.requestLog.filter { $0 == 0 }.count == enPage0RequestsBeforeRetry + 1)
    }

    @Test func testUnalignedAndGapSlotsRenderPlaceholdersWithoutLoadingCompanion() async throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let enProvider = StripProvider(sizes: Self.pageSizes)

        let unalignedFixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: ["raw": StripProvider(sizes: Self.pageSizes), "en": enProvider],
            workDetail: nil,
            initialPage: 0,
            viewport: CGSize(width: 1024, height: 768),
            readingDirection: .ltr
        )
        defer { unalignedFixture.tearDown() }

        try await waitUntil("unaligned active loaded") {
            unalignedFixture.cell(forActivePage: 0)?.image(forSide: .left) != nil
        }
        let unalignedCell = try #require(unalignedFixture.cell(forActivePage: 0))
        #expect(unalignedCell.visiblePlaceholderLabel(forSide: .right)?.text == MangaComparePolicy.unalignedMessage(companionLabel: "English", activeLabel: "Raw"))
        #expect(!unalignedCell.showsError(forSide: .right))
        #expect(!unalignedCell.isLoading(forSide: .right))
        #expect(enProvider.requestedPages.isEmpty)

        // Leave companion page 1 unaligned so adjacent-slot prefetching cannot legitimately request it.
        let gapDetail = TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Vol 1", reading: .rtl),
            editions: [
                "raw": CompareReaderFixture.makeSidecarEdition(label: "Raw", pageCount: 4),
                "en": CompareReaderFixture.makeSidecarEdition(label: "English", pageCount: 4),
            ],
            hub: "raw",
            alignments: [
                TaiyakuAlignment(
                    from: "raw",
                    to: "en",
                    runs: [
                        TaiyakuRunEntry(a: "0-0", b: "0-0"),
                        TaiyakuRunEntry(a: "1-1", b: nil),
                        TaiyakuRunEntry(a: "2-3", b: "2-3"),
                    ]
                ),
            ]
        )
        let gapEnProvider = StripProvider(sizes: Self.pageSizes)
        let gapFixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: ["raw": StripProvider(sizes: Self.pageSizes), "en": gapEnProvider],
            workDetail: gapDetail,
            initialPage: 1,
            viewport: CGSize(width: 1024, height: 768),
            readingDirection: .ltr
        )
        defer { gapFixture.tearDown() }

        try await waitUntil("gap active loaded") {
            gapFixture.cell(forActivePage: 1)?.image(forSide: .left) != nil
        }
        let gapCell = try #require(gapFixture.cell(forActivePage: 1))
        #expect(gapCell.visiblePlaceholderLabel(forSide: .right)?.text == MangaComparePolicy.gapMessage(companionLabel: "English"))
        #expect(gapCell.image(forSide: .right) == nil)
        #expect(!gapCell.showsError(forSide: .right))
        #expect(!gapCell.isLoading(forSide: .right))
        #expect(!gapEnProvider.requestedPages.contains(1))
    }

    @Test func testCompareModePrefetchesCurrentAndAdjacentCompanionPages() async throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let rawProvider = StripProvider(sizes: Self.pageSizes)
        let enProvider = StripProvider(sizes: Self.pageSizes)
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: ["raw": rawProvider, "en": enProvider],
            workDetail: detail,
            initialPage: 0,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        // Slot 0 aligns to companion 0; slot 1 is a gap; slot 2 aligns to companion 1; slot 3 aligns to companion 2.
        try await waitUntil("companion pages prefetched") {
            enProvider.requestedPages.contains(0) && enProvider.requestedPages.contains(1)
        }
    }

    @Test func testSwapOnGapUsesProportionalTargetPageFallback() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 1, // gap in raw -> en
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        let expectedFallback = EditionMapper.targetPage(
            fromEdition: "raw",
            pageIndex: 1,
            toEdition: "en",
            detail: detail
        )
        fixture.controller.swapActiveAndCompanion()
        fixture.collectionView.layoutIfNeeded()

        #expect(fixture.controller.currentSnapshot.editionKey == "en")
        #expect(fixture.controller.currentSnapshot.companionEditionKey == "raw")
        #expect(fixture.controller.currentSnapshot.currentPageIndex == expectedFallback)
        #expect(fixture.savedProgress.entries.allSatisfy { $0.editionKey == "en" })
    }

    @Test func testUpdateConfigurationUpgradesUnalignedSlotsAndPreservesExplicitViewportWidth() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let providers: [String: StripProvider] = [
            "raw": StripProvider(sizes: Self.pageSizes),
            "en": StripProvider(sizes: Self.pageSizes),
        ]
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: providers,
            workDetail: nil,
            initialPage: 0,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        #expect(fixture.controller.currentSnapshot.slots[0] == .compare(activePage: 0, companion: .unaligned(companionLabel: "English", activeLabel: "Raw")))

        fixture.controller.setViewportWidth(390)
        #expect(fixture.controller.currentSnapshot.layoutMode == .single)

        // Omitting initialViewportWidth must not reset viewportWidth back to 1024.
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        fixture.controller.updateConfiguration(
            editions: [raw, en],
            workDetail: detail,
            providerFactory: { providers[$0.key] },
            editionMapper: nil,
            onProgressChange: nil
        )
        #expect(fixture.controller.currentSnapshot.layoutMode == .single)
        #expect(fixture.controller.currentSnapshot.preferredLayoutMode == .compare)

        fixture.controller.setViewportWidth(1024)
        #expect(fixture.controller.currentSnapshot.layoutMode == .compare)
        #expect(fixture.controller.currentSnapshot.slots[0] == .compare(activePage: 0, companion: .aligned(pageIndex: 0, label: "English")))
        #expect(fixture.controller.currentSnapshot.slots[1] == .compare(activePage: 1, companion: .gap(label: "English")))
    }

    @Test func testCompareSlotsAreBuiltAgainOnlyWhenWhatTheyShowChanges() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let fr = CompareReaderFixture.makeEdition(key: "fr", label: "French", pageCount: 4)
        let providers = ["raw", "en", "fr"].reduce(into: [String: StripProvider]()) { providers, key in
            providers[key] = StripProvider(sizes: Self.pageSizes)
        }
        let detail = CompareReaderFixture.makeThreeEditionDetail()
        let fixture = try CompareReaderFixture.make(editions: [raw, en, fr], providers: providers, workDetail: detail)
        defer { fixture.tearDown() }
        let controller = fixture.controller

        /// Passes a configuration on, as SwiftUI does at every change of state, and returns how often the slots were built.
        func rebuilds(_ editions: [Edition], _ detail: TaiyakuWorkDetail?) -> Int {
            let before = controller.slotRebuildCount
            controller.updateConfiguration(
                editions: editions,
                workDetail: detail,
                providerFactory: { providers[$0.key] },
                editionMapper: nil,
                onProgressChange: nil
            )
            return controller.slotRebuildCount - before
        }
        func companions() -> [CompareCompanionSlot?] {
            controller.currentSnapshot.slots.map { slot in
                if case let .compare(_, companion) = slot { companion } else { nil }
            }
        }
        let gapped: [CompareCompanionSlot] = [
            .aligned(pageIndex: 0, label: "English"), .gap(label: "English"),
            .aligned(pageIndex: 1, label: "English"), .aligned(pageIndex: 2, label: "English"),
        ]
        #expect(companions() == gapped)
        #expect(rebuilds([raw, en, fr], detail) == 0)
        #expect(companions() == gapped)

        // The same editions, lined up anew.
        let straight = TaiyakuWorkDetail(
            work: detail.work,
            editions: detail.editions,
            hub: detail.hub,
            alignments: [TaiyakuAlignment(from: "raw", to: "en", runs: [TaiyakuRunEntry(a: "0-3", b: "0-3")])]
        )
        #expect(rebuilds([raw, en, fr], straight) == 1)
        #expect(companions() == (0..<4).map { .aligned(pageIndex: $0, label: "English") })

        let renamed = CompareReaderFixture.makeEdition(key: "en", label: "English, new", pageCount: 4)
        #expect(rebuilds([raw, renamed, fr], straight) == 1)
        #expect(companions() == (0..<4).map { .aligned(pageIndex: $0, label: "English, new") })

        #expect(rebuilds([raw, renamed, fr], nil) == 1)
        let relabelled = CompareReaderFixture.makeEdition(key: "raw", label: "Original", pageCount: 4, isDefault: true)
        #expect(rebuilds([relabelled, renamed, fr], nil) == 1)
        #expect(companions() == Array(repeating: .unaligned(companionLabel: "English, new", activeLabel: "Original"), count: 4))

        // Slots built for the other companion, and for another layout and back, are kept in the same way.
        controller.setCompanionEdition(to: "fr")
        #expect(rebuilds([relabelled, renamed, fr], detail) == 1)
        #expect(companions() == (0..<4).map { .aligned(pageIndex: $0, label: "French") })
        controller.setViewportWidth(390)
        #expect(controller.currentSnapshot.slots == (0..<4).map { .single($0) })
        controller.setViewportWidth(1024)
        #expect(rebuilds([relabelled, renamed, fr], detail) == 0)
        #expect(companions() == (0..<4).map { .aligned(pageIndex: $0, label: "French") })

        controller.swapActiveAndCompanion()
        #expect(rebuilds([relabelled, renamed, fr], detail) == 0)
        #expect(companions() == (0..<4).map { .aligned(pageIndex: $0, label: "Original") })
    }

    @Test func testUnmeasuredZeroViewportWidthStartsSingleAndEngagesCompareWhenMeasured() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [raw, en])
        let providers: [String: StripProvider] = [
            "raw": StripProvider(sizes: Self.pageSizes),
            "en": StripProvider(sizes: Self.pageSizes),
        ]

        // Passing 0 explicitly must stay unmeasured (not default to 1024) so compact or unmeasured mounts start in single.
        let controller = MangaReaderViewController(
            volume: volume,
            editions: [raw, en],
            initialEditionKey: "raw",
            initialPage: 2,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .compare),
            workDetail: detail,
            providerFactory: { providers[$0.key] },
            initialViewportWidth: 0
        )

        #expect(controller.currentSnapshot.layoutMode == .single)
        #expect(controller.currentSnapshot.preferredLayoutMode == .compare)
        #expect(controller.currentSnapshot.isCompareAvailable)
        #expect(controller.currentSnapshot.companionEditionKey == "en")

        controller.setViewportWidth(844)
        #expect(controller.currentSnapshot.layoutMode == .compare)
        #expect(controller.currentSnapshot.preferredLayoutMode == .compare)
        #expect(controller.currentSnapshot.currentPageIndex == 2)
        #expect(controller.currentSnapshot.slots[2] == .compare(activePage: 2, companion: .aligned(pageIndex: 1, label: "English")))
    }

    @Test func testApplyReconciledPositionSwappingCompanionPersistsWithoutEmittingProgress() throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let fixture = try CompareReaderFixture.make(
            editions: [raw, en],
            providers: [
                "raw": StripProvider(sizes: Self.pageSizes),
                "en": StripProvider(sizes: Self.pageSizes),
            ],
            workDetail: detail,
            initialPage: 2,
            viewport: CGSize(width: 1024, height: 768)
        )
        defer { fixture.tearDown() }

        fixture.controller.applyReconciledPosition(editionKey: "en", pageIndex: 1)
        fixture.collectionView.layoutIfNeeded()

        #expect(fixture.controller.currentSnapshot.editionKey == "en")
        #expect(fixture.controller.currentSnapshot.companionEditionKey == "raw")
        #expect(fixture.controller.currentSnapshot.currentPageIndex == 1)
        #expect(fixture.companionChanges.keys == ["raw"])
        #expect(fixture.savedProgress.entries.isEmpty)
    }

    @Test func testRetryCompareSideRecoversNilCompanionProviderAndPrefetchesAdjacentPages() async throws {
        let raw = CompareReaderFixture.makeEdition(key: "raw", label: "Raw", pageCount: 4, isDefault: true)
        let en = CompareReaderFixture.makeEdition(key: "en", label: "English", pageCount: 4)
        let detail = CompareReaderFixture.makeTwoEditionDetail()
        let volume = Volume(id: "v1", sourceID: "s1", seriesID: "ser1", title: "Vol 1", editions: [raw, en])
        let rawProvider = StripProvider(sizes: Self.pageSizes)
        let enProvider = StripProvider(sizes: Self.pageSizes)
        var enAvailable = false

        let controller = MangaReaderViewController(
            volume: volume,
            editions: [raw, en],
            initialEditionKey: "raw",
            initialPage: 0,
            preferences: ReaderPreferences(readingDirection: .rtl, layoutMode: .compare),
            workDetail: detail,
            providerFactory: { edition in
                if edition.key == "raw" { return rawProvider }
                return enAvailable ? enProvider : nil
            },
            initialViewportWidth: 1024
        )
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let collectionView = try #require(
            controller.view.subviews.first { $0 is UICollectionView } as? UICollectionView
        )
        collectionView.layoutIfNeeded()

        func activeCell() -> MangaPageCell? {
            let snapshot = controller.currentSnapshot
            guard let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: 0, in: snapshot.slots) else {
                return nil
            }
            let item = SpreadLayoutCalculator.displayIndex(
                forSlot: slotIdx,
                slotCount: snapshot.slots.count,
                direction: snapshot.readingDirection,
                mode: snapshot.layoutMode
            )
            return collectionView.cellForItem(at: IndexPath(item: item, section: 0)) as? MangaPageCell
        }

        try await waitUntil("active loaded and missing companion shows error") {
            guard let cell = activeCell() else { return false }
            return cell.image(forSide: .right) != nil && cell.showsError(forSide: .left)
        }

        let cell = try #require(activeCell())
        enAvailable = true
        cell.onRetrySide?(.left)

        try await waitUntil("recovered companion loaded current page and prefetched adjacent slot") {
            cell.image(forSide: .left) != nil
                && enProvider.requestedPages.contains(0)
                && enProvider.requestedPages.contains(1)
        }
    }
}
#endif
