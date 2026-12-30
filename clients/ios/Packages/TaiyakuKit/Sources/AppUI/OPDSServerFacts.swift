import CoreModels
import OPDSClient

/// What the refreshes of an OPDS source found of its catalog, and nothing else keeps.
struct OPDSServerFacts: Codable, Equatable {
    /// Taken from the lists of a full read, because opening a book fills in what they lack in the database.
    struct FullRead: Codable, Equatable {
        /// By address, so that a series in two libraries is one.
        let series, seriesWithDate, seriesWithCount: Int
        let comics, comicsThatStream, comicsWithPageCount: Int
        let linksToNewestBooks: Bool?
    }

    private(set) var version: OPDSVersion?
    private(set) var fullRead: FullRead?

    /// These facts with what `index` shows. It goes through all series of the source, so it does not run on the actor of
    /// the caller.
    func noting(_ index: OPDSLibraryIndex) async -> OPDSServerFacts {
        var facts = self
        facts.note(index)
        return facts
    }

    mutating func note(_ index: OPDSLibraryIndex) {
        version = index.version ?? version
        // The same condition by which the signals count a full read.
        guard index.hasReadAllLists, !index.volumes.isEmpty else { return }
        let entries = index.readings.map(\.entry)
        let dates = OPDSSeriesDates(of: entries)
        let comics = index.volumes.filter { $0.mediaKind == .comic }
        // The comics can be in the lists that failed, and without a number of them Info has no rows on their pages.
        let known = comics.isEmpty && index.gaps.failedFeeds > 0 ? fullRead : nil
        fullRead = FullRead(
            series: Set(entries.map(\.address)).count,
            seriesWithDate: Set(entries.filter { dates.date(of: $0) != nil }.map(\.address)).count,
            seriesWithCount: Set(entries.filter { $0.count != nil }.map(\.address)).count,
            comics: known?.comics ?? comics.count,
            comicsThatStream: known?.comicsThatStream
                ?? comics.count { $0.editions.first?.streamMetadata != nil },
            comicsWithPageCount: known?.comicsWithPageCount
                ?? comics.count { $0.editions.first.map { $0.pageCount > 0 } ?? false },
            linksToNewestBooks: index.linksToNewestBooks
        )
    }
}
