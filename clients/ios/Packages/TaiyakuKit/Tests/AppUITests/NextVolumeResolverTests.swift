import Foundation
import Testing
@testable import AppUI
import ArchiveReader
import CoreModels
import Storage
import TaiyakuAPI

@Suite("NextVolumeResolverTests")
struct NextVolumeResolverTests {
    private func makeEdition(
        volumeID: String,
        key: String,
        isDefault: Bool = false,
        mediaKind: MediaKind = .comic
    ) -> Edition {
        Edition(
            id: "\(volumeID):\(key)",
            key: key,
            label: key.uppercased(),
            pageCount: 20,
            isDefault: isDefault,
            mediaKind: mediaKind,
            downloadState: .remote,
            volumeID: volumeID
        )
    }

    private func makeVolume(
        id: String,
        title: String = "Volume",
        volumeNumber: Double? = nil,
        mediaKind: MediaKind = .comic,
        editions: [Edition] = [],
        progress: ReadingProgress? = nil
    ) -> Volume {
        Volume(
            id: id,
            sourceID: "src-1",
            seriesID: "series-1",
            title: title,
            volumeNumber: volumeNumber,
            mediaKind: mediaKind,
            editions: editions,
            progress: progress
        )
    }

    @Test("shortLabel formats whole, fractional, titled, and blank volumes")
    func shortLabelWholeAndFractionalVolumeNumber() {
        let vol1 = makeVolume(id: "v1", title: "Ignored Title", volumeNumber: 1.0)
        let vol2Half = makeVolume(id: "v2", title: "Ignored Title", volumeNumber: 2.5)
        let titled = makeVolume(id: "v3", title: "  Bonus Side Story  ", volumeNumber: nil)
        let blank = makeVolume(id: "v4", title: "   \n  ", volumeNumber: nil)
        let zeroNumber = makeVolume(id: "v5", title: "Prologue", volumeNumber: 0.0)
        let nanNumber = makeVolume(id: "v6", title: "Special", volumeNumber: .nan)

        #expect(NextVolumeResolver.shortLabel(for: vol1) == "Vol. 1")
        #expect(NextVolumeResolver.shortLabel(for: vol2Half) == "Vol. 2.5")
        #expect(NextVolumeResolver.shortLabel(for: titled) == "Bonus Side Story")
        #expect(NextVolumeResolver.shortLabel(for: blank) == "this volume")
        #expect(NextVolumeResolver.shortLabel(for: zeroNumber) == "Prologue")
        #expect(NextVolumeResolver.shortLabel(for: nanNumber) == "Special")
    }

    @Test("resolve selects immediate next volume matching activeMediaKind")
    func resolveSelectsImmediateNextSameMediaKindVolume() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [makeEdition(volumeID: "m1", key: "en", isDefault: true, mediaKind: .comic)]
        )
        let epub1 = makeVolume(
            id: "e1",
            title: "Novel 1",
            volumeNumber: 1.0,
            mediaKind: .epub,
            editions: [makeEdition(volumeID: "e1", key: "epub", isDefault: true, mediaKind: .epub)]
        )
        let manga2 = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [makeEdition(volumeID: "m2", key: "en", isDefault: true, mediaKind: .comic)]
        )
        let epub2 = makeVolume(
            id: "e2",
            title: "Novel 2",
            volumeNumber: 2.0,
            mediaKind: .epub,
            editions: [makeEdition(volumeID: "e2", key: "epub", isDefault: true, mediaKind: .epub)]
        )

        let series = [manga1, epub1, manga2, epub2]

        let afterManga1 = NextVolumeResolver.resolve(
            after: manga1,
            in: series,
            activeMediaKind: .comic,
            activeEditionKey: "en",
            effectiveEditions: { $0.editions }
        )
        #expect(afterManga1?.nextVolume.id == "m2")
        #expect(afterManga1?.carriedEditionKey == "en")
        #expect(afterManga1?.hint == NextVolumeHint(
            volumeID: "m2",
            currentShortLabel: "Vol. 1",
            nextShortLabel: "Vol. 2",
            nextVolumeTitle: "Manga 2"
        ))

        let afterEpub1 = NextVolumeResolver.resolve(
            after: epub1,
            in: series,
            activeMediaKind: .epub,
            activeEditionKey: "epub",
            effectiveEditions: { $0.editions }
        )
        #expect(afterEpub1?.nextVolume.id == "e2")
        #expect(afterEpub1?.carriedEditionKey == "epub")
        #expect(afterEpub1?.hint == NextVolumeHint(
            volumeID: "e2",
            currentShortLabel: "Vol. 1",
            nextShortLabel: "Vol. 2",
            nextVolumeTitle: "Novel 2"
        ))
    }

    @Test("resolve carries over activeEditionKey when present in next volume")
    func resolveCarriesOverActiveEditionKeyWhenPresent() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m1", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m1", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )
        let manga2 = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m2", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m2", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )

        let resolution = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, manga2],
            activeMediaKind: .comic,
            activeEditionKey: "jp",
            effectiveEditions: { $0.editions }
        )

        #expect(resolution?.nextVolume.id == "m2")
        #expect(resolution?.carriedEditionKey == "jp")
    }

    @Test("resolve returns nil carriedEditionKey when activeEditionKey is absent for activeMediaKind")
    func resolveFallsBackToProgressThenDefaultThenFirstEdition() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [makeEdition(volumeID: "m1", key: "jp", isDefault: false, mediaKind: .comic)]
        )
        // manga2 lacks a comic "jp" edition (it has an epub "jp" edition plus comic "en" and "fr" with saved progress on "fr")
        let manga2WithProgress = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m2", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m2", key: "fr", isDefault: false, mediaKind: .comic),
                makeEdition(volumeID: "m2", key: "jp", isDefault: false, mediaKind: .epub),
            ],
            progress: ReadingProgress(volumeID: "m2", editionKey: "fr", pageIndex: 5, totalPages: 20)
        )

        let resolutionWithProgress = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, manga2WithProgress],
            activeMediaKind: .comic,
            activeEditionKey: "jp",
            effectiveEditions: { $0.editions }
        )
        #expect(resolutionWithProgress?.nextVolume.id == "m2")
        #expect(resolutionWithProgress?.carriedEditionKey == nil)

        // manga2 without progress and without "jp" also leaves carriedEditionKey nil so session uses default/first
        let manga2WithoutProgress = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [makeEdition(volumeID: "m2", key: "de", isDefault: false, mediaKind: .comic)]
        )
        let resolutionWithoutProgress = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, manga2WithoutProgress],
            activeMediaKind: .comic,
            activeEditionKey: "jp",
            effectiveEditions: { $0.editions }
        )
        #expect(resolutionWithoutProgress?.nextVolume.id == "m2")
        #expect(resolutionWithoutProgress?.carriedEditionKey == nil)
    }

    @Test("resolve returns nil at end of series or when current volume is absent")
    func resolveReturnsNilAtEndOfSeriesOrWhenCurrentNotInSeries() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [makeEdition(volumeID: "m1", key: "en", isDefault: true, mediaKind: .comic)]
        )
        let epubAfter = makeVolume(
            id: "e1",
            title: "Novel 1",
            volumeNumber: 1.0,
            mediaKind: .epub,
            editions: [makeEdition(volumeID: "e1", key: "epub", isDefault: true, mediaKind: .epub)]
        )
        let adHoc = makeVolume(
            id: "adhoc",
            title: "Standalone",
            volumeNumber: 9.0,
            mediaKind: .comic
        )

        let atEndOfComic = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, epubAfter],
            activeMediaKind: .comic,
            activeEditionKey: "en",
            effectiveEditions: { $0.editions }
        )
        #expect(atEndOfComic == nil)

        let missingFromSeries = NextVolumeResolver.resolve(
            after: adHoc,
            in: [manga1, epubAfter],
            activeMediaKind: .comic,
            activeEditionKey: nil,
            effectiveEditions: { $0.editions }
        )
        #expect(missingFromSeries == nil)
    }

    @Test("resolve updates carriedEditionKey after switching activeEditionKey")
    func resolveUpdatesCarriedEditionAfterEditionSwitch() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m1", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m1", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )
        let manga2 = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m2", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m2", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )

        let beforeSwitch = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, manga2],
            activeMediaKind: .comic,
            activeEditionKey: "jp",
            effectiveEditions: { $0.editions }
        )
        #expect(beforeSwitch?.carriedEditionKey == "jp")

        let afterSwitch = NextVolumeResolver.resolve(
            after: manga1,
            in: [manga1, manga2],
            activeMediaKind: .comic,
            activeEditionKey: "en",
            effectiveEditions: { $0.editions }
        )
        #expect(afterSwitch?.carriedEditionKey == "en")
    }

    // MARK: - AppEnvironment Handoff & Lifecycle Tests

    private struct StubPageProvider: PageProvider, Sendable {
        let pageCount: Int

        func pageData(at index: Int) async throws -> Data {
            Data()
        }

        func pageDimensions(at index: Int) async throws -> (width: Int, height: Int)? {
            nil
        }
    }

    @MainActor
    private func makeTestEnvironment(
        urlSession: URLSession = .shared,
        progressSyncDebounceInterval: Duration = .milliseconds(450)
    ) throws -> (env: AppEnvironment, cleanup: () -> Void) {
        let db = try DatabaseManager.inMemory()
        let suiteName = "taiyaku.nextvol.test.\(UUID().uuidString)"
        let defaults = InMemoryUserDefaults(suiteName: suiteName)
        let env = AppEnvironment(
            database: db,
            userDefaults: defaults,
            urlSession: urlSession,
            progressSyncDebounceInterval: progressSyncDebounceInterval
        )
        return (env, { defaults.removePersistentDomain(forName: suiteName) })
    }

    @Test("makeReaderSession matches openReader resume and completed restart, and honors explicit bookLocator override")
    @MainActor
    func makeReaderSessionMatchesOpenReaderResumeAndCompletedRestart() throws {
        let (env, cleanup) = try makeTestEnvironment()
        defer { cleanup() }

        let source = Source(id: "local-1", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let vol2Ed = Edition(
            id: "v2:en",
            key: "en",
            label: "EN",
            pageCount: 100,
            isDefault: true,
            mediaKind: .comic,
            volumeID: "v2"
        )
        let vol2 = Volume(
            id: "v2",
            sourceID: source.id,
            seriesID: "s1",
            title: "Volume 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [vol2Ed]
        )

        let epubEd = Edition(
            id: "e1:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 120,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "e1"
        )
        let epubVol = Volume(
            id: "e1",
            sourceID: source.id,
            seriesID: "s2",
            title: "Novel 1",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [epubEd]
        )

        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [
                Series(id: "s1", sourceID: source.id, title: "Comic Series", volumeCount: 1, unreadCount: 1),
                Series(id: "s2", sourceID: source.id, title: "Novel Series", volumeCount: 1, unreadCount: 1),
            ],
            volumes: [vol2, epubVol],
            editions: [vol2Ed, epubEd]
        )

        // 1. In-progress Volume 2 resumes at saved page 40, matching openReader.
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol2.id,
                editionKey: "en",
                pageIndex: 40,
                totalPages: 100,
                isCompleted: false
            ),
            needsSync: false
        )
        env.reloadFromStore()

        let inProgressSession = env.makeReaderSession(volume: vol2)
        env.openReader(volume: vol2)
        let openedInProgress = try #require(env.activeReaderSession)
        #expect(inProgressSession.initialPage == 40)
        #expect(inProgressSession.initialEditionKey == "en")
        #expect(openedInProgress.initialPage == inProgressSession.initialPage)
        #expect(openedInProgress.initialEditionKey == inProgressSession.initialEditionKey)

        // 2. Completed Volume 2 restarts at page 0 by default, matching openReader.
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol2.id,
                editionKey: "en",
                pageIndex: 99,
                totalPages: 100,
                isCompleted: true
            ),
            needsSync: false
        )
        env.reloadFromStore()

        let completedComicSession = env.makeReaderSession(volume: vol2)
        env.openReader(volume: vol2)
        let openedCompletedComic = try #require(env.activeReaderSession)
        #expect(completedComicSession.initialPage == 0)
        #expect(openedCompletedComic.initialPage == 0)

        // Explicit page overrides completed restart (for Back to Vol. N pinning).
        let pinnedComicSession = env.makeReaderSession(volume: vol2, editionKey: "en", page: 99)
        #expect(pinnedComicSession.initialPage == 99)
        #expect(pinnedComicSession.explicitPage == 99)

        // 3. Completed EPUB restarts at page 0 / nil locator, while explicit bookLocator/page overrides.
        let finalLocator = BookLocator(chapterIndex: 8, chapterProgress: 1.0, bookProgress: 1.0)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: epubVol.id,
                editionKey: "epub",
                pageIndex: 119,
                totalPages: 120,
                isCompleted: true,
                bookLocator: finalLocator
            ),
            needsSync: false
        )
        env.reloadFromStore()

        let completedEPUBSession = env.makeReaderSession(volume: epubVol)
        #expect(completedEPUBSession.initialPage == 0)
        #expect(completedEPUBSession.initialBookLocator == nil)

        let pinnedEPUBWithPage = env.makeReaderSession(
            volume: epubVol,
            editionKey: "epub",
            page: 119,
            bookLocator: finalLocator
        )
        #expect(pinnedEPUBWithPage.initialPage == 119)
        #expect(pinnedEPUBWithPage.initialBookLocator == finalLocator)

        let pinnedEPUBLocatorOnly = env.makeReaderSession(
            volume: epubVol,
            editionKey: "epub",
            page: nil,
            bookLocator: finalLocator
        )
        #expect(pinnedEPUBLocatorOnly.initialBookLocator == finalLocator)

        // Out-of-range finite and non-finite bookProgress values clamp safely to 0..<knownTotal.
        let hugeEPUBSession = env.makeReaderSession(
            volume: epubVol,
            editionKey: "epub",
            page: nil,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: 1e300)
        )
        #expect(hugeEPUBSession.initialPage == 119)

        let negativeEPUBSession = env.makeReaderSession(
            volume: epubVol,
            editionKey: "epub",
            page: nil,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: -5.0)
        )
        #expect(negativeEPUBSession.initialPage == 0)

        let nanEPUBSession = env.makeReaderSession(
            volume: epubVol,
            editionKey: "epub",
            page: nil,
            bookLocator: BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: .nan)
        )
        #expect(nanEPUBSession.initialPage == 0)
    }

    @Test("completeVolumeForHandoff marks double-spread final slot completed, updates unreadCount, and preserves activeReaderSession")
    @MainActor
    func completeVolumeForHandoffMarksDoubleSpreadFinalSlotCompletedAndPreservesActiveSession() async throws {
        let host = "handoff-\(UUID().uuidString).example.com"
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandoffSyncURLProtocol.self]
        let urlSession = URLSession(configuration: config)
        HandoffSyncURLProtocol.register(host: host)
        defer { HandoffSyncURLProtocol.unregister(host: host) }

        let (env, cleanup) = try makeTestEnvironment(
            urlSession: urlSession,
            progressSyncDebounceInterval: .seconds(10)
        )
        defer { cleanup() }

        let source = Source(
            id: "tyk-handoff",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://\(host)")!
        )
        try env.catalogStore.upsertSources([source])

        let v1ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "series-vol-1")
        let v2ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "series-vol-2")
        let v1Ed = Edition(
            id: "\(v1ID):en",
            key: "en",
            label: "EN",
            pageCount: 200,
            isDefault: true,
            mediaKind: .comic,
            volumeID: v1ID
        )
        let v2Ed = Edition(
            id: "\(v2ID):en",
            key: "en",
            label: "EN",
            pageCount: 180,
            isDefault: true,
            mediaKind: .comic,
            volumeID: v2ID
        )
        let vol1 = Volume(
            id: v1ID,
            sourceID: source.id,
            seriesID: "s-handoff",
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [v1Ed]
        )
        let vol2 = Volume(
            id: v2ID,
            sourceID: source.id,
            seriesID: "s-handoff",
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [v2Ed]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-handoff", sourceID: source.id, title: "Handoff Series", volumeCount: 2, unreadCount: 2)],
            volumes: [vol1, vol2],
            editions: [v1Ed, v2Ed]
        )
        // Simulate double-spread resting on starting page 198 of 200 (covering slots 198 and 199).
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: vol1.id,
                editionKey: "en",
                pageIndex: 198,
                totalPages: 200,
                isCompleted: false
            ),
            needsSync: false
        )
        env.reloadFromStore()

        env.openReader(volume: vol1)
        #expect(env.activeReaderSession != nil)
        #expect(env.series.first(where: { $0.id == "s-handoff" })?.unreadCount == 2)

        env.completeVolumeForHandoff(
            volume: vol1,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 200,
            finalChapterIndex: nil
        )

        let saved = try #require(try env.progressStore.fetchProgress(volumeID: vol1.id, editionKey: "en"))
        #expect(saved.pageIndex == 199)
        #expect(saved.totalPages == 200)
        #expect(saved.isCompleted == true)
        #expect(saved.bookLocator == nil)

        #expect(env.activeReaderSession != nil)
        #expect(env.series.first(where: { $0.id == "s-handoff" })?.unreadCount == 1)

        // Immediate non-debounced sync should complete without waiting for the 10s debounce interval.
        await env.waitForPendingProgressSyncs()
        #expect(HandoffSyncURLProtocol.recordedSlots(forHost: host) == [199])
        #expect(try env.progressStore.fetchUnsyncedProgress().isEmpty)

        // Verify EPUB completion persists finalChapterIndex + full bookProgress locator.
        let epubEd = Edition(
            id: "e1:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 50,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "e1"
        )
        let epubVol = Volume(
            id: "e1",
            sourceID: "local-epub",
            seriesID: "s-epub",
            title: "Book 1",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [epubEd]
        )
        try env.catalogStore.upsertSources([Source(id: "local-epub", kind: .local, name: "Local EPUB")])
        try env.catalogStore.upsertCatalog(
            sourceID: "local-epub",
            series: [Series(id: "s-epub", sourceID: "local-epub", title: "Book Series", volumeCount: 1, unreadCount: 1)],
            volumes: [epubVol],
            editions: [epubEd]
        )
        env.reloadFromStore()

        env.completeVolumeForHandoff(
            volume: epubVol,
            editionKey: "epub",
            mediaKind: .epub,
            totalPages: 50,
            finalChapterIndex: 4
        )
        let savedEPUB = try #require(try env.progressStore.fetchProgress(volumeID: epubVol.id, editionKey: "epub"))
        #expect(savedEPUB.pageIndex == 49)
        #expect(savedEPUB.isCompleted == true)
        #expect(savedEPUB.bookLocator == BookLocator(chapterIndex: 4, chapterProgress: 1.0, bookProgress: 1.0))
        #expect(env.series.first(where: { $0.id == "s-epub" })?.unreadCount == 0)
        #expect(env.activeReaderSession != nil)
    }

    @Test("nextVolumeResolution reflects live catalog ordering and active edition carry-over")
    @MainActor
    func nextVolumeResolutionReflectsLiveCatalogAndEditionCarryOver() throws {
        let (env, cleanup) = try makeTestEnvironment()
        defer { cleanup() }

        let source = Source(id: "src-cat", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let v1JP = makeEdition(volumeID: "v1", key: "jp", isDefault: false, mediaKind: .comic)
        let v1EN = makeEdition(volumeID: "v1", key: "en", isDefault: true, mediaKind: .comic)
        let v1 = makeVolume(
            id: "v1",
            title: "Manga 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [v1EN, v1JP]
        )

        let interludeEPUB = Edition(
            id: "e-mid:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 60,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "e-mid"
        )
        let midVol = Volume(
            id: "e-mid",
            sourceID: source.id,
            seriesID: "series-1",
            title: "Side Story",
            volumeNumber: 1.5,
            mediaKind: .epub,
            editions: [interludeEPUB]
        )

        let v2EN = makeEdition(volumeID: "v2", key: "en", isDefault: true, mediaKind: .comic)
        let v2JP = makeEdition(volumeID: "v2", key: "jp", isDefault: false, mediaKind: .comic)
        let v2 = makeVolume(
            id: "v2",
            title: "Manga 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [v2EN, v2JP]
        )

        // Adjust v1/v2 sourceID to match source.id.
        let vol1 = Volume(
            id: v1.id,
            sourceID: source.id,
            seriesID: "series-1",
            title: v1.title,
            volumeNumber: v1.volumeNumber,
            mediaKind: .comic,
            editions: [v1EN, v1JP]
        )
        let vol2 = Volume(
            id: v2.id,
            sourceID: source.id,
            seriesID: "series-1",
            title: v2.title,
            volumeNumber: v2.volumeNumber,
            mediaKind: .comic,
            editions: [v2EN, v2JP]
        )

        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "series-1", sourceID: source.id, title: "Mixed Series", volumeCount: 3, unreadCount: 3)],
            volumes: [vol2, midVol, vol1],
            editions: [v2EN, v2JP, interludeEPUB, v1EN, v1JP]
        )
        env.reloadFromStore()

        let jpResolution = env.nextVolumeResolution(after: vol1, activeEditionKey: "jp", activeMediaKind: .comic)
        #expect(jpResolution?.nextVolume.id == vol2.id)
        #expect(jpResolution?.carriedEditionKey == "jp")
        #expect(jpResolution?.hint == NextVolumeHint(
            volumeID: vol2.id,
            currentShortLabel: "Vol. 1",
            nextShortLabel: "Vol. 2",
            nextVolumeTitle: "Manga 2"
        ))

        let enResolution = env.nextVolumeResolution(after: vol1, activeEditionKey: "en", activeMediaKind: .comic)
        #expect(enResolution?.nextVolume.id == vol2.id)
        #expect(enResolution?.carriedEditionKey == "en")

        let endResolution = env.nextVolumeResolution(after: vol2, activeEditionKey: "en", activeMediaKind: .comic)
        #expect(endResolution == nil)
    }

    @Test("handoffComicPreflightError promotes nil provider or zero page count while openReader stays unaffected")
    @MainActor
    func handoffComicAvailabilityErrorPromotesNilProviderOrZeroPageCount() throws {
        let (env, cleanup) = try makeTestEnvironment()
        defer { cleanup() }

        let source = Source(id: "local-preflight", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let missingFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("missing-handoff-\(UUID().uuidString).cbz")
        let missingEdition = Edition(
            id: "v-missing:cbz",
            key: "cbz",
            label: "CBZ",
            pageCount: 24,
            isDefault: true,
            mediaKind: .comic,
            downloadState: .remote,
            volumeID: "v-missing",
            remoteURL: missingFileURL
        )
        let missingVol = Volume(
            id: "v-missing",
            sourceID: source.id,
            seriesID: "s-pre",
            title: "Missing Comic",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [missingEdition]
        )

        // Nil provider (missing local CBZ and no remote streaming) promotes an error message.
        let nilProviderError = env.handoffComicPreflightError(
            for: missingVol,
            edition: missingEdition,
            directProvider: nil
        )
        #expect(nilProviderError != nil)

        // Zero page count provider promotes an error message.
        let zeroPageError = env.handoffComicPreflightError(
            for: missingVol,
            edition: missingEdition,
            directProvider: StubPageProvider(pageCount: 0)
        )
        #expect(zeroPageError != nil)

        // Valid provider with pages passes preflight cleanly.
        let validError = env.handoffComicPreflightError(
            for: missingVol,
            edition: missingEdition,
            directProvider: StubPageProvider(pageCount: 16)
        )
        #expect(validError == nil)

        // Single-volume openReader remains unaffected and opens the session without erroring.
        env.openReader(volume: missingVol)
        #expect(env.activeReaderSession?.volume.id == missingVol.id)
        #expect(env.lastErrorMessage == nil)
    }

    @Test("Deep link during handoff still dismisses cover cleanly and promotes deferred connect request")
    @MainActor
    func deepLinkDuringHandoffStillDismissesCoverCleanly() throws {
        let (env, cleanup) = try makeTestEnvironment()
        defer { cleanup() }

        let source = Source(id: "local-dl", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let ed1 = Edition(id: "v1:en", key: "en", label: "EN", pageCount: 24, isDefault: true, volumeID: "v1")
        let ed2 = Edition(id: "v2:en", key: "en", label: "EN", pageCount: 24, isDefault: true, volumeID: "v2")
        let vol1 = Volume(id: "v1", sourceID: source.id, seriesID: "s-dl", title: "Vol 1", volumeNumber: 1, editions: [ed1])
        let vol2 = Volume(id: "v2", sourceID: source.id, seriesID: "s-dl", title: "Vol 2", volumeNumber: 2, editions: [ed2])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-dl", sourceID: source.id, title: "Deep Link Series", volumeCount: 2, unreadCount: 2)],
            volumes: [vol1, vol2],
            editions: [ed1, ed2]
        )
        env.reloadFromStore()

        env.openReader(volume: vol1)
        env.didPresentReaderSession()
        env.selectedTab = .library
        #expect(env.activeReaderSession != nil)

        // Complete Vol. 1 as in-place handoff moves into Vol. 2 without dismissing cover.
        env.completeVolumeForHandoff(
            volume: vol1,
            editionKey: "en",
            mediaKind: .comic,
            totalPages: 24,
            finalChapterIndex: nil
        )
        #expect(env.activeReaderSession != nil)

        let url = URL(string: "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_handoff_01")!
        #expect(env.handleIncomingURL(url) == true)
        #expect(env.selectedTab == .sources)
        #expect(env.activeReaderSession == nil)
        #expect(env.isAwaitingReaderDismiss == true)
        #expect(env.pendingConnectRequest == nil)
        #expect(env.deferredConnectRequest?.payload.apiKey == "tyk_handoff_01")

        // Simulate ReaderSessionHostView.onDisappear + fullScreenCover onDismiss firing once.
        env.finishReaderSession(seriesID: vol2.seriesID)
        env.didDismissReaderSession()
        #expect(env.isAwaitingReaderDismiss == false)
        #expect(env.deferredConnectRequest == nil)
        #expect(env.pendingConnectRequest?.payload.apiKey == "tyk_handoff_01")
        #expect(env.series.first(where: { $0.id == "s-dl" })?.unreadCount == 1)
    }

    @Test("Downloaded Taiyaku comic handoff skips blocking initial network hydration")
    @MainActor
    func downloadedTaiyakuComicHandoffDoesNotAwaitInitialNetworkHydration() {
        let taiyakuSource = Source(
            id: "tyk-offline",
            kind: .taiyaku,
            name: "Taiyaku",
            baseURL: URL(string: "https://taiyaku.example.com")!
        )
        let localSource = Source(id: "local-src", kind: .local, name: "Local")

        let downloadedEdition = Edition(
            id: "v2:en",
            key: "en",
            label: "EN",
            pageCount: 24,
            isDefault: true,
            mediaKind: .comic,
            downloadState: .completed(localPath: "/tmp/v2.cbz", byteSize: 1024),
            volumeID: "v2"
        )
        let remoteEdition = Edition(
            id: "v2:jp",
            key: "jp",
            label: "JP",
            pageCount: 24,
            isDefault: false,
            mediaKind: .comic,
            downloadState: .remote,
            volumeID: "v2"
        )
        let downloadedEPUBEdition = Edition(
            id: "e2:epub",
            key: "epub",
            label: "EPUB",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            downloadState: .completed(localPath: "/tmp/e2.epub", byteSize: 2048),
            volumeID: "e2"
        )

        let downloadedTaiyakuVol = Volume(
            id: "v2",
            sourceID: taiyakuSource.id,
            seriesID: "s1",
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [downloadedEdition]
        )
        let remoteTaiyakuVol = Volume(
            id: "v2-remote",
            sourceID: taiyakuSource.id,
            seriesID: "s1",
            title: "Vol 2 Remote",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [remoteEdition]
        )
        let downloadedTaiyakuEPUBVol = Volume(
            id: "e2",
            sourceID: taiyakuSource.id,
            seriesID: "s2",
            title: "Novel 2",
            volumeNumber: 2,
            mediaKind: .epub,
            editions: [downloadedEPUBEdition]
        )
        let missingLocalVol = Volume(
            id: "v-local-missing",
            sourceID: localSource.id,
            seriesID: "s3",
            title: "Local Missing",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [remoteEdition]
        )

        let downloadedSession = ReaderSession(
            volume: downloadedTaiyakuVol,
            editions: [downloadedEdition],
            initialEditionKey: "en",
            source: taiyakuSource
        )
        #expect(
            ReaderHydrationPolicy.shouldAwaitInitialHydration(
                session: downloadedSession,
                activeEdition: downloadedEdition,
                isHandoffSession: true
            ) == false
        )

        let remoteSession = ReaderSession(
            volume: remoteTaiyakuVol,
            editions: [remoteEdition],
            initialEditionKey: "jp",
            source: taiyakuSource
        )
        #expect(
            ReaderHydrationPolicy.shouldAwaitInitialHydration(
                session: remoteSession,
                activeEdition: remoteEdition,
                isHandoffSession: true
            ) == true
        )

        let downloadedEPUBSession = ReaderSession(
            volume: downloadedTaiyakuEPUBVol,
            editions: [downloadedEPUBEdition],
            initialEditionKey: "epub",
            source: taiyakuSource
        )
        #expect(
            ReaderHydrationPolicy.shouldAwaitInitialHydration(
                session: downloadedEPUBSession,
                activeEdition: downloadedEPUBEdition,
                isHandoffSession: true
            ) == true
        )

        let missingLocalSession = ReaderSession(
            volume: missingLocalVol,
            editions: [remoteEdition],
            initialEditionKey: "jp",
            source: localSource
        )
        #expect(
            ReaderHydrationPolicy.shouldAwaitInitialHydration(
                session: missingLocalSession,
                activeEdition: remoteEdition,
                isHandoffSession: true
            ) == true
        )
        #expect(
            ReaderHydrationPolicy.shouldAwaitInitialHydration(
                session: missingLocalSession,
                activeEdition: remoteEdition,
                isHandoffSession: false
            ) == false
        )
    }

    @Test("Mixed-media Vol. 2 handoff without carriedEditionKey preserves EPUB media kind across makeReaderSession and prepareTaiyakuReader")
    @MainActor
    func mixedMediaEPUBHandoffWithoutCarriedEditionStaysEPUB() async throws {
        let host = "mixed-epub-\(UUID().uuidString.lowercased()).example.com"
        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Vol 2 Mixed", "reading": "rtl" },
          "editions": {
            "cbz-v2": { "label": "Comic V2", "members": [{ "path": "v2.cbz", "sha256": "ccc", "pages": 24 }], "spreads": [] },
            "epub-v2": { "label": "Novel V2", "members": [{ "path": "v2.epub", "sha256": "eee", "pages": 120 }], "spreads": [], "book": true }
          },
          "hub": "cbz-v2",
          "alignments": []
        }
        """
        let progressJSON = """
        {
          "positions": [
            { "edition": "cbz-v2", "slot": 9, "updated": "2099-02-01 00:00:00" },
            { "edition": "epub-v2", "slot": 30, "updated": "2099-01-01 00:00:00" }
          ]
        }
        """

        HandoffSyncURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/vol-2" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if url.path == "/api/works/vol-2/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(progressJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { HandoffSyncURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandoffSyncURLProtocol.self]
        let (env, cleanup) = try makeTestEnvironment(urlSession: URLSession(configuration: config))
        defer { cleanup() }

        let source = Source(id: "tyk-mix-epub", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let v1ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let v2ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-2")
        let v1EPUB = makeEdition(volumeID: v1ID, key: "epub-v1", isDefault: true, mediaKind: .epub)
        let v2Comic = makeEdition(volumeID: v2ID, key: "cbz-v2", isDefault: true, mediaKind: .comic)
        let v2EPUB = Edition(
            id: "\(v2ID):epub-v2",
            key: "epub-v2",
            label: "Novel V2",
            pageCount: 120,
            isDefault: false,
            mediaKind: .epub,
            volumeID: v2ID
        )
        let vol1 = Volume(
            id: v1ID,
            sourceID: source.id,
            seriesID: "s-mix-epub",
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .epub,
            editions: [v1EPUB]
        )
        // Mixed-media Vol. 2 whose primary volume.mediaKind is .comic and default edition is comic.
        let vol2 = Volume(
            id: v2ID,
            sourceID: source.id,
            seriesID: "s-mix-epub",
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [v2Comic, v2EPUB]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-mix-epub", sourceID: source.id, title: "Mixed EPUB Series", volumeCount: 2, unreadCount: 2)],
            volumes: [vol1, vol2],
            editions: [v1EPUB, v2Comic, v2EPUB]
        )
        // Local comic progress also exists on Vol. 2.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: v2ID, editionKey: "cbz-v2", pageIndex: 12, totalPages: 24),
            needsSync: false
        )
        env.reloadFromStore()
        let liveVol2 = try #require(
            try env.catalogStore.fetchVolumes(seriesID: "s-mix-epub", includeEPUB: true)
                .first(where: { $0.id == v2ID })
        )

        let resolution = try #require(
            env.nextVolumeResolution(after: vol1, activeEditionKey: "epub-v1", activeMediaKind: .epub)
        )
        #expect(resolution.nextVolume.id == v2ID)
        #expect(resolution.carriedEditionKey == nil)

        let nextSession = env.makeReaderSession(
            volume: liveVol2,
            editionKey: resolution.carriedEditionKey,
            page: nil,
            preferredMediaKind: .epub
        )
        #expect(nextSession.preferredMediaKind == .epub)
        #expect(nextSession.explicitEditionKey == nil)
        #expect(nextSession.editions.map(\.key) == ["epub-v2"])
        #expect(nextSession.initialEditionKey == "epub-v2")

        let prep = try await env.prepareTaiyakuReader(
            for: nextSession.volume,
            currentEditions: nextSession.editions,
            explicitEditionKey: nextSession.explicitEditionKey,
            explicitPage: nextSession.explicitPage,
            preferredMediaKind: nextSession.preferredMediaKind
        )
        #expect(prep.isBookTarget == true)
        #expect(prep.bookEditions.map(\.key) == ["epub-v2"])
        #expect(prep.comicEditions.map(\.key) == ["cbz-v2"])
        #expect(prep.resolvedEditionKey == "epub-v2")
        #expect(prep.resolvedPageIndex == 30)
        #expect(prep.resolvedBookLocator != nil)
    }

    @Test("Mixed-media Vol. 2 handoff without carriedEditionKey preserves Comic media kind even when progress points to EPUB")
    @MainActor
    func mixedMediaComicHandoffWithoutCarriedEditionStaysComic() async throws {
        let host = "mixed-comic-\(UUID().uuidString.lowercased()).example.com"
        let sidecarJSON = """
        {
          "taiyaku": 1,
          "work": { "title": "Vol 2 Mixed", "reading": "rtl" },
          "editions": {
            "cbz-v2": { "label": "Comic V2", "members": [{ "path": "v2.cbz", "sha256": "ccc", "pages": 24 }], "spreads": [] },
            "epub-v2": { "label": "Novel V2", "members": [{ "path": "v2.epub", "sha256": "eee", "pages": 120 }], "spreads": [], "book": true }
          },
          "hub": "epub-v2",
          "alignments": []
        }
        """
        let progressJSON = """
        {
          "positions": [
            { "edition": "cbz-v2", "slot": 7, "updated": "2099-01-01 00:00:00" },
            { "edition": "epub-v2", "slot": 45, "updated": "2099-02-01 00:00:00" }
          ]
        }
        """

        HandoffSyncURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/vol-2" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(sidecarJSON.utf8)
                )
            }
            if url.path == "/api/works/vol-2/progress" {
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                    Data(progressJSON.utf8)
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { HandoffSyncURLProtocol.unregister(host: host) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HandoffSyncURLProtocol.self]
        let (env, cleanup) = try makeTestEnvironment(urlSession: URLSession(configuration: config))
        defer { cleanup() }

        let source = Source(id: "tyk-mix-comic", kind: .taiyaku, name: "Taiyaku", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        let v1ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let v2ID = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-2")
        let v1Comic = makeEdition(volumeID: v1ID, key: "cbz-v1", isDefault: true, mediaKind: .comic)
        let v2Comic = Edition(
            id: "\(v2ID):cbz-v2",
            key: "cbz-v2",
            label: "Comic V2",
            pageCount: 24,
            isDefault: false,
            mediaKind: .comic,
            volumeID: v2ID
        )
        let v2EPUB = Edition(
            id: "\(v2ID):epub-v2",
            key: "epub-v2",
            label: "Novel V2",
            pageCount: 120,
            isDefault: true,
            mediaKind: .epub,
            volumeID: v2ID
        )
        let vol1 = Volume(
            id: v1ID,
            sourceID: source.id,
            seriesID: "s-mix-comic",
            title: "Vol 1",
            volumeNumber: 1,
            mediaKind: .comic,
            editions: [v1Comic]
        )
        let vol2 = Volume(
            id: v2ID,
            sourceID: source.id,
            seriesID: "s-mix-comic",
            title: "Vol 2",
            volumeNumber: 2,
            mediaKind: .comic,
            editions: [v2Comic, v2EPUB]
        )
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-mix-comic", sourceID: source.id, title: "Mixed Comic Series", volumeCount: 2, unreadCount: 2)],
            volumes: [vol1, vol2],
            editions: [v1Comic, v2Comic, v2EPUB]
        )
        // Save EPUB progress on Vol. 2 so liveVol2.progress?.editionKey points to "epub-v2".
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: v2ID,
                editionKey: "epub-v2",
                pageIndex: 45,
                totalPages: 120,
                bookLocator: BookLocator(chapterIndex: 2, chapterProgress: 0.5, bookProgress: 0.375)
            ),
            needsSync: false
        )
        env.reloadFromStore()
        let liveVol2 = try #require(
            try env.catalogStore.fetchVolumes(seriesID: "s-mix-comic", includeEPUB: true)
                .first(where: { $0.id == v2ID })
        )
        #expect(liveVol2.progress?.editionKey == "epub-v2")

        let resolution = try #require(
            env.nextVolumeResolution(after: vol1, activeEditionKey: "cbz-v1", activeMediaKind: .comic)
        )
        #expect(resolution.nextVolume.id == v2ID)
        #expect(resolution.carriedEditionKey == nil)

        let nextSession = env.makeReaderSession(
            volume: liveVol2,
            editionKey: resolution.carriedEditionKey,
            page: nil,
            preferredMediaKind: .comic
        )
        #expect(nextSession.preferredMediaKind == .comic)
        #expect(nextSession.explicitEditionKey == nil)
        #expect(nextSession.editions.map(\.key) == ["cbz-v2"])
        #expect(nextSession.initialEditionKey == "cbz-v2")
        #expect(nextSession.initialBookLocator == nil)

        let prep = try await env.prepareTaiyakuReader(
            for: nextSession.volume,
            currentEditions: nextSession.editions,
            explicitEditionKey: nextSession.explicitEditionKey,
            explicitPage: nextSession.explicitPage,
            preferredMediaKind: nextSession.preferredMediaKind
        )
        #expect(prep.isBookTarget == false)
        #expect(prep.comicEditions.map(\.key) == ["cbz-v2"])
        #expect(prep.bookEditions.map(\.key) == ["epub-v2"])
        #expect(prep.resolvedEditionKey == "cbz-v2")
        #expect(prep.resolvedPageIndex == 7)
        #expect(prep.resolvedBookLocator == nil)

        // Also verify comic handoff stays comic even if mixed Vol. 2's primary volume.mediaKind is .epub.
        var epubPrimaryVol2 = liveVol2
        epubPrimaryVol2.mediaKind = .epub
        let epubPrimarySession = env.makeReaderSession(
            volume: epubPrimaryVol2,
            editionKey: nil,
            page: nil,
            preferredMediaKind: .comic
        )
        #expect(epubPrimarySession.editions.map(\.key) == ["cbz-v2"])
        #expect(epubPrimarySession.initialEditionKey == "cbz-v2")
        let epubPrimaryPrep = try await env.prepareTaiyakuReader(
            for: epubPrimarySession.volume,
            currentEditions: epubPrimarySession.editions,
            explicitEditionKey: epubPrimarySession.explicitEditionKey,
            explicitPage: epubPrimarySession.explicitPage,
            preferredMediaKind: epubPrimarySession.preferredMediaKind
        )
        #expect(epubPrimaryPrep.isBookTarget == false)
        #expect(epubPrimaryPrep.resolvedEditionKey == "cbz-v2")
    }

    @Test("resolvePrevious selects immediate previous same-media-kind volume with edition carry-over")
    func resolvePreviousSelectsImmediatePreviousSameMediaKindVolume() {
        let manga1 = makeVolume(
            id: "m1",
            title: "Manga 1",
            volumeNumber: 1.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m1", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m1", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )
        let epub1 = makeVolume(
            id: "e1",
            title: "Novel 1",
            volumeNumber: 1.0,
            mediaKind: .epub,
            editions: [makeEdition(volumeID: "e1", key: "epub", isDefault: true, mediaKind: .epub)]
        )
        let manga2 = makeVolume(
            id: "m2",
            title: "Manga 2",
            volumeNumber: 2.0,
            mediaKind: .comic,
            editions: [
                makeEdition(volumeID: "m2", key: "en", isDefault: true, mediaKind: .comic),
                makeEdition(volumeID: "m2", key: "jp", isDefault: false, mediaKind: .comic),
            ]
        )
        let epub2 = makeVolume(
            id: "e2",
            title: "Novel 2",
            volumeNumber: 2.0,
            mediaKind: .epub,
            editions: [makeEdition(volumeID: "e2", key: "epub", isDefault: true, mediaKind: .epub)]
        )

        let series = [manga1, epub1, manga2, epub2]

        let beforeManga2 = NextVolumeResolver.resolvePrevious(
            before: manga2,
            in: series,
            activeMediaKind: .comic,
            activeEditionKey: "jp",
            effectiveEditions: { $0.editions }
        )
        #expect(beforeManga2?.nextVolume.id == "m1")
        #expect(beforeManga2?.carriedEditionKey == "jp")
        #expect(beforeManga2?.hint == NextVolumeHint(
            volumeID: "m1",
            currentShortLabel: "Vol. 2",
            nextShortLabel: "Vol. 1",
            nextVolumeTitle: "Manga 1"
        ))

        let beforeEpub2 = NextVolumeResolver.resolvePrevious(
            before: epub2,
            in: series,
            activeMediaKind: .epub,
            activeEditionKey: "epub",
            effectiveEditions: { $0.editions }
        )
        #expect(beforeEpub2?.nextVolume.id == "e1")
        #expect(beforeEpub2?.carriedEditionKey == "epub")
        #expect(beforeEpub2?.hint == NextVolumeHint(
            volumeID: "e1",
            currentShortLabel: "Vol. 2",
            nextShortLabel: "Vol. 1",
            nextVolumeTitle: "Novel 1"
        ))

        // First volume of its media kind returns nil.
        let beforeManga1 = NextVolumeResolver.resolvePrevious(
            before: manga1,
            in: series,
            activeMediaKind: .comic,
            activeEditionKey: "en",
            effectiveEditions: { $0.editions }
        )
        #expect(beforeManga1 == nil)

        let beforeEpub1 = NextVolumeResolver.resolvePrevious(
            before: epub1,
            in: series,
            activeMediaKind: .epub,
            activeEditionKey: "epub",
            effectiveEditions: { $0.editions }
        )
        #expect(beforeEpub1 == nil)
    }

    @Test("previousVolumeResolution and makeReaderSession(landAtEnd:) target final page without restarting completed volumes")
    @MainActor
    func previousVolumeResolutionAndLandAtEndSession() throws {
        let (env, cleanup) = try makeTestEnvironment()
        defer { cleanup() }

        let source = Source(id: "src-prev", kind: .local, name: "Local")
        try env.catalogStore.upsertSources([source])

        let v1EN = Edition(id: "v1:en", key: "en", label: "EN", pageCount: 150, isDefault: true, mediaKind: .comic, volumeID: "v1")
        let v1JP = Edition(id: "v1:jp", key: "jp", label: "JP", pageCount: 148, isDefault: false, mediaKind: .comic, volumeID: "v1")
        let v2EN = Edition(id: "v2:en", key: "en", label: "EN", pageCount: 160, isDefault: true, mediaKind: .comic, volumeID: "v2")
        let v2JP = Edition(id: "v2:jp", key: "jp", label: "JP", pageCount: 162, isDefault: false, mediaKind: .comic, volumeID: "v2")
        let vol1 = Volume(id: "v1", sourceID: source.id, seriesID: "s-prev", title: "Vol 1", volumeNumber: 1, mediaKind: .comic, editions: [v1EN, v1JP])
        let vol2 = Volume(id: "v2", sourceID: source.id, seriesID: "s-prev", title: "Vol 2", volumeNumber: 2, mediaKind: .comic, editions: [v2EN, v2JP])

        let e1Ed = Edition(id: "e1:epub", key: "epub", label: "EPUB", pageCount: 100, isDefault: true, mediaKind: .epub, volumeID: "e1")
        let e1Vol = Volume(id: "e1", sourceID: source.id, seriesID: "s-prev", title: "Book 1", volumeNumber: 1, mediaKind: .epub, editions: [e1Ed])

        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s-prev", sourceID: source.id, title: "Prev Series", volumeCount: 3, unreadCount: 2)],
            volumes: [vol2, vol1, e1Vol],
            editions: [v2EN, v2JP, v1EN, v1JP, e1Ed]
        )
        // Mark Vol 1 completed so normal openReader would restart at page 0.
        try env.progressStore.saveProgress(
            ReadingProgress(volumeID: vol1.id, editionKey: "jp", pageIndex: 147, totalPages: 148, isCompleted: true),
            needsSync: false
        )
        env.reloadFromStore()

        let prevRes = try #require(
            env.previousVolumeResolution(before: vol2, activeEditionKey: "jp", activeMediaKind: .comic)
        )
        #expect(prevRes.nextVolume.id == vol1.id)
        #expect(prevRes.carriedEditionKey == "jp")

        let atStart = env.previousVolumeResolution(before: vol1, activeEditionKey: "jp", activeMediaKind: .comic)
        #expect(atStart == nil)

        let landAtEndComic = env.makeReaderSession(
            volume: prevRes.nextVolume,
            editionKey: prevRes.carriedEditionKey,
            page: nil,
            preferredMediaKind: .comic,
            landAtEnd: true
        )
        #expect(landAtEndComic.landAtEnd == true)
        #expect(landAtEndComic.initialEditionKey == "jp")
        #expect(landAtEndComic.initialPage == 147)
        #expect(landAtEndComic.explicitPage == 147)

        let landAtEndEPUB = env.makeReaderSession(
            volume: e1Vol,
            editionKey: "epub",
            page: nil,
            preferredMediaKind: .epub,
            landAtEnd: true
        )
        #expect(landAtEndEPUB.landAtEnd == true)
        #expect(landAtEndEPUB.initialBookLocator == nil)
    }

    @Test("ReaderSessionHandoffState stages incoming volumes behind active reader and promotes without remounting")
    func readerSessionHandoffStateStagesAndPromotesWithoutRemounting() {
        let vol1 = makeVolume(id: "v1", title: "Vol 1", volumeNumber: 1)
        let vol2 = makeVolume(id: "v2", title: "Vol 2", volumeNumber: 2)
        let vol3 = makeVolume(id: "v3", title: "Vol 3", volumeNumber: 3)

        let s1 = ReaderSession(volume: vol1, editions: [])
        let s1Snapshot = ReaderSession(volume: vol1, editions: [])
        let s2 = ReaderSession(volume: vol2, editions: [])
        let s2Snapshot = ReaderSession(volume: vol2, editions: [])
        let s3 = ReaderSession(volume: vol3, editions: [])

        var state = ReaderSessionHandoffState(initialSession: s1)
        #expect(state.mountedEntries.map(\.id) == [s1.id])
        #expect(state.activeSessionID == s1.id)
        #expect(state.zIndex(for: s1.id) == 1)
        #expect(state.isInteractive(s1.id) == true)

        // Staging s2 mounts it behind s1 (zIndex 0) while s1 stays visible on top (zIndex 1).
        #expect(state.beginHandoff(previousSnapshot: s1Snapshot, previousVolumeShortLabel: "Vol. 1", nextSession: s2) == true)
        #expect(state.mountedEntries.map(\.id) == [s1.id, s2.id])
        #expect(state.activeSessionID == s1.id)
        #expect(state.stagingSessionID == s2.id)
        #expect(state.zIndex(for: s1.id) == 1)
        #expect(state.zIndex(for: s2.id) == 0)
        #expect(state.isInteractive(s1.id) == false)
        #expect(state.isInteractive(s2.id) == false)

        // Duplicate handoff while staging is ignored.
        #expect(state.beginHandoff(previousSnapshot: s2Snapshot, previousVolumeShortLabel: "Vol. 2", nextSession: s3) == false)

        // Animated promotion moves s1 to zIndex 2 (fading out on top) while s2 becomes active at zIndex 1 in place.
        let promoted = state.promoteReadySession(s2.id, animateOutgoingFade: true)
        #expect(promoted.promoted == true)
        #expect(promoted.fadingOutID == s1.id)
        #expect(state.activeSessionID == s2.id)
        #expect(state.stagingSessionID == nil)
        #expect(state.previousSession?.id == s1Snapshot.id)
        #expect(state.zIndex(for: s1.id) == 2)
        #expect(state.zIndex(for: s2.id) == 1)
        #expect(state.isInteractive(s2.id) == true)
        #expect(state.isInteractive(s1.id) == false)

        state.finishFadeOut(of: s1.id)
        #expect(state.mountedEntries.map(\.id) == [s2.id])
        #expect(state.fadingOutSessionID == nil)

        // Cancelling a staged handoff removes only s3 and restores s2 interactivity.
        #expect(state.beginHandoff(previousSnapshot: s2Snapshot, previousVolumeShortLabel: "Vol. 2", nextSession: s3) == true)
        #expect(state.cancelStaging() == true)
        #expect(state.mountedEntries.map(\.id) == [s2.id])
        #expect(state.activeSessionID == s2.id)
        #expect(state.stagingSessionID == nil)
        #expect(state.isInteractive(s2.id) == true)

        // Instant promotion removes outgoing immediately without fade-out.
        let s3Retry = ReaderSession(volume: vol3, editions: [])
        #expect(state.beginHandoff(previousSnapshot: s2Snapshot, previousVolumeShortLabel: "Vol. 2", nextSession: s3Retry) == true)
        let instant = state.promoteReadySession(s3Retry.id, animateOutgoingFade: false)
        #expect(instant.promoted == true)
        #expect(instant.fadingOutID == nil)
        #expect(state.mountedEntries.map(\.id) == [s3Retry.id])
        #expect(state.activeSessionID == s3Retry.id)

        // Failed staging promotes the error session immediately.
        let sFail = ReaderSession(volume: vol2, editions: [])
        #expect(state.beginHandoff(previousSnapshot: s2Snapshot, previousVolumeShortLabel: "Vol. 3", nextSession: sFail) == true)
        #expect(state.promoteFailedSession(sFail.id) == true)
        #expect(state.mountedEntries.map(\.id) == [sFail.id])
        #expect(state.activeSessionID == sFail.id)
    }
}

private final class HandoffSyncURLProtocol: URLProtocol, @unchecked Sendable {
    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var registeredHosts: Set<String> = []
    nonisolated(unsafe) private static var slotsByHost: [String: [Int]] = [:]
    nonisolated(unsafe) private static var handlersByHost: [String: RequestHandler] = [:]

    static func register(host: String, handler: RequestHandler? = nil) {
        lock.withLock {
            registeredHosts.insert(host)
            slotsByHost[host] = []
            if let handler {
                handlersByHost[host] = handler
            } else {
                handlersByHost.removeValue(forKey: host)
            }
        }
    }

    static func unregister(host: String) {
        lock.withLock {
            registeredHosts.remove(host)
            slotsByHost.removeValue(forKey: host)
            handlersByHost.removeValue(forKey: host)
        }
    }

    static func recordedSlots(forHost host: String) -> [Int] {
        lock.withLock { slotsByHost[host] ?? [] }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { registeredHosts.contains(host) }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""

        if let handler = Self.lock.withLock({ Self.handlersByHost[host] }) {
            do {
                let (response, data) = try handler(request)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
            return
        }

        if path.contains("/progress"), let body = readBody(from: request),
           let payload = try? JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: body)
        {
            Self.lock.withLock {
                Self.slotsByHost[host, default: []].append(payload.slot)
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 204,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }

        // A position is only sent once the work's sidecar has mapped it to a slot.
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("""
        {
          "taiyaku": 1,
          "work": { "title": "Vol 1", "reading": "rtl" },
          "editions": {
            "en": { "label": "EN", "members": [{ "path": "en.cbz", "sha256": "en", "pages": 200 }], "spreads": [] }
          },
          "hub": "en",
          "alignments": []
        }
        """.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}
