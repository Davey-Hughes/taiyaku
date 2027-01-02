import CoreModels
import Foundation
import OPDSClient

/// The rest of a series' list on its way.
struct SeriesListReading {
    let sourceID: String
    let seriesID: String
    /// That of the source when it began.
    let revision: Int?
    let task: Task<Void, Never>
}

extension AppEnvironment {
    /// A list that never ends, or a very long one, would otherwise keep the server busy for a book that is open already.
    static let mostPagesReadOn = 20

    /// Reads the list on from `nextPage` and saves each page. One at a time for each series.
    ///
    /// `book` is the one of the list that a person has opened or downloaded, and `seriesID` the series that the library
    /// has it in. Of each page the books are saved that the list has in one series with it, as for the first pages.
    ///
    /// A list of another series than that one is not read on.
    ///
    /// Returns at once, and tells no failure: the next volume is then offered as far as the list was read. The reader goes
    /// by `dataVersion`, so it offers what comes from here at the reload after the first page that brings something, and
    /// the rest at the one after the last page.
    func readOn(_ list: OPDSSeriesList, of source: Source, intoSeries seriesID: String, after book: OPDSPublication) {
        let revision = sourceRevision(for: source.id)
        guard list.nextPage != nil, !hasMoved(source),
              let sharedSeriesID = try? sharedSeriesID(of: list, with: book, savedIn: seriesID, sourceID: source.id),
              !seriesListReadings.values.contains(where: { $0.seriesID == sharedSeriesID && $0.revision == revision })
        else { return }
        let id = UUID()
        let task = Task {
            await readPages(of: list, sourceID: source.id, revision: revision, seriesID: seriesID, after: book)
            seriesListReadings[id] = nil
        }
        seriesListReadings[id] = SeriesListReading(
            sourceID: source.id, seriesID: sharedSeriesID, revision: revision, task: task
        )
    }

    /// The series that the books of `list` go into which it has in one series with `book`. Nil when the list is not for
    /// them, because the library has `book` in another series. Whoever uses a list asks here first.
    func sharedSeriesID(
        of list: OPDSSeriesList, with book: OPDSPublication, savedIn seriesID: String, sourceID: String
    ) throws -> String? {
        list.sharedSeriesID(
            with: book, savedIn: seriesID, titled: try catalogStore.fetchSeries(id: seriesID, sourceID: sourceID)?.title,
            sourceID: sourceID
        )
    }

    /// For tests.
    func seriesListsAreRead() async {
        while let reading = seriesListReadings.values.first {
            await reading.task.value
        }
    }

    private func readPages(
        of list: OPDSSeriesList, sourceID: String, revision: Int?, seriesID: String, after book: OPDSPublication
    ) async {
        var (nextPage, addressesRead) = (list.nextPage, list.addressesRead)
        // What Library does not show yet.
        var (isChanged, movesABook) = (false, false)
        var isReloaded = false
        do {
            for _ in 0..<Self.mostPagesReadOn {
                // Nothing may wait between the look at the source and the request: an address from before an edit could get
                // the sign-in from after it.
                guard let page = nextPage,
                      addressesRead.insert(OPDSNavigationLinkFilter.normalizedURLString(page)).inserted,
                      let asked = try sourceToReadOn(sourceID, revision: revision, after: book)
                else { break }
                let feed = try await makeOPDSAdapter().detectAndFetchFeed(
                    url: page, authHeader: authHeader(for: asked.source)
                ).feed
                guard let (source, volumeID) = try sourceToReadOn(sourceID, revision: revision, after: book) else { break }
                let saved = try saveSeriesList(
                    book,
                    from: OPDSSeriesList(
                        series: list.series, books: feed.publications + feed.groups.flatMap(\.publications), nextPage: nil
                    ),
                    source: source, isLive: source.browsesLive, volumeID: volumeID, seriesID: seriesID, fileURL: nil,
                    isFurtherPage: true
                )
                isChanged = isChanged || saved.isChanged
                movesABook = movesABook || saved.movesABook
                // The next volume is mostly on the first page that brings something, and the person can be at the end of
                // the book already. A reload after each page would hold up the reader as often.
                if isChanged, !isReloaded {
                    reloadFromStore(preservingLibraryMembership: !movesABook)
                    (isChanged, movesABook, isReloaded) = (false, false, true)
                }
                nextPage = feed.nextURL
            }
        } catch {
            // The pages before it are saved.
        }
        if isChanged { reloadFromStore(preservingLibraryMembership: !movesABook) }
    }

    /// The source as it is now, and the ID that the library has for `book`. Nil when the list is not to be read on: the
    /// source was edited, switched or deleted, `book` could not be saved, or a refresh has found it, which then knows more
    /// of the series than the list does.
    private func sourceToReadOn(
        _ id: String, revision: Int?, after book: OPDSPublication
    ) throws -> (source: Source, volumeID: String)? {
        guard sourceRevision(for: id) == revision, let source = source(id: id) else { return nil }
        let volumeID = try catalogStore.ids(
            listedAs: OPDSAdapter.volumeID(of: book, sourceID: id), title: book.title, sourceID: id
        ).volume
        guard try catalogStore.fetchVolume(id: volumeID) != nil else { return nil }
        if try !source.browsesLive && catalogStore.hasBeenFound(volumeID: volumeID) { return nil }
        return (source, volumeID)
    }
}
