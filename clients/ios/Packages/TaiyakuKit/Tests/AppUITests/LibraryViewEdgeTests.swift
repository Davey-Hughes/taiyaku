import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

@Suite(.timeLimit(.minutes(1)))
struct LibraryViewEdgeTests {
    private func edition(_ key: String, _ kind: MediaKind) -> Edition {
        Edition(id: "v:\(key)", key: key, label: key, pageCount: 200, isDefault: key == "raw", mediaKind: kind, volumeID: "v")
    }

    private func volume(_ editions: [Edition], progress: ReadingProgress? = nil) -> Volume {
        Volume(id: "v", sourceID: "s", seriesID: "s:1", title: "Moon Tide", mediaKind: .comic, editions: editions, progress: progress)
    }

    private func place(in edition: String, page: Int, of pages: Int, locator: BookLocator? = nil) -> ReadingProgress {
        ReadingProgress(volumeID: "v", editionKey: edition, pageIndex: page, totalPages: pages, bookLocator: locator)
    }

    private func filters(showing volume: Volume) -> [LibraryMediaFilter] {
        LibraryMediaFilter.allCases.filter { LibraryMediaClassifier.matches($0, volume: volume) }
    }

    // MARK: - Comics and books

    @Test(arguments: [
        ([MediaKind.comic], [LibraryMediaFilter.all, .manga]),
        ([.epub], [.all, .books]),
        ([.comic, .epub], [.all, .manga, .books]),
    ])
    func aSeriesIsListedUnderEachKindThatItsEditionsHave(kinds: [MediaKind], shown: [LibraryMediaFilter]) {
        let found = LibraryMediaClassifier.mediaKinds(for: [
            volume(kinds.enumerated().map { edition("e\($0.offset)", $0.element) }),
        ])
        #expect(LibraryMediaFilter.allCases.filter { LibraryMediaClassifier.matches($0, kinds: found) } == shown)
    }

    @Test func aVolumeWithNothingButBooksIsABook() {
        #expect(filters(showing: volume([edition("raw", .epub), edition("en", .epub)])) == [.all, .books])
        #expect(filters(showing: volume([edition("raw", .comic), edition("en", .epub)])) == [.all, .manga])
    }

    /// Only a book's place says where in a chapter it is, so it tells the kind when the edition is no longer listed.
    @Test func aPlaceInAnEditionThatIsGoneStillTellsABookFromAComic() {
        let comic = edition("raw", .comic)
        let inBook = volume([comic], progress: place(
            in: "gone", page: 80, of: 200, locator: BookLocator(chapterIndex: 2, chapterProgress: 0.5, bookProgress: 0.4)
        ))
        let inComic = volume([comic], progress: place(in: "gone", page: 80, of: 200))
        func subtitle(_ volume: Volume) -> String? {
            VolumeProgressFormatter.seriesVolumeSubtitle(for: volume, editions: volume.editions, showProgress: true)
        }
        #expect(filters(showing: inBook) == [.all, .books])
        #expect(subtitle(inBook) == "40%")
        #expect(filters(showing: inComic) == [.all, .manga])
        #expect(subtitle(inComic) == "page 81")
    }

    @Test func aBookOfOnePageIsNotHalfReadWhenItIsOpened() {
        let book = edition("raw", .epub)
        let opened = volume([book], progress: place(in: "raw", page: 0, of: 1))
        #expect(VolumeProgressFormatter.lineFraction(for: opened, editions: [book]) == 0)
        #expect(VolumeProgressFormatter.seriesVolumeSubtitle(for: opened, editions: [book], showProgress: true) == "0%")
    }

    // MARK: - An empty search

    @Test func anEmptySearchSaysWhetherAServerWasMissedOrTheLibraryIsBehind() {
        let complete = LibrarySearch.Presentation(query: "moon")
        let incomplete = LibrarySearch.Presentation(isIncomplete: true, query: "moon")
        let behind = LibrarySearch.Presentation(hasUncachedMatches: true, query: "moon")
        #expect(complete.emptyState() == .searchNoMatches(query: "moon"))
        #expect(complete.emptyState()?.title == "No Matching Items")
        #expect(incomplete.emptyState() == .searchUnavailable(query: "moon"))
        #expect(incomplete.emptyState()?.title == "No Available Matches")
        #expect(behind.emptyState() == .searchNeedsRefresh)
        #expect(behind.emptyState()?.title == "Matches Need a Refresh")
    }

    // MARK: - All with nothing saved

    @Test("All with only live sources says what will appear there")
    @MainActor func allWithOnlyLiveSources() async throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)")
        )
        func add(_ name: String, _ kind: SourceKind = .opds) async throws {
            _ = try await environment.saveSource(
                kind: kind, name: name, baseURL: URL(string: "https://catalog.local/\(name)"), sourceCredentials: nil,
                browsesLive: kind == .opds
            )
        }
        func emptyState(of scope: LibraryScope = .all, status: LibraryStatusFilter = .all) -> LibraryEmptyState? {
            LibraryBrowseSnapshot.build(
                environment: environment, scope: scope, statusFilter: status, mediaFilter: .all,
                canRefreshScope: environment.canRefresh(scope)
            ).emptyState
        }

        try await add("Shelf")
        #expect(emptyState() == .onlyLiveSources(environment.sources.first))
        #expect(emptyState()?.title == LibraryEmptyState.emptyScope(isAllLibraries: true, canRefresh: false).title)
        #expect(emptyState()?.message
            == "Books you read or download from a source that is browsed live appear here.")
        #expect(emptyState(status: .unread) == .statusFilterNoMatches)
        let shelf = LibraryScope.source(sourceID: try #require(environment.sources.first).id)
        #expect(emptyState(of: shelf) == .emptyScope(isAllLibraries: false, canRefresh: false))

        try await add("Komga")
        #expect(emptyState() == .onlyLiveSources(nil))

        try await add("Home", .taiyaku)
        #expect(emptyState() == .emptyScope(isAllLibraries: true, canRefresh: true))
    }
}
