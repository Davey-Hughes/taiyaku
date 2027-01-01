import CoreModels
import Foundation
import Observation

extension AppEnvironment {
    /// The source whose own lists Library shows. Nil on any other page, such as a search of everything.
    var liveSourceOnScreen: Source? {
        searchAllLibraries ? nil : chosenLiveSource
    }

    /// The live source that is chosen in Library, also while a search of everything covers its page.
    fileprivate var chosenLiveSource: Source? {
        guard case .source(let sourceID) = selectedLibraryScope, let source = source(id: sourceID),
              source.browsesLive, source.baseURL != nil
        else {
            return nil
        }
        return source
    }

    /// How many series the usual Library page of the source has.
    func savedSeriesCount(ofSourceID sourceID: String) -> Int {
        scopedSeries(for: .source(sourceID: sourceID)).count
    }

    /// How a page of Library is searched. `sourceID` is the source of a page of saved series.
    func searchOfPage(savedSeriesOf sourceID: String? = nil) -> SearchOfPage {
        let typed = librarySearchRequest
        // What was typed on another page is not searched where nobody sees it.
        func nothing(in scope: LibraryScope) -> LibrarySearch.Request {
            LibrarySearch.Request(query: "", scope: scope, dataVersion: typed.dataVersion)
        }
        if let sourceID {
            return SearchOfPage(hasField: false, request: nothing(in: .source(sourceID: sourceID)))
        }
        guard let source = liveSourceOnScreen else { return SearchOfPage(hasField: true, request: typed) }
        let hasField = hasSearchField(source)
        return SearchOfPage(
            hasField: hasField, request: nothing(in: typed.scope), liveQuery: hasField ? typed.query : ""
        )
    }

    /// Whether the page of a live source has the search field. After a search, of that page or of everything, found the
    /// address gone, the next one looks for it again and needs the field.
    private func hasSearchField(_ source: Source) -> Bool {
        opdsSearchSupport[source.id]?.canSearch ?? sourcesWithGoneSearch.contains(source.id)
    }

    /// Ends a search when the page that is chosen is that of a live source and has no field, because nobody could see or
    /// change there what was typed.
    func endSearchIfChosenPageHasNone() {
        guard let source = liveSourceOnScreen, !hasSearchField(source) else { return }
        librarySearchText = ""
    }

    /// Goes to a page of Library in the middle of a search, which then looks there and no longer in everything.
    func narrowSearch(to scope: LibraryScope) {
        // First, because the page chosen before is not opened in between, which could end the search.
        selectedLibraryScope = scope
        searchAllLibraries = false
    }

    /// Goes to the source's own page in Library, whatever was searched or open there.
    func showInLibrary(_ source: Source) {
        // This also ends a search that was widened to everything, which hides the page of the source that is chosen.
        librarySearchText = ""
        selectedLibraryScope = .source(sourceID: source.id)
        selectedTab = .library
        libraryShowings += 1
    }
}

struct SearchOfPage {
    let hasField: Bool
    /// What Library's own search looks for. It has no query on a page that does not use that search.
    let request: LibrarySearch.Request
    /// What the server of the live source on screen is asked, in the place of Library's own search. Empty on any other
    /// page, and while the page has no search field.
    var liveQuery = ""

    /// Not beside a search of the live source. What it found in everything then stays for the way back.
    var runsLibrarySearch: Bool { liveQuery.isEmpty }
}

/// The lists of a source that is browsed live, as Library shows them.
@MainActor
@Observable
final class LiveCatalog {
    let source: Source
    /// The first list, which stays loaded while another page or a book is open.
    let root: OPDSFeedPage
    let search: LiveCatalogSearch
    @ObservationIgnored private let revision: Int?

    /// Nil for a source without an address, which has no lists.
    init?(environment: AppEnvironment, source: Source) {
        guard let address = source.baseURL else { return nil }
        self.source = source
        root = OPDSFeedPage(environment: environment, source: source, url: address, isRoot: true)
        search = LiveCatalogSearch(environment: environment, source: source)
        revision = environment.sourceRevision(for: source.id)
    }

    /// Whether this was made for the source as it is now. Every edit counts, a new name too, because each drops what is
    /// known of the server's search and version, and only a first list that loads again tells it.
    fileprivate func isUpToDate(with source: Source, in environment: AppEnvironment) -> Bool {
        self.source.id == source.id && revision == environment.sourceRevision(for: source.id)
    }
}

/// What the page of a live source shows, from the top.
struct LiveCatalogRows: Equatable {
    /// The count on the row Saved in Library, which does not depend on the server, because downloads can be read
    /// without it. Nil when nothing is saved, and the row is not there then.
    let savedSeries: Int?
    let below: OPDSFeedPage.ListState
}

extension LiveCatalog {
    func rows(in environment: AppEnvironment) -> LiveCatalogRows {
        let count = environment.savedSeriesCount(ofSourceID: source.id)
        return LiveCatalogRows(savedSeries: count > 0 ? count : nil, below: root.contents)
    }

    /// Whether the page shows its first list. Without a query, a search of everything covers the page, and the list is
    /// not shown then either, so that its rows cannot shine through.
    func showsFirstList(for query: String?) -> Bool {
        guard let query else { return false }
        return search.contents(for: query) == nil
    }

    /// Whether the person has the first list before them, when its page is on screen. The page goes on below a book and
    /// while another app is in front.
    func isFirstListInView(query: String?, isAppActive: Bool, in environment: AppEnvironment) -> Bool {
        showsFirstList(for: query) && isAppActive && environment.activeReaderSession == nil
    }
}

/// Keeps the lists of the live source that was last on screen, so that they are there again after a search of
/// everything or a look at a source that is not live.
@MainActor
final class KeptLiveCatalog {
    private var latest: LiveCatalog?

    /// The lists for Library to draw. Nil when no live source is on screen.
    func onScreen(in environment: AppEnvironment) -> LiveCatalog? {
        environment.liveSourceOnScreen == nil ? nil : chosen(in: environment)
    }

    /// Those of the live source that is chosen, also while a search of everything covers its page.
    func chosen(in environment: AppEnvironment) -> LiveCatalog? {
        // A revision is not observed. Every saved edit raises this in the end, one of the password alone too.
        _ = environment.dataVersion
        guard let source = environment.chosenLiveSource else { return nil }
        if let latest, latest.isUpToDate(with: source, in: environment) { return latest }
        guard let catalog = LiveCatalog(environment: environment, source: source) else { return nil }
        latest = catalog
        return catalog
    }
}

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Leads from the page of a live source to its series that are saved.
struct SavedSeriesDestination: Hashable {
    let sourceID: String
}

/// The page of a live source in Library: the server's first list, below the way to what is saved, or its answer to a
/// query.
struct LiveCatalogPage: View {
    let catalog: LiveCatalog
    /// What the server is asked. Empty while nothing is searched. Nil while a search of everything covers the page,
    /// which then stays below it, so that the first list is where it was when that search is cleared.
    let query: String?
    /// Without the chips, a picker widens a search.
    let showsChips: Bool

    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let isFirstListInView = catalog.isFirstListInView(
            query: query, isAppActive: scenePhase == .active, in: environment
        )
        let found = query.flatMap { catalog.search.contents(for: $0) }
        let isSearching = query?.isEmpty == false
        let showsFirstList = catalog.showsFirstList(for: query)
        ZStack {
            // It stays while it is not shown, so that it is where it was when the query is cleared.
            firstList(isCovered: !showsFirstList)
                .opacity(showsFirstList ? 1 : 0)
                .allowsHitTesting(showsFirstList)
                .accessibilityHidden(!showsFirstList)
            if let found {
                self.found(found)
            }
        }
        .pinnedStrip(
            isShown: showsChips || isSearching,
            spaceBelowChips: PinnedStrip.margin + (showsChips ? ChipRow.verticalMargin : 0)
        ) {
            Group {
                if showsChips {
                    ScopeChipStrip(searching: isSearching)
                        // It would cut the chips' shadows off, which shows as a band.
                        .scrollClipDisabled()
                } else {
                    SearchScopePicker()
                }
            }
            .padding(.vertical, PinnedStrip.margin)
        }
        .task(id: query) {
            if let query { await catalog.search.run(query) }
        }
        // Begins each time that the page appears, so a return from another page or source is an occasion too.
        .task(id: isFirstListInView) {
            if isFirstListInView { await catalog.root.reloadIfOld() }
        }
        .opacity(query == nil ? 0 : 1)
        .allowsHitTesting(query != nil)
        .accessibilityHidden(query == nil)
        // Another root begins from nothing. Its address can be the same, and the list would not load then.
        .id(ObjectIdentifier(catalog.root))
    }

    private func firstList(isCovered: Bool) -> some View {
        let rows = catalog.rows(in: environment)
        return OPDSFeedList(
            page: catalog.root, contents: rows.below, isCovered: isCovered, showsVersion: query != nil,
            hasFirstRows: rows.savedSeries != nil
        ) {
            if let count = rows.savedSeries {
                Section {
                    NavigationLink(value: SavedSeriesDestination(sourceID: catalog.source.id)) {
                        LabeledContent {
                            Text("\(count)")
                                .monospacedDigit()
                        } label: {
                            Label("Saved in Library", systemImage: "books.vertical")
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func found(_ contents: LiveCatalogSearch.AnswerState) -> some View {
        switch contents {
        case .waiting:
            ProgressView("Searching \(catalog.source.name)…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        case .failed(let message):
            OPDSFailureView(title: "Unable to Search", message: message) {
                if let query { await catalog.search.run(query) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(TaiyakuTheme.surfaceGrouped.ignoresSafeArea())
        case .answer(let page):
            OPDSFeedList(page: page, answerOf: catalog.search)
                // The answer to another query begins at its top.
                .id(ObjectIdentifier(page))
        }
    }
}
#endif
