import CoreModels
import Foundation
import OPDSClient
import Storage

/// What the refreshes of an OPDS source have shown of how its server tells of changes.
///
/// A signal that is proven wrongly makes the app miss books, and one that is lost wrongly only costs time. So a read that
/// leaves a doubt proves nothing. A lost signal starts at zero with the next full read.
struct OPDSRefreshSignals: Codable, Equatable {
    enum State: String, Codable {
        case unknown, proven, lost
    }

    enum Signal {
        case date, count, newestWithSeries, newest
    }

    /// What a refresh read, and what the library had of the source before the refresh stored anything. Afterwards the new
    /// books are no longer new.
    struct Read {
        /// A book by its ID in the library, or by that of the crawl while the library does not have it. The two are kept
        /// apart, because a book that moved has its former address for its ID, and a new one can be there now.
        fileprivate enum Book: Hashable {
            case stored(String), found(String)
        }

        let index: OPDSLibraryIndex
        let stored: [StoredOPDSEntry]
        /// The IDs in the library, by those of the crawl.
        var ids: [String: String]
        /// When a refresh first found each volume, by its ID in the library.
        private(set) var firstSeen: [String: Date]
        let isFull: Bool
        let startedAt: Date

        /// Takes in that one volume was made of two, so that a book is not new because the other one of them was kept.
        mutating func note(_ join: VolumeJoin) {
            guard let date = firstSeen.removeValue(forKey: join.droppedID) else { return }
            firstSeen[join.keptID] = min(date, firstSeen[join.keptID] ?? date)
        }

        /// `id` is that of the crawl.
        fileprivate func firstSeen(_ id: String) -> Date? {
            ids[id].flatMap { firstSeen[$0] }
        }

        /// The crawl can have found a book at several addresses, with an ID for each. `id` is one of those.
        fileprivate func book(_ id: String) -> Book {
            ids[id].map(Book.stored) ?? .found(id)
        }
    }

    private static let seriesThatProveDates = 3
    private static let booksThatProveNewest = 3

    private(set) var date = State.unknown
    private(set) var count = State.unknown
    private(set) var newest = State.unknown
    /// Whether the list of newest books named the series of every new book so far.
    private(set) var newestNamesSeries = false
    /// The addresses of the series that got new books and another date, no more than prove the dates. By address, because
    /// one series alone, however often it gets books, says nothing of the others.
    private(set) var seriesWithMovedDate: Set<String> = []
    /// What the last read that could tell found of the dates: whether they are the time of the request. Optional like
    /// each new field here, because signals that do not decode have to be learned anew.
    private(set) var datesAreOfTheRequest: Bool?
    /// How many new books the list of newest books had.
    private(set) var newBooksListed = 0
    /// How many full reads (`OPDSLibraryIndex.hasReadAllLists`) found a book.
    private(set) var fullReads = 0
    private(set) var lastFullReadAt: Date?
    /// How many lists with books that belong to no series the last of them read.
    private(set) var otherListCount = 0
    /// Whether the last of them found a list of series. A server can list its series without a sign that they are, and
    /// then its dates and counts are not known.
    private(set) var listsSeries: Bool?
    /// `OPDSLibraryIndex.newestBooksNotFound` of the last of them. No later read stores these books either, so they would
    /// look new each time that the list of newest books is asked.
    private(set) var newestBooksNotFound: Set<String>?
    /// Whether more than a tenth of the series had no date of their own (`OPDSSeriesDates`) in the last of them. Only full
    /// reads may change it, because it can make the newest books take over from the dates. Books that the reads by dates
    /// stored could then hide older ones that they missed, and a full read finds those.
    private(set) var manySeriesHaveNoDate: Bool?

    /// The proven signal that saves the most.
    var best: Signal? {
        // A refresh by dates reads each series without one, every time.
        if date == .proven, !(manySeriesHaveNoDate == true && newest == .proven) { return .date }
        if count == .proven { return .count }
        guard newest == .proven else { return nil }
        return newestNamesSeries ? .newestWithSeries : .newest
    }

    /// These signals with what `read` shows. It goes through all volumes of the source, so it does not run on the actor
    /// of the caller.
    func noting(_ read: Read) async -> OPDSRefreshSignals {
        var signals = self
        signals.note(read)
        return signals
    }

    mutating func note(_ read: Read) {
        noteDates(read)
        noteCounts(read)
        noteNewest(read)
        guard read.isFull, !read.index.volumes.isEmpty else { return }
        fullReads += 1
        otherListCount = read.index.otherListCount
        listsSeries = !read.index.readings.isEmpty
        newestBooksNotFound = read.index.newestBooksNotFound
        manySeriesHaveNoDate = Self.manyHaveNoDate(read.index.readings.map(\.entry))
        // As the store keeps the time at which a volume was found. The way there and back can round a date up, and the
        // books of this read would be newer than it.
        lastFullReadAt = Date(timeIntervalSince1970: read.startedAt.timeIntervalSince1970)
    }

    /// These signals with only what `later` has lost of them, to be saved before the books of the read that shows it. If
    /// the save is cut off, some of those books can have been noted as seen, and no later read could tell any more that
    /// the server kept quiet about them.
    func withLosses(of later: OPDSRefreshSignals) -> OPDSRefreshSignals {
        var signals = self
        if later.date == .lost { signals.loseDate() }
        // It is why the dates are lost.
        if later.datesAreOfTheRequest == true { signals.datesAreOfTheRequest = true }
        // A count is decided anew by each full read, so it can go without being lost.
        if later.count == .lost || count == .proven { signals.count = later.count }
        if later.newest == .lost { signals.loseNewest() }
        signals.newestNamesSeries = signals.newestNamesSeries && later.newestNamesSeries
        return signals
    }

    private mutating func loseDate() {
        date = .lost
        seriesWithMovedDate = []
    }

    private mutating func loseNewest() {
        newest = .lost
        newBooksListed = 0
        newestNamesSeries = false
    }

    private mutating func noteDates(_ read: Read) {
        datesAreOfTheRequest = read.index.datesAreOfTheRequest ?? datesAreOfTheRequest
        // A read that could not tell goes by the last answer. The time of the request moves with each new book, so three
        // series would soon prove it.
        guard datesAreOfTheRequest != true else {
            loseDate()
            return
        }
        if date == .lost {
            guard read.isFull else { return }
            date = .unknown
        }
        var entries: [String: [String: OPDSSeriesEntry]] = [:]
        // One whose books were not all read has books that only look new.
        for stored in read.stored where stored.booksReadAt != nil {
            entries[stored.entry.libraryID, default: [:]][stored.entry.address] = stored.entry
        }
        // A read of what changed has readings of that alone.
        let present = read.index.readings.map(\.entry) + read.index.unchanged
        let (datesBefore, datesNow) = (OPDSSeriesDates(of: read.stored.lazy.map(\.entry)), OPDSSeriesDates(of: present))
        /// The new books of each series whose date moved, by its address.
        var moved: [String: Set<Read.Book>] = [:]
        for reading in read.index.readings where reading.isWhole {
            // One without a date, now or before, says nothing of the others. It has to be read each time whatever they prove.
            guard let before = entries[reading.entry.libraryID]?[reading.entry.address].flatMap(datesBefore.date),
                  let now = datesNow.date(of: reading.entry)
            else {
                continue
            }
            let new = reading.volumeIDs.filter { read.firstSeen($0) == nil }
            guard !new.isEmpty else { continue }
            guard now != before else {
                loseDate()
                return
            }
            moved[reading.entry.address, default: []].formUnion(new.map(read.book))
        }
        // One date for all is that of the catalog, not of a series.
        guard Set(present.compactMap(\.updated)).count > 1 else { return }
        // Lists can name one series under two addresses, and both then have its new books. Those of the series that an
        // earlier read counted come first, or the other address would count in this one.
        var counted = Set(
            read.index.readings.filter { seriesWithMovedDate.contains($0.entry.address) }.flatMap(\.volumeIDs).map(read.book)
        )
        // The list at the address that counted can have failed or been left out, and then the title is all that tells.
        let titles = Dictionary(grouping: read.stored.map(\.entry) + present, by: \.address)
            .mapValues { Set($0.map(\.title)) }
        var countedTitles = seriesWithMovedDate.reduce(into: Set<String>()) { $0.formUnion(titles[$1] ?? []) }
        for (address, books) in moved.sorted(by: { $0.key < $1.key }) {
            guard seriesWithMovedDate.count < Self.seriesThatProveDates else { break }
            let titles = titles[address] ?? []
            guard books.isDisjoint(with: counted), titles.isDisjoint(with: countedTitles) else { continue }
            seriesWithMovedDate.insert(address)
            counted.formUnion(books)
            countedTitles.formUnion(titles)
        }
        if seriesWithMovedDate.count == Self.seriesThatProveDates { date = .proven }
    }

    private static func manyHaveNoDate(_ entries: [OPDSSeriesEntry]) -> Bool {
        let dates = OPDSSeriesDates(of: entries)
        // By address, because a series in two libraries is one.
        let undated = Set(entries.filter { dates.date(of: $0) == nil }.map(\.address))
        return undated.count * 10 > Set(entries.map(\.address)).count
    }

    private mutating func noteCounts(_ read: Read) {
        let readings = read.index.readings
        let counted = readings.filter { $0.isWhole && $0.entry.count != nil }
        if counted.contains(where: { $0.entry.count != $0.volumeIDs.count }) {
            count = .lost
        } else if read.isFull {
            // Of all series, so that lists that failed leave a doubt.
            count = !counted.isEmpty && counted.count * 10 >= readings.count * 9 ? .proven : .unknown
        }
    }

    /// Only for full reads. Another one can have stored some of the new books, and then a page with none but those stands
    /// before the page of an older new one.
    private mutating func noteNewest(_ read: Read) {
        guard read.isFull, let list = read.index.newestBooks, let lastFullReadAt else { return }
        if newest == .lost { newest = .unknown }
        let new = Set(read.index.volumes.lazy.map(\.id).filter { id in
            read.firstSeen(id).map { $0 > lastFullReadAt } ?? true
        }.map(read.book))
        guard !new.isEmpty else { return }
        // A quick refresh reads no further than this.
        let pages = list.pages.prefix { $0.contains { new.contains(read.book($0.volumeID)) } }
        let listed = pages.joined().filter { new.contains(read.book($0.volumeID)) }
        guard new.isSubset(of: listed.map { read.book($0.volumeID) }) else {
            // Without a page that ends it, the rest of the list can have the book.
            if pages.count < list.pages.count || !list.isCutOff { loseNewest() }
            return
        }

        let readings = Dictionary(grouping: read.index.readings, by: \.entry.title)
        let named = listed.filter { listing in
            guard let name = listing.seriesName, let series = readings[name] else { return false }
            let book = read.book(listing.volumeID)
            // One series can stand in two libraries. A name that leads to a series without the book is none.
            return Set(series.map(\.entry.address)).count == 1
                && series.contains { $0.volumeIDs.contains { read.book($0) == book } }
        }
        let namesAll = new.isSubset(of: named.map { read.book($0.volumeID) })
        newestNamesSeries = namesAll && (newBooksListed == 0 || newestNamesSeries)
        newBooksListed += new.count
        if newBooksListed >= Self.booksThatProveNewest { newest = .proven }
    }
}

extension OPDSLibraryIndex {
    /// Leaves dates that are the time of the request out of the entries, which would all look changed at each refresh.
    /// `lastKnown` is what an earlier read found of them, for a crawl that could not tell.
    mutating func dropDatesOfTheRequest(lastKnown: Bool?) {
        guard datesAreOfTheRequest ?? lastKnown == true else { return }
        readings = readings.map { reading in
            OPDSSeriesReading(
                entry: reading.entry.withoutDate, volumeIDs: reading.volumeIDs, isWhole: reading.isWhole
            )
        }
    }
}
