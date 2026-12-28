import CoreModels
import Foundation
import OPDSClient
import Storage

/// Which of the dates that the lists of an OPDS source give their series tell of changes.
///
/// A server can give each series the date of an import, or 1970 where it has none. A few series with dates that move would
/// prove the dates for those too, and new books in them would wait for the next full read.
struct OPDSSeriesDates {
    /// Too low a number only costs time, and too high a one can miss books. The spec
    /// `2026-12-25-ios-quick-refresh-design.md` tells in part 3 how the number was found.
    static let seriesThatMakeADateNone = 50

    private enum Moment: Hashable {
        /// Since 1970.
        case second(Int)
        /// For one that cannot be read.
        case text(String)
    }

    /// As the server wrote them.
    private var dates: Set<String> = []

    /// `entries` are all that are known of the source at one time.
    init(of entries: some Sequence<OPDSSeriesEntry>) {
        let formatter = ISO8601DateFormatter()
        func moment(_ text: String) -> Moment {
            // The fraction can have any number of digits.
            let whole = text.replacing(/[.,]\d+/, with: "")
            // Without a time zone, or with the day alone, it is taken for UTC.
            for end in ["", "Z", "T00:00:00Z"] {
                if let date = formatter.date(from: whole + end) {
                    return .second(Int(date.timeIntervalSince1970.rounded(.down)))
                }
            }
            return .text(text)
        }
        var moments: [String: Moment] = [:]
        // By address, because a series in two libraries is one.
        var series: [Moment: Set<String>] = [:]
        for entry in entries {
            guard let text = entry.updated else { continue }
            let found = moments[text] ?? moment(text)
            moments[text] = found
            series[found, default: []].insert(entry.address)
        }
        let firstDay = 0..<24 * 60 * 60
        for (text, moment) in moments {
            if case .second(let second) = moment, firstDay.contains(second) { continue }
            if series[moment, default: []].count < Self.seriesThatMakeADateNone { dates.insert(text) }
        }
    }

    /// The date of one of the entries, or `nil` if it tells nothing of the series.
    func date(of entry: OPDSSeriesEntry) -> String? {
        entry.updated.flatMap { dates.contains($0) ? $0 : nil }
    }
}

extension OPDSReadingPlan {
    /// A rotation comes round in ten refreshes, or sooner for a small source.
    private static let shareOfARotation = 10
    private static let leastSeriesOfARotation = 50

    /// What the crawl of a refresh reads. It goes through all entries of the source, so it does not run on the actor of the
    /// caller.
    ///
    /// `stored` are the entries of the last reads, and `foundVolumeIDs` the books that they found, as the crawl names them
    /// (`CatalogStore.opdsListingsOfFoundVolumes`).
    static func plan(
        for kind: OPDSReadKind, signals: OPDSRefreshSignals, stored: [StoredOPDSEntry], foundVolumeIDs: Set<String>
    ) async -> OPDSReadingPlan {
        // One whose books are still to be read is known by no entry.
        var known = stored.filter { $0.booksReadAt != nil }.map(\.entry)
        var newestBooks = OPDSKnownCatalog.Use.ignore
        var alsoRead: Set<String> = []
        switch kind {
        case .full:
            return .everything
        case .quick(.date):
            // Of all entries, because one whose books are still to be read has the date all the same.
            let dates = OPDSSeriesDates(of: stored.lazy.map(\.entry))
            known.removeAll { dates.date(of: $0) == nil }
        case .quick(.count):
            known.removeAll { $0.count == nil }
        case .quick(.newestWithSeries):
            newestBooks = .readTheirSeries
        case .quick(.newest):
            newestBooks = .stopIfAnyIsNew
        case .rotation:
            alsoRead = seriesReadLongestAgo(among: stored)
        }
        let datesAreOfTheRequest = signals.datesAreOfTheRequest == true
        return .changes(OPDSKnownCatalog(
            entries: Set(datesAreOfTheRequest ? known.map(\.withoutDate) : known),
            alsoRead: alsoRead,
            newestBooks: newestBooks,
            knownVolumeIDs: foundVolumeIDs.union(signals.newestBooksNotFound ?? []),
            datesAreOfTheRequest: datesAreOfTheRequest
        ))
    }

    /// The addresses of the series that a rotation reads though their entries stayed the same.
    private static func seriesReadLongestAgo(among stored: [StoredOPDSEntry]) -> Set<String> {
        let addresses = Set(stored.map(\.entry.address))
        // A series in two libraries is read once for both.
        let readAt = stored.reduce(into: [String: Date]()) { dates, entry in
            guard let date = entry.booksReadAt else { return }
            dates[entry.entry.address] = min(date, dates[entry.entry.address] ?? date)
        }
        let count = max(leastSeriesOfARotation, (addresses.count + shareOfARotation - 1) / shareOfARotation)
        return Set(readAt.sorted { ($0.value, $0.key) < ($1.value, $1.key) }.prefix(count).map(\.key))
    }
}

extension OPDSSeriesEntry {
    var withoutDate: OPDSSeriesEntry {
        OPDSSeriesEntry(libraryID: libraryID, address: address, title: title, updated: nil, count: count)
    }
}

extension OPDSLibraryIndex {
    /// Whether a crawl that was to read what changed could tell that.
    var tellsWhatChanged: Bool {
        guard outcome == .changes else { return false }
        // A server can list nothing for a moment, and that would look as if nothing had changed.
        return !gaps.hidesNothing || !(unchanged.isEmpty && readings.isEmpty && volumes.isEmpty)
    }

    /// Whether each of `newBooks` was found, or its series is stored as still to be read.
    var hasDealtWithNewBooks: Bool {
        let found = Set(volumes.map(\.id))
        let stillToRead = Set(readings.filter { !$0.isWhole }.map(\.entry.address))
        return newBooks.allSatisfy { found.contains($0.key) || stillToRead.contains($0.value) }
    }

    /// `nil` for a crawl that read everything.
    var partial: OPDSPartialCrawl? {
        guard outcome != .full else { return nil }
        return OPDSPartialCrawl(readings: readings, unchanged: unchanged, namesAllSeries: namesAllSeries)
    }
}
