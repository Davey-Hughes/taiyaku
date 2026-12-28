import CoreModels
import Foundation
@testable import OPDSClient
import Storage
import Testing
@testable import AppUI

/// What the reads of an OPDS source prove of its server, and what they take back.
struct OPDSRefreshSignalsTests {
    private typealias Signals = OPDSRefreshSignals

    /// A series as a list has it, with its books.
    private struct Listed {
        var key: String
        var date: String?
        var count: Int?
        var books: [String]
        var library = ""
        var title: String?
        var isWhole = true

        var entry: OPDSSeriesEntry {
            OPDSSeriesEntry(
                libraryID: library, address: "https://books.example/\(key)", title: title ?? key, updated: date, count: count
            )
        }
    }

    /// A server, and the library that its reads fill.
    private struct ReadSource {
        var signals = Signals()
        var stored: [StoredOPDSEntry] = []
        var firstSeen: [String: Date] = [:]
        var day = 0

        /// Reads the catalog a day later. The library has each book under the ID that the crawl gives it.
        @discardableResult
        mutating func read(
            _ series: [Listed], unchanged: [Listed] = [], loose: [String] = [], newest: [[(String, String?)]]? = nil,
            isCutOff: Bool = false,
            isFull: Bool = true, datesAreOfTheRequest: Bool? = false, otherLists: Int = 2
        ) -> Signals {
            day += 1
            let date = Date(timeIntervalSinceReferenceDate: Double(day) * 86_400)
            let ids = Set(series.flatMap(\.books) + loose)
            var index = OPDSLibraryIndex(
                series: [],
                volumes: ids.sorted().map { Volume(id: $0, sourceID: "opds", seriesID: "all", title: $0) },
                editions: [], feedCount: 1, gaps: OPDSCrawlGaps(),
                readings: series.map {
                    OPDSSeriesReading(entry: $0.entry, volumeIDs: Set($0.books), isWhole: $0.isWhole)
                },
                otherListCount: otherLists, hasReadAllLists: isFull,
                newestBooks: newest.map { pages in
                    OPDSNewestBooks(
                        pages: pages.map { $0.map { (volumeID: $0.0, seriesName: $0.1) } }, isCutOff: isCutOff
                    )
                },
                datesAreOfTheRequest: datesAreOfTheRequest, unchanged: Set(unchanged.map(\.entry))
            )
            index.dropDatesOfTheRequest(lastKnown: signals.datesAreOfTheRequest)
            signals.note(Signals.Read(
                index: index, stored: stored, ids: Dictionary(uniqueKeysWithValues: ids.map { ($0, $0) }),
                firstSeen: firstSeen, isFull: isFull, startedAt: date
            ))
            stored = stored.filter { index.unchanged.contains($0.entry) } + index.readings.map {
                StoredOPDSEntry(entry: $0.entry, booksReadAt: $0.isWhole ? date : nil, volumeIDs: $0.volumeIDs)
            }
            for id in ids where firstSeen[id] == nil { firstSeen[id] = date }
            return signals
        }
    }

    /// Series that all have a first book and the date 1, except those that are given.
    private static func catalog(_ keys: String, _ changed: Listed...) -> [Listed] {
        keys.map(String.init).map { key in
            changed.first { $0.key == key } ?? Listed(key: key, date: "1", books: [key + "1"])
        }
    }

    private static func grown(_ key: String, date: String? = "2") -> Listed {
        Listed(key: key, date: date, books: [key + "1", key + "2"])
    }

    // MARK: - Dates

    @Test("Dates are proven once three series got new books and another date, in one read or in three", arguments: [false, true])
    func dateIsProvenByThreeSeries(inOneRead: Bool) {
        var source = ReadSource()
        source.read(Self.catalog("abcd"))
        #expect(source.signals.date == .unknown)
        if inOneRead {
            source.read(Self.catalog("abcd", Self.grown("a"), Self.grown("b"), Self.grown("c")))
        } else {
            source.read(Self.catalog("abcd", Self.grown("a")))
            // Of a read that is not full as well.
            source.read(Self.catalog("abcd", Self.grown("a"), Self.grown("b")), isFull: false)
            #expect(source.signals.date == .unknown)
            #expect(source.signals.seriesWithMovedDate.count == 2)
            #expect(source.signals.best == nil)
            source.read(Self.catalog("abcd", Self.grown("a"), Self.grown("b"), Self.grown("c")))
        }
        #expect(source.signals.date == .proven)
        #expect(source.signals.best == .date)
    }

    @Test("One series proves nothing, however many reads show a new book of it, and no more than three are kept")
    func oneSeriesProvesNothing() {
        var source = ReadSource()
        var a = Listed(key: "a", date: "1", books: ["a1"])
        source.read(Self.catalog("abcde", a))
        for date in 2...4 {
            a.date = String(date)
            a.books.append("a\(date)")
            source.read(Self.catalog("abcde", a))
            #expect(source.signals.date == .unknown)
            #expect(source.signals.seriesWithMovedDate == [a.entry.address])
        }
        let others = "bcde".map { Self.grown(String($0)) }
        source.read(Self.catalog("abcde", a, others[0], others[1], others[2], others[3]))
        #expect(source.signals.date == .proven)
        #expect(source.signals.seriesWithMovedDate == [a.entry.address, others[0].entry.address, others[1].entry.address])
    }

    @Test("A series in two libraries counts once")
    func seriesInTwoLibraries() {
        func listed(_ series: Listed) -> [Listed] {
            var other = series
            other.library = "manga"
            return Self.catalog("bcd") + [series, other]
        }
        var source = ReadSource()
        source.read(listed(Listed(key: "a", date: "1", books: ["a1"])))
        source.read(listed(Self.grown("a")))
        #expect(source.signals.seriesWithMovedDate.count == 1)
    }

    @Test("One series with a new book and its old date loses the dates, and one without a date does not", arguments: ["1", nil])
    func dateIsLostByOneThatDidNotMove(date: String?) {
        var source = ReadSource()
        let before = Listed(key: "d", date: date, books: ["d1"])
        source.read(Self.catalog("abcde", before))
        let grown = [Self.grown("a"), Self.grown("b"), Self.grown("c")]
        source.read(Self.catalog("abcde", grown[0], grown[1], grown[2], before))
        #expect(source.signals.date == .proven)
        source.read(
            Self.catalog("abcde", grown[0], grown[1], grown[2], Self.grown("d", date: date), Self.grown("e")),
            isFull: false
        )
        #expect(source.signals.date == (date == nil ? .proven : .lost))
        #expect(source.signals.seriesWithMovedDate.count == (date == nil ? 3 : 0))
        #expect(source.signals.best == (date == nil ? .date : nil))
    }

    @Test("A date that comes or goes with a new book says nothing", arguments: [false, true])
    func dateThatWasNotThereIsNoEvidence(comes: Bool) {
        var source = ReadSource()
        let before = Listed(key: "a", date: comes ? nil : "1", books: ["a1"])
        source.read(Self.catalog("abc", before))
        source.read(Self.catalog("abc", Self.grown("a", date: comes ? "1" : nil), Self.grown("b")))
        #expect(source.signals.date == .unknown)
        #expect(source.signals.seriesWithMovedDate.count == 1)
    }

    @Test("A book that is gone says nothing of the dates, and neither does a series that was not read to the end")
    func removedBookIsNoEvidence() {
        var source = ReadSource()
        source.read(Self.catalog("abc", Self.grown("a", date: "1"), Self.grown("b", date: "1")))
        source.read(Self.catalog("abc", Listed(key: "a", date: "2", books: ["a1"])))
        #expect(source.signals.seriesWithMovedDate.isEmpty)
        #expect(source.signals.date == .unknown)

        // Its second book was not found the first time, and the third not the second time.
        var cut = Listed(key: "c", date: "1", books: ["c1"], isWhole: false)
        source.read(Self.catalog("abc", cut))
        cut = Self.grown("c", date: "1")
        source.read(Self.catalog("abc", cut))
        // Looked at here too, because the next full read starts anew.
        #expect(source.signals.date == .unknown)
        cut.books.append("c3")
        cut.isWhole = false
        source.read(Self.catalog("abc", cut))
        #expect(source.signals.date == .unknown)
    }

    @Test("Dates that are the time of the request are lost, and stay out of the entries")
    func datesOfTheRequestAreLost() {
        var source = ReadSource()
        source.read(Self.catalog("abcd"))
        source.read(Self.catalog("abcd", Self.grown("a"), Self.grown("b"), Self.grown("c")))
        #expect(source.signals.date == .proven)
        source.read(Self.catalog("abcd"), isFull: false, datesAreOfTheRequest: true)
        #expect(source.signals.date == .lost)
        #expect(source.stored.count == 4)
        #expect(source.stored.allSatisfy { $0.entry.updated == nil })
    }

    @Test("Whether the dates are those of the request is kept until a read can tell it anew")
    func datesOfTheRequestAreRemembered() throws {
        var source = ReadSource()
        source.read(Self.catalog("ab"), datesAreOfTheRequest: nil)
        #expect(source.signals.datesAreOfTheRequest == nil)
        for known in [false, true, false] {
            let before = source.signals
            source.read(Self.catalog("ab"), datesAreOfTheRequest: known)
            #expect(source.signals.datesAreOfTheRequest == known)
            // The reason is saved with the loss, ahead of the books.
            #expect(before.withLosses(of: source.signals).datesAreOfTheRequest == (known ? true : before.datesAreOfTheRequest))
            source.read(Self.catalog("ab"), datesAreOfTheRequest: nil)
            #expect(source.signals.datesAreOfTheRequest == known)
        }
        // Signals from before it was kept are not lost.
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(source.signals)) as? [String: Any]
        )
        #expect(object.removeValue(forKey: "datesAreOfTheRequest") != nil)
        let old = try JSONDecoder().decode(Signals.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.datesAreOfTheRequest == nil && old.fullReads == source.signals.fullReads)
    }

    @Test("Dates that were those of the request prove nothing until a read tells that they are not")
    func datesOfTheRequestStayUnproven() {
        /// Each series has another date in each read, and a new book for each time that its key is in `grown`.
        func series(_ grown: String, day: Int) -> [Listed] {
            "abcd".map(String.init).map { key in
                let count = 1 + grown.filter { String($0) == key }.count
                return Listed(key: key, date: "\(day) \(key)", books: (1...count).map { key + String($0) })
            }
        }
        var source = ReadSource()
        source.read(series("", day: 1), datesAreOfTheRequest: true)
        for (day, grown) in [(2, "a"), (3, "ab"), (4, "abc")] {
            source.read(series(grown, day: day), datesAreOfTheRequest: nil)
            #expect(source.signals.date == .lost)
            #expect(source.signals.seriesWithMovedDate.isEmpty)
            #expect(source.stored.count == 4)
            #expect(source.stored.allSatisfy { $0.entry.updated == nil })
        }
        // The first read that tells has nothing to compare the dates with.
        for (day, grown) in [(5, "abcd"), (6, "abcda"), (7, "abcdab")] {
            source.read(series(grown, day: day), datesAreOfTheRequest: false)
            #expect(source.signals.date == .unknown)
        }
        #expect(source.stored.allSatisfy { $0.entry.updated != nil })
        // From then on also one that cannot tell.
        source.read(series("abcdabc", day: 8), datesAreOfTheRequest: nil)
        #expect(source.signals.date == .proven)
    }

    @Test("One series under two addresses counts once, whichever of them a read before has counted")
    func oneSeriesUnderTwoAddresses() {
        func twice(_ books: [String], at keys: [String], date: String) -> [Listed] {
            Self.catalog("bcd") + keys.map { Listed(key: $0, date: date, books: books) }
        }
        var source = ReadSource()
        source.read(twice(["x1"], at: ["m", "z"], date: "1"))
        source.read(twice(["x1", "x2"], at: ["m", "z"], date: "2"))
        #expect(source.signals.seriesWithMovedDate == ["https://books.example/m"])
        // The new address comes before the one that counted.
        source.read(twice(["x1", "x2"], at: ["a", "m", "z"], date: "2"))
        source.read(twice(["x1", "x2", "x3"], at: ["a", "m", "z"], date: "3"))
        #expect(source.signals.seriesWithMovedDate == ["https://books.example/m"])
        #expect(source.signals.date == .unknown)
    }

    @Test("A date that is the same for all series proves nothing")
    func sameDateForAllProvesNothing() {
        var source = ReadSource()
        source.read(Self.catalog("abc"))
        source.read([Self.grown("a"), Self.grown("b"), Self.grown("c")])
        #expect(source.signals.date == .unknown)
        #expect(source.signals.seriesWithMovedDate.isEmpty)
    }

    @Test("Dates that were lost can be proven again, from the next full read on")
    func lostSignalCanBeProvenAgain() {
        var source = ReadSource()
        source.read(Self.catalog("abcd"))
        source.read(Self.catalog("abcd", Self.grown("a", date: "1")))
        #expect(source.signals.date == .lost)
        let grown = [Self.grown("b"), Self.grown("c"), Self.grown("d")]
        source.read(Self.catalog("abcd", grown[0], grown[1], grown[2]), isFull: false)
        #expect(source.signals.date == .lost)

        func more(_ key: String) -> Listed { Listed(key: key, date: "3", books: [key + "1", key + "2", key + "3"]) }
        source.read(Self.catalog("abcd", more("b"), more("c"), grown[2]))
        #expect(source.signals.date == .unknown)
        #expect(source.signals.seriesWithMovedDate.count == 2)
        source.read(Self.catalog("abcd", more("b"), more("c"), more("d")))
        #expect(source.signals.date == .proven)
    }

    @Test("A read of what changed counts, though it reads one series alone")
    func oneSeriesReadAlone() {
        var source = ReadSource()
        source.read(Self.catalog("abcd"))
        for key in ["a", "b", "c"] {
            let before = Self.catalog("abcd").filter { !source.signals.seriesWithMovedDate.contains($0.entry.address) }
            #expect(source.signals.date == .unknown)
            let grown = ["a", "b", "c"].prefix { $0 != key }.map { Self.grown($0) }
            source.read([Self.grown(key)], unchanged: grown + before.filter { $0.key != key }, isFull: false)
        }
        #expect(source.signals.date == .proven)
    }

    /// Which dates a series has before and after it got a book, where those of the others are one and the same.
    enum Share: CaseIterable, Sendable {
        case staysAmongThem, leavesThem, joinsThem
    }

    /// The same second, however it is written.
    private static func dateOfMany(_ number: Int) -> String {
        [
            "2026-12-01T10:00:00Z", "2026-12-01T11:00:00+01:00", "2026-12-01T10:00:00.5Z", "2026-12-01T10:00:00.123456789Z",
            "2026-12-01T10:00:00",
        ][number % 5]
    }

    @Test(
        "A date that 50 series share neither proves nor loses the dates, and one that 49 share does",
        arguments: Share.allCases, [false, true]
    )
    func datesThatManySeriesShare(share: Share, isRest: Bool) {
        for count in [49, 50] {
            let isMany = count == 50
            // Without the series that gets a book, which has the last of the numbers.
            let others = (1..<count).map { Listed(key: "s\($0)", date: Self.dateOfMany($0), books: ["b\($0)"]) }
                + [Listed(key: "live", date: "2026-12-03", books: ["l1"])]
            let own = "2026-12-02T00:00:00Z"
            let (before, after) = switch share {
            case .staysAmongThem: (Self.dateOfMany(0), Self.dateOfMany(0))
            case .leavesThem: (Self.dateOfMany(0), own)
            case .joinsThem: (own, Self.dateOfMany(0))
            }
            // One in two libraries is no other series.
            let twin = Listed(key: "s1", date: Self.dateOfMany(1), books: ["b1"], library: "manga")
            var source = ReadSource()
            source.read(others + [twin, Listed(key: "x", date: before, books: ["x1"])])
            let grown = Listed(key: "x", date: after, books: ["x1", "x2"])
            // The rest can be left out as unchanged.
            source.read(isRest ? [grown] : others + [twin, grown], unchanged: isRest ? others + [twin] : [], isFull: !isRest)
            #expect(source.signals.date == (!isMany && share == .staysAmongThem ? .lost : .unknown), "\(count)")
            let counts = !isMany && share != .staysAmongThem
            #expect(source.signals.seriesWithMovedDate == (counts ? [grown.entry.address] : []), "\(count)")
        }
    }

    @Test("The first day of 1970 is no date, however few series have it", arguments: [
        "1970-01-01T00:00:00Z", "1970-01-01T01:00:00+01:00", "1970-01-01T00:00:00.000000Z", "1970-01-01", "1970-01-01T23:59:59Z",
        "1970-01-01T00:00:00",
    ])
    func firstDayOf1970(date: String) {
        var source = ReadSource()
        source.read(Self.catalog("abc", Listed(key: "a", date: date, books: ["a1"])))
        source.read(Self.catalog("abc", Self.grown("a", date: date)))
        #expect(source.signals.date == .unknown)
        source.read(Self.catalog("abc", Listed(key: "a", date: "2", books: ["a1", "a2", "a3"])))
        #expect(source.signals.date == .unknown && source.signals.seriesWithMovedDate.isEmpty)
        // The next day is one.
        source.read(Self.catalog("abc", Listed(key: "a", date: "1970-01-02T00:00:00Z", books: ["a1"])))
        source.read(Self.catalog("abc", Listed(key: "a", date: "1970-01-02T00:00:00Z", books: ["a1", "a4"])))
        #expect(source.signals.date == .lost)
    }

    @Test("One series at two addresses counts once, though the list that counted fails or is left out", arguments: [false, true])
    func oneSeriesAtTwoAddressesCountsOnce(isLeftOut: Bool) {
        func series(_ key: String, date: String, _ count: Int, isWhole: Bool = true) -> Listed {
            Listed(key: key, date: date, books: (0..<count).map { "x\($0)" }, title: "One", isWhole: isWhole)
        }
        var source = ReadSource()
        source.read(Self.catalog("bcd") + [series("m", date: "1", 1), series("z", date: "1", 1)])
        // The list at the second address does not have the book yet.
        source.read(Self.catalog("bcd") + [series("m", date: "2", 2), series("z", date: "1", 1)])
        #expect(source.signals.seriesWithMovedDate == ["https://books.example/m"])
        let present = series("m", date: "2", isLeftOut ? 2 : 0, isWhole: isLeftOut)
        source.read(
            Self.catalog("bcd") + [series("z", date: "2", 3)] + (isLeftOut ? [] : [present]),
            unchanged: isLeftOut ? [present] : [], isFull: false
        )
        #expect(source.signals.seriesWithMovedDate == ["https://books.example/m"])
    }

    // MARK: - Counts

    @Test("Counts are proven by a full read when nine in ten series have one", arguments: [(9, true), (8, false)])
    func countNeedsNineInTen(counted: Int, isProven: Bool) {
        func series(_ counted: Int) -> [Listed] {
            (0..<10).map { Listed(key: "s\($0)", count: $0 < counted ? 1 : nil, books: ["b\($0)"]) }
        }
        var source = ReadSource()
        source.read(series(10), isFull: false)
        #expect(source.signals.count == .unknown)
        source.read(series(counted))
        #expect(source.signals.count == (isProven ? .proven : .unknown))
        #expect(source.signals.best == (isProven ? .count : nil))
        // Each full read decides anew.
        source.read(series(10))
        #expect(source.signals.count == .proven)
        source.read(series(8))
        #expect(source.signals.count == .unknown)
    }

    @Test("One wrong count loses the counts in any read, and a list that failed says nothing", arguments: [false, true])
    func oneWrongCountLosesIt(isFull: Bool) {
        var series = (0..<20).map { Listed(key: "s\($0)", count: 1, books: ["b\($0)"]) }
        var source = ReadSource()
        series[0] = Listed(key: "s0", count: 5, books: [], isWhole: false)
        source.read(series)
        #expect(source.signals.count == .proven)
        series[0] = Listed(key: "s0", count: 5, books: ["b0"])
        source.read(series, isFull: isFull)
        #expect(source.signals.count == .lost)
        series[0].count = 1
        source.read(series, isFull: false)
        #expect(source.signals.count == .lost)
        source.read(series)
        #expect(source.signals.count == .proven)
    }

    // MARK: - Newest books

    @Test("The list of newest books is proven by three new books before its first page without one")
    func newestIsProvenByThreeBooks() {
        var source = ReadSource()
        let old: [(String, String?)] = [("a1", "a"), ("b1", "b")]
        source.read(Self.catalog("ab"), newest: [[("b1", "b")], [("a1", "a")]])
        // Nothing was there to compare the first read with.
        #expect(source.signals.newest == .unknown && source.signals.newBooksListed == 0)

        source.read(Self.catalog("ab", Self.grown("a")), newest: [[("a2", "a")], old])
        #expect(source.signals.newest == .unknown && source.signals.newBooksListed == 1)
        // A list that is not there, or could not be read, says nothing, and so does a read without a new book.
        source.read(Self.catalog("ab", Self.grown("a")))
        source.read(Self.catalog("ab", Self.grown("a")), newest: [old])
        #expect(source.signals.newBooksListed == 1)

        // One book was first found by a read that was not full.
        var b = Self.grown("b")
        source.read(Self.catalog("ab", Self.grown("a"), b), newest: [old], isFull: false)
        #expect(source.signals.newBooksListed == 1)
        b.books.append("b3")
        source.read(
            Self.catalog("ab", Self.grown("a"), b), newest: [[("b3", "b"), ("a2", "a")], [("b2", "b")], old]
        )
        #expect(source.signals.newest == .proven)
        #expect(source.signals.newestNamesSeries)
        #expect(source.signals.best == .newestWithSeries)
    }

    /// Where the third of three new books stands.
    enum Place: CaseIterable, Sendable {
        case nowhere, behindAPageWithoutNewBooks, maybeAfterTheEnd
    }

    @Test("A list of newest books that leaves out a new one is lost, unless the rest of it can have that", arguments: Place.allCases)
    func newestThatLeavesOneOutIsLost(place: Place) {
        var source = ReadSource()
        source.read(Self.catalog("abc"))
        source.read(Self.catalog("abc", Self.grown("a")), newest: [[("a2", "a")], [("a1", "a")]])
        let after = Self.catalog("abc", Self.grown("a"), Self.grown("b"), Self.grown("c"))
        switch place {
        case .nowhere:
            source.read(after, newest: [[("b2", "b")]])
        case .behindAPageWithoutNewBooks:
            source.read(after, newest: [[("b2", "b")], [("a2", "a")], [("c2", "c")]], isCutOff: true)
        case .maybeAfterTheEnd:
            source.read(after, newest: [[("b2", "b")]], isCutOff: true)
        }
        #expect(source.signals.newest == (place == .maybeAfterTheEnd ? .unknown : .lost))
        #expect(source.signals.newBooksListed == (place == .maybeAfterTheEnd ? 1 : 0))
        #expect(source.signals.newestNamesSeries == (place == .maybeAfterTheEnd))
    }

    @Test("Newest books that do not all name their series are proven without them", arguments: ["", "b"])
    func newestWithoutSeries(name: String) {
        var source = ReadSource()
        source.read(Self.catalog("ab"))
        var a = Self.grown("a")
        a.books += ["a3", "a4"]
        // The name of another series would lead away from the book.
        source.read(Self.catalog("ab", a), newest: [[("a2", "a"), ("a3", name.isEmpty ? nil : name), ("a4", "a")]])
        #expect(source.signals.newest == .proven)
        #expect(!source.signals.newestNamesSeries)
        #expect(source.signals.best == .newest)
    }

    @Test("One new book without its series is enough, also when the later ones have theirs")
    func oneBookWithoutItsSeries() {
        var source = ReadSource()
        source.read(Self.catalog("ab"))
        source.read(Self.catalog("ab", Self.grown("a")), newest: [[("a2", nil)]])
        var b = Self.grown("b")
        b.books.append("b3")
        source.read(Self.catalog("ab", Self.grown("a"), b), newest: [[("b2", "b"), ("b3", "b")]])
        #expect(source.signals.best == .newest)
    }

    @Test("A new book at two addresses counts once, and is listed by either of them", arguments: [
        ["1", "2", "2 again"], ["1", "2"], ["1", "2 again"], ["1"],
    ])
    func bookAtTwoAddresses(listed: [String]) {
        var signals = Signals()
        for (day, books) in [["0"], ["0", "1", "2", "2 again"]].enumerated() {
            let index = OPDSLibraryIndex(
                series: [], volumes: books.map { Volume(id: $0, sourceID: "opds", seriesID: "all", title: $0) },
                editions: [], feedCount: 1, gaps: OPDSCrawlGaps(),
                // The list of the series has the second book at one of its addresses.
                readings: [OPDSSeriesReading(
                    entry: Listed(key: "a", books: []).entry, volumeIDs: Set(books).subtracting(["2 again"]), isWhole: true
                )],
                newestBooks: OPDSNewestBooks(
                    pages: [(day == 0 ? books : listed).map { (volumeID: $0, seriesName: "a") }], isCutOff: false
                )
            )
            let date = Date(timeIntervalSinceReferenceDate: Double(day))
            signals.note(Signals.Read(
                index: index, stored: [], ids: ["0": "0", "1": "1", "2": "2", "2 again": "2"],
                firstSeen: day == 0 ? [:] : ["0": Date(timeIntervalSinceReferenceDate: 0)], isFull: true, startedAt: date
            ))
        }
        let isLost = listed == ["1"]
        #expect(signals.newBooksListed == (isLost ? 0 : 2))
        #expect(signals.newestNamesSeries == !isLost)
        #expect(signals.newest == (isLost ? .lost : .unknown))
    }

    @Test("A new book at the address that one in the library had before is not taken for that one")
    func newBookAtAFormerAddress() {
        var signals = Signals()
        for (day, books) in [["old"], ["old", "moved"]].enumerated() {
            let index = OPDSLibraryIndex(
                series: [], volumes: books.map { Volume(id: $0, sourceID: "opds", seriesID: "all", title: $0) },
                editions: [], feedCount: 1, gaps: OPDSCrawlGaps(),
                newestBooks: OPDSNewestBooks(pages: [[(volumeID: books[day], seriesName: nil)]], isCutOff: false)
            )
            signals.note(Signals.Read(
                // The library keeps "old" for the ID of the book that moved, and does not have the new one yet.
                index: index, stored: [], ids: day == 0 ? ["old": "old"] : ["moved": "old"],
                firstSeen: day == 0 ? [:] : ["old": Date(timeIntervalSinceReferenceDate: 0)], isFull: true,
                startedAt: Date(timeIntervalSinceReferenceDate: Double(day))
            ))
        }
        #expect(signals.newest == .lost)
    }

    @Test("A title that two series have names neither, and one series in two libraries is named", arguments: [false, true])
    func twoEntriesOfOneTitleNameNoSeries(isOneSeries: Bool) {
        func series(_ books: [String]) -> [Listed] {
            [
                Listed(key: "a", books: books, title: "One"),
                Listed(key: isOneSeries ? "a" : "b", books: isOneSeries ? books : ["b1"], library: "manga", title: "One"),
            ]
        }
        var source = ReadSource()
        source.read(series(["a1"]))
        source.read(series(["a1", "a2", "a3", "a4"]), newest: [[("a2", "One"), ("a3", "One"), ("a4", "One")]])
        #expect(source.signals.newest == .proven)
        #expect(source.signals.newestNamesSeries == isOneSeries)
    }

    @Test("A book first found by the last full read is not new, however the store rounds the time")
    func bookOfTheLastFullReadIsNotNew() async throws {
        let catalog = CatalogStore(database: try DatabaseManager.inMemory())
        try catalog.upsertSources([Source(id: "opds", kind: .opds, name: "Catalog")])
        let series = Series(id: "opds:series:a", sourceID: "opds", title: "a")
        let books = (0..<50).map { Volume(id: "a\($0)", sourceID: "opds", seriesID: series.id, title: "a\($0)") }
        try catalog.upsertCatalog(sourceID: "opds", series: [series], volumes: books)
        for (step, book) in books.enumerated() {
            let index = OPDSLibraryIndex(
                series: [series], volumes: [book], editions: [], feedCount: 1, gaps: OPDSCrawlGaps(),
                hasReadAllLists: true,
                newestBooks: OPDSNewestBooks(pages: [[(volumeID: "other", seriesName: nil)]], isCutOff: false)
            )
            func read(at date: Date) async throws -> Signals.Read {
                Signals.Read(
                    index: index, stored: [], ids: [book.id: book.id],
                    firstSeen: try await catalog.opdsVolumesFirstSeen(sourceID: "opds"), isFull: true, startedAt: date
                )
            }
            let date = Date(timeIntervalSinceReferenceDate: 820_000_000 + Double(step) / 7)
            var signals = Signals()
            signals.note(try await read(at: date))
            try await catalog.storeOPDSReadings(
                [], otherVolumeIDs: [book.id], ids: [book.id: book.id], sourceID: "opds", isFull: true, at: date
            )
            signals = try JSONDecoder().decode(Signals.self, from: JSONEncoder().encode(signals))
            signals.note(try await read(at: date + 60))
            // The list lacks the book, so it would be lost if the book were new.
            #expect(signals.newest == .unknown, "\(step)")
            #expect(signals.fullReads == 2)
        }
    }

    // MARK: - Dates that say nothing of many series

    /// The two reads that prove the dates by three series, and the newest books with them. The last series have
    /// `noDate` for their date.
    private static func source(
        without noDate: String?, _ undated: Int, of total: Int, newest: Signals.Signal?, count: Int? = nil,
        libraries: [String] = [""]
    ) -> ReadSource {
        let before = (0..<total).flatMap { index in
            let key = "s\(index)-"
            let isUndated = index >= total - undated
            return (isUndated ? libraries : [""]).map {
                Listed(key: key, date: isUndated ? noDate : "day \(index % 7)", count: count, books: [key + "1"], library: $0)
            }
        }
        var after = before
        for index in 0..<3 {
            after[index].date = "later"
            after[index].count = count.map { $0 + 1 }
            after[index].books.append(after[index].key + "2")
        }
        let listed = after.prefix(3).map { ($0.key + "2", newest == .newestWithSeries ? $0.key : nil) }
        var source = ReadSource()
        source.read(before)
        source.read(after, newest: newest == nil ? nil : [listed])
        return source
    }

    @Test("The newest books come before dates that more than a tenth of the series do not have", arguments: [
        .newestWithSeries, .newest,
    ] as [OPDSRefreshSignals.Signal])
    func newestBooksBeforeDatesOfFew(newest: OPDSRefreshSignals.Signal) {
        for noDate in [nil, "1970-01-01T00:00:00Z"] {
            #expect(Self.source(without: noDate, 0, of: 20, newest: newest).signals.best == .date)
            #expect(Self.source(without: noDate, 2, of: 20, newest: newest).signals.best == .date)
            let few = Self.source(without: noDate, 3, of: 20, newest: newest)
            #expect(few.signals.date == .proven && few.signals.best == newest)
            // Without the newest books nothing better is known.
            #expect(Self.source(without: noDate, 3, of: 20, newest: nil).signals.best == .date)
            // A count is proven only where nearly all series have one.
            #expect(Self.source(without: noDate, 3, of: 20, newest: newest, count: 1).signals.best == .count)
        }
        // One that many share is none.
        #expect(Self.source(without: "shared", 49, of: 100, newest: newest).signals.best == .date)
        #expect(Self.source(without: "shared", 50, of: 100, newest: newest).signals.best == newest)
        // A series in two libraries is one.
        #expect(Self.source(without: nil, 2, of: 20, newest: newest, libraries: ["", "manga"]).signals.best == .date)
    }

    @Test("Only a full read tells anew how many series have a date")
    func seriesWithoutDatesAreCountedByFullReads() throws {
        func series(undated: Int) -> [Listed] {
            (0..<20).map { Listed(key: "s\($0)-", date: $0 < undated ? nil : "day \($0 % 7)", books: ["s\($0)-1"]) }
        }
        var source = Self.source(without: nil, 0, of: 20, newest: .newestWithSeries)
        source.read(series(undated: 20), isFull: false)
        #expect(source.signals.best == .date)
        source.read(series(undated: 3))
        #expect(source.signals.best == .newestWithSeries)
        source.read(series(undated: 0), isFull: false)
        #expect(source.signals.best == .newestWithSeries)

        // Signals from before it was kept are not lost.
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(source.signals)) as? [String: Any]
        )
        #expect(object.removeValue(forKey: "manySeriesHaveNoDate") != nil)
        let old = try JSONDecoder().decode(Signals.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.best == .date && old.fullReads == source.signals.fullReads)

        source.read(series(undated: 2))
        #expect(source.signals.best == .date)
    }

    // MARK: - Which read is due

    /// A source whose books came with the first of two full reads and with the second, after which `signal` is the best
    /// one proven.
    private static func source(
        _ signal: Signals.Signal?, isInSeries: Bool = true, otherLists: Int = 2, newestIsProven: Bool = false
    ) -> ReadSource {
        let date = signal == .date ? "1" : nil
        let count = signal == .count ? 1 : nil
        let names = signal == .newestWithSeries
        let listsNewest = newestIsProven || names || signal == .newest
        let before = "abcd".map(String.init).map { Listed(key: $0, date: date, count: count, books: [$0 + "1"]) }
        var after = before
        for index in 0..<3 {
            after[index].date = date.map { _ in "2" }
            after[index].count = count.map { $0 + 1 }
            after[index].books.append(after[index].key + "2")
        }
        let newest = listsNewest ? [after.prefix(3).map { ($0.key + "2", names ? $0.key : nil) }] : nil
        var source = ReadSource()
        for (series, newest) in [(before, nil), (after, newest)] {
            source.read(
                isInSeries ? series : [], loose: isInSeries ? [] : series.flatMap(\.books), newest: newest,
                otherLists: otherLists
            )
        }
        return source
    }

    private static func record(_ source: ReadSource) -> OPDSRefreshRecord {
        var record = OPDSRefreshRecord()
        record.noteSignals(source.signals)
        return record
    }

    /// `counts` is for a full read that the signals count.
    private static func crawl(
        _ feedCount: Int, gaps: OPDSCrawlGaps = OPDSCrawlGaps(), counts: Bool = false
    ) -> OPDSLibraryIndex {
        OPDSLibraryIndex(
            series: [], volumes: counts ? [Volume(id: "a1", sourceID: "opds", seriesID: "all", title: "a1")] : [],
            editions: [], feedCount: feedCount, gaps: gaps, hasReadAllLists: counts
        )
    }

    @Test("Which read is due")
    func nextReadTable() throws {
        /// `days` is how long after the last full read, which is on day 2, the next one is asked for.
        func expect(
            _ expected: OPDSReadKind, _ record: OPDSRefreshRecord, days: Double = 1, wasAskedFor: Bool? = nil,
            wantsEverything: Bool = false, _ name: Comment
        ) {
            for asked in wasAskedFor.map({ [$0] }) ?? [false, true] {
                let kind = record.nextRead(
                    wasAskedFor: asked, wantsEverything: wantsEverything,
                    now: Date(timeIntervalSinceReferenceDate: (2 + days) * 86_400)
                )
                #expect(kind == expected, name)
            }
        }

        // The best signal.
        for signal in [Signals.Signal.date, .count, .newestWithSeries, .newest] {
            let source = Self.source(signal)
            #expect(source.signals.best == signal)
            expect(.quick(signal), Self.record(source), "\(signal) is proven")
        }
        // No signal.
        let unproven = Self.record(Self.source(nil))
        #expect(unproven.signals?.best == nil)
        expect(.rotation, unproven, wasAskedFor: false, "no signal, by itself")
        expect(.full, unproven, wasAskedFor: true, "no signal, asked for")

        // What makes it full, whatever is proven.
        let proven = Self.record(Self.source(.date))
        expect(.full, proven, wantsEverything: true, "everything is wanted")
        var tooMuch = proven
        tooMuch.needsFullRead = true
        expect(.full, tooMuch, "a quick refresh found too much")
        expect(.quick(.date), proven, days: 6.99, "not yet 7 days")
        expect(.full, proven, days: 7, "7 days")
        expect(.quick(.date), proven, days: 0, "at once")
        expect(.full, proven, days: -0.01, "the last full read is in the future")
        for gaps in [OPDSCrawlGaps(reachedLimit: true), OPDSCrawlGaps(limitedServers: ["books.example"])] {
            var limited = proven
            limited.note(Self.crawl(1, gaps: gaps), isFirstRead: false, startedAt: Date(), wasAskedFor: false)
            expect(.full, limited, "a limit ended the last one")
            limited.note(Self.crawl(1), isFirstRead: false, startedAt: Date(), wasAskedFor: false)
            expect(.quick(.date), limited, "no limit ended the last one")
        }

        // Fewer than two full reads. The counts are proven by one.
        var source = ReadSource()
        expect(.full, OPDSRefreshRecord(), "no signals")
        expect(.full, Self.record(source), "no full read")
        let series = [Listed(key: "a", count: 1, books: ["a1"])]
        source.read(series)
        source.read(series, isFull: false)
        #expect(source.signals.best == .count)
        expect(.full, Self.record(source), "one full read")
        source.read(series)
        expect(.quick(.count), Self.record(source), "two full reads")

        // Many other lists.
        expect(.quick(.date), Self.record(Self.source(.date, otherLists: 20)), "20 other lists")
        for signal in [Signals.Signal.date, .count, nil] {
            let name: Comment = "21 other lists, \(String(describing: signal))"
            expect(.full, Self.record(Self.source(signal, otherLists: 21)), name)
            let listed = Self.source(signal, otherLists: 21, newestIsProven: true)
            #expect(listed.signals.newest == .proven)
            expect(.quick(.newest), Self.record(listed), name)
        }
        // Of the last full read's lists a tenth can be such lists.
        func large(_ signal: Signals.Signal, otherLists: Int, lists: Int, isInSeries: Bool = true) -> OPDSRefreshRecord {
            var record = Self.record(
                Self.source(signal, isInSeries: isInSeries, otherLists: otherLists, newestIsProven: true)
            )
            record.note(Self.crawl(lists, counts: true), isFirstRead: false, startedAt: Date(), wasAskedFor: false)
            return record
        }
        expect(.quick(.date), large(.date, otherLists: 147, lists: 3522), "147 other lists of 3,522")
        expect(.quick(.date), large(.date, otherLists: 147, lists: 1470), "147 other lists of 1,470")
        expect(.quick(.newest), large(.date, otherLists: 147, lists: 1469), "147 other lists of 1,469")
        expect(.quick(.newestWithSeries), large(.newestWithSeries, otherLists: 147, lists: 3522), "147 other lists, with names")
        expect(.quick(.date), large(.date, otherLists: 20, lists: 100), "20 other lists of 100")
        expect(.quick(.newest), large(.date, otherLists: 21, lists: 100), "21 other lists of 100")
        expect(.quick(.newest), large(.newest, otherLists: 0, lists: 3522, isInSeries: false), "no series, however large")

        // A new book can also be in one of the other lists, which are too many to read each time.
        expect(.quick(.newest), Self.record(Self.source(.newestWithSeries, otherLists: 21)), "21 other lists, with names")

        // Books and no series, as from a server whose lists do not show that they are of series. No entry is stored.
        let withoutSeries = Self.source(nil, isInSeries: false)
        #expect(withoutSeries.stored.isEmpty && withoutSeries.signals.fullReads == 2)
        expect(.full, Self.record(withoutSeries), "no series")
        expect(.quick(.newest), Self.record(Self.source(.newest, isInSeries: false)), "no series, newest books")
        // What it proved before its series went.
        var gone = Self.source(.date)
        gone.read([], loose: ["a1"])
        #expect(gone.signals.best == .date)
        expect(.full, Self.record(gone), "the series are gone")
    }

    enum Uncounted: CaseIterable, Sendable {
        case missedLists, foundNothing, noAnswer
    }

    @Test("Where the newest books are proven, a full read that does not count is followed by another", arguments: [
        .date, .count, .newestWithSeries, .newest,
    ] as [OPDSRefreshSignals.Signal], Uncounted.allCases)
    func uncountedFullReadIsRepeated(signal: OPDSRefreshSignals.Signal, uncounted: Uncounted) {
        // Too many other lists for a source whose last full read missed something.
        var source = Self.source(signal, otherLists: 147, newestIsProven: true)
        var record = Self.record(source)
        func note(_ index: OPDSLibraryIndex) {
            record.note(index, isFirstRead: false, startedAt: Date(), wasAskedFor: false)
        }
        func next() -> OPDSReadKind {
            record.nextRead(
                wasAskedFor: false, wantsEverything: false,
                now: Date(timeIntervalSinceReferenceDate: (Double(source.day) + 1) * 86_400)
            )
        }
        note(Self.crawl(3522, counts: true))
        #expect(next() == .quick(signal))
        switch uncounted {
        case .missedLists: note(Self.crawl(3522, gaps: OPDSCrawlGaps(failedFeeds: 1)))
        case .foundNothing:
            note(OPDSLibraryIndex(
                series: [], volumes: [], editions: [], feedCount: 1, gaps: OPDSCrawlGaps(), hasReadAllLists: true
            ))
        case .noAnswer:
            record.note(
                URLError(.timedOut), feedCount: nil, isFirstRead: false, hasSeries: true, startedAt: Date(), wasAskedFor: false
            )
        }
        #expect(next() == .full)

        // One that counts ends it, though it missed an entry.
        let series = source.stored.map {
            Listed(key: $0.entry.title, date: $0.entry.updated, count: $0.entry.count, books: Array($0.volumeIDs))
        }
        for _ in 1...2 {
            source.read(series, otherLists: 147)
            record.noteSignals(source.signals)
            note(Self.crawl(3522, gaps: OPDSCrawlGaps(unreadableItems: 1), counts: true))
            #expect(next() == .quick(.newest))
            note(Self.crawl(3522, counts: true))
            #expect(next() == .quick(signal))
        }
    }

    @Test("Without proven newest books a full read that does not count makes no other one due", arguments: [
        (.date, .quick(.date)), (.count, .quick(.count)), (nil, .rotation),
    ] as [(OPDSRefreshSignals.Signal?, OPDSReadKind)])
    func uncountedFullReadIsNotRepeated(signal: OPDSRefreshSignals.Signal?, next: OPDSReadKind) {
        var record = Self.record(Self.source(signal))
        record.note(
            Self.crawl(3522, gaps: OPDSCrawlGaps(failedFeeds: 1)), isFirstRead: false, startedAt: Date(), wasAskedFor: true
        )
        let now = Date(timeIntervalSinceReferenceDate: 3 * 86_400)
        #expect(record.nextRead(wasAskedFor: false, wantsEverything: false, now: now) == next)
    }

    @Test("Only a full read that counts settles what a quick refresh found too much of")
    func fullReadSettlesTooMuch() throws {
        var source = Self.source(.date)
        var record = Self.record(source)
        record.needsFullRead = true
        // A quick refresh, and a read that missed a list.
        source.read(Self.catalog("abcd"), isFull: false)
        record.noteSignals(source.signals)
        #expect(record.needsFullRead == true)
        // It is still so after the app is started again.
        record = try JSONDecoder().decode(OPDSRefreshRecord.self, from: JSONEncoder().encode(record))
        #expect(record.needsFullRead == true)
        source.read(Self.catalog("abcd"))
        record.noteSignals(source.signals)
        #expect(record.needsFullRead == nil)
    }

    @Test("After a read that is not full the next one waits 15 minutes at least", arguments: [.quick(.date), .rotation] as [OPDSReadKind])
    func waitAfterAQuickRefresh(kind: OPDSReadKind) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        func wait(_ feedCount: Int, _ kind: OPDSReadKind, failedFeeds: Int = 0) -> TimeInterval {
            var record = OPDSRefreshRecord()
            record.note(
                Self.crawl(feedCount, gaps: OPDSCrawlGaps(failedFeeds: failedFeeds)), after: kind, isFirstRead: false,
                startedAt: start, wasAskedFor: false
            )
            return record.wait
        }
        #expect(wait(10, kind) == 15 * 60)
        #expect(wait(300, kind) == 20 * 60)
        #expect(wait(10, .full) == 40)
        // Lists that failed shorten a long wait, and not this one.
        #expect(wait(10, kind, failedFeeds: 1) == 15 * 60)
        #expect(wait(5000, kind, failedFeeds: 1) == 30 * 60)

        // One that could not be saved.
        func waitAfterFailedSave(_ kind: OPDSReadKind) -> TimeInterval {
            var record = OPDSRefreshRecord()
            record.note(
                CocoaError(.fileWriteOutOfSpace), after: kind, feedCount: 10, isFirstRead: false, hasSeries: true,
                startedAt: start, wasAskedFor: false
            )
            return record.wait
        }
        #expect(waitAfterFailedSave(kind) == 15 * 60)
        #expect(waitAfterFailedSave(.full) == 40)
    }

    @Test("The lists of the last full read outlast the reads that are not full")
    func listsOfLastFullRead() {
        var record = OPDSRefreshRecord()
        func note(_ feedCount: Int, _ kind: OPDSReadKind, failedFeeds: Int = 0) {
            record.note(
                Self.crawl(feedCount, gaps: OPDSCrawlGaps(failedFeeds: failedFeeds)), after: kind, isFirstRead: false,
                startedAt: Date(), wasAskedFor: false
            )
        }
        func noteNoAnswer(_ kind: OPDSReadKind) {
            record.note(
                URLError(.timedOut), after: kind, feedCount: nil, isFirstRead: false, hasSeries: true, startedAt: Date(),
                wasAskedFor: false
            )
        }
        note(10, .quick(.date))
        #expect(record.listsOfLastFullRead == nil)
        note(1324, .full)
        for kind in [OPDSReadKind.quick(.date), .rotation] {
            note(10, kind)
            note(10, kind, failedFeeds: 1)
            noteNoAnswer(kind)
            #expect(record.listsOfLastFullRead == 1324)
        }
        noteNoAnswer(.full)
        #expect(record.listsOfLastFullRead == nil)
    }

    @Test("The newest books that a full read stores nowhere are kept until the next one")
    func newestBooksNotFound() throws {
        var source = ReadSource()
        source.read(Self.catalog("ab"), newest: [[("n1", nil), ("a1", "a")]])
        #expect(source.signals.newestBooksNotFound == ["n1"])
        source.read(Self.catalog("ab"), isFull: false)
        let data = try JSONEncoder().encode(source.signals)
        #expect(try JSONDecoder().decode(Signals.self, from: data).newestBooksNotFound == ["n1"])
        source.read(Self.catalog("ab"), newest: [[("n2", nil), ("a1", "a")]])
        #expect(source.signals.newestBooksNotFound == ["n2"])
        // Signals from before it was kept are not lost.
        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "newestBooksNotFound") != nil)
        let old = try JSONDecoder().decode(Signals.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.newestBooksNotFound == nil && old.fullReads == 1)
    }

    @Test("A clean read of what changed takes away that the source could not be read, and nothing else", arguments: [
        .quick(.date), .rotation,
    ] as [OPDSReadKind])
    func cleanReadOfWhatChanged(kind: OPDSReadKind) throws {
        func date(_ day: Int) -> Date { Date(timeIntervalSinceReferenceDate: Double(day) * 86_400) }
        var record = OPDSRefreshRecord()
        func read(_ kind: OPDSReadKind, day: Int, gaps: OPDSCrawlGaps = OPDSCrawlGaps()) {
            record.note(Self.crawl(3, gaps: gaps), after: kind, isFirstRead: false, startedAt: date(day), wasAskedFor: false)
        }
        func fail(day: Int) {
            record.note(
                OPDSError.unauthorized, after: kind, feedCount: nil, isFirstRead: false, hasSeries: true,
                startedAt: date(day), wasAskedFor: false
            )
        }
        for day in 1...3 { read(.full, day: day, gaps: OPDSCrawlGaps(readOutOfTurn: true)) }
        fail(day: 4)
        #expect(record.problem?.kind == .failed && record.lastGoodAt == date(3))
        read(kind, day: 5)
        #expect(record.problem == nil && record.lastGoodAt == date(5))
        // How often a full read was late in a row is for such reads alone.
        #expect(record.lateInARow == 3)

        read(.full, day: 6, gaps: OPDSCrawlGaps(unreadableItems: 1))
        let missed = record.problem
        #expect(missed?.kind == .partial)
        for (day, isClosed) in [(7, false), (9, true)] {
            if isClosed { record.close() }
            read(kind, day: day)
            #expect(record.problem == missed && record.isNotice == !isClosed)
            fail(day: day + 1)
            // The person closed the notice of an earlier failure, which is over.
            #expect(record.problem?.kind == .failed && record.isNotice)
            record.close()
            // It is still known after the app is started again.
            record = try JSONDecoder().decode(OPDSRefreshRecord.self, from: JSONEncoder().encode(record))
            read(kind, day: day + 1)
            #expect(record.problem == missed && record.isNotice == !isClosed)
        }
        #expect(record.lastGoodAt == date(5))

        // Lists that a read of what changed cannot read are missed as well.
        read(kind, day: 11, gaps: OPDSCrawlGaps(failedFeeds: 1))
        #expect(record.problem?.hasFailedLists == true)
        fail(day: 12)
        read(.full, day: 13)
        #expect(record.problem == nil && record.lastGoodAt == date(13))
        fail(day: 14)
        read(kind, day: 15)
        #expect(record.problem == nil && record.lastGoodAt == date(15))
    }

    // MARK: - What is saved

    @Test("Full reads count when they found a book, and tell when the last one was")
    func fullReads() {
        var source = ReadSource()
        source.read([])
        source.read(Self.catalog("a"), isFull: false)
        #expect(source.signals.fullReads == 0)
        #expect(source.signals.lastFullReadAt == nil && source.signals.otherListCount == 0)
        source.read(Self.catalog("a"))
        source.read(Self.catalog("a"), isFull: false)
        #expect(source.signals.fullReads == 1)
        #expect(source.signals.lastFullReadAt == Date(timeIntervalSinceReferenceDate: 3 * 86_400))
        #expect(source.signals.otherListCount == 2)
    }

    @Test("The main actor is free while the evidence is worked out") @MainActor
    func evidenceLeavesTheMainActor() async {
        var source = ReadSource()
        source.read(Self.catalog("ab"))
        let index = OPDSLibraryIndex(
            series: [], volumes: [Volume(id: "a1", sourceID: "opds", seriesID: "all", title: "a1")], editions: [],
            feedCount: 1, gaps: OPDSCrawlGaps()
        )
        let read = Signals.Read(
            index: index, stored: source.stored, ids: ["a1": "a1"], firstSeen: source.firstSeen, isFull: true,
            startedAt: Date(timeIntervalSinceReferenceDate: 200_000)
        )
        var expected = source.signals
        expected.note(read)
        // The main actor comes to this only when the one who waits below lets go of it.
        var isFree = false
        Task { isFree = true }
        #expect(await source.signals.noting(read) == expected)
        #expect(isFree)
    }

    @Test("Only what a read has lost is saved ahead of its books")
    func lossesAreTakenAlone() {
        var source = ReadSource()
        func series(_ grown: String, date: String = "2", count: Int? = 2) -> [Listed] {
            "abcd".map(String.init).map { key in
                let books = grown.contains(key) ? [key + "1", key + "2"] : [key + "1"]
                return Listed(key: key, date: books.count == 2 ? date : "1", count: count.map { _ in books.count }, books: books)
            }
        }
        source.read(series(""))
        let before = source.read(series("a"), newest: [[("a2", "a")]])
        #expect(before.count == .proven && before.newestNamesSeries)

        // More evidence, another full read, and no name.
        var gains = source
        gains.read(series("ab"), newest: [[("b2", "b")]])
        #expect(gains.signals != before)
        #expect(before.withLosses(of: gains.signals) == before)
        var unnamed = source
        unnamed.read(series("ab"), newest: [[("b2", nil)]])
        #expect(before.withLosses(of: unnamed.signals).newestNamesSeries == false)
        #expect(before.withLosses(of: unnamed.signals).newBooksListed == 1)

        // Without counts they are no longer proven, which has to be saved as well.
        var losses = source
        losses.read(series("ab", date: "1", count: nil), newest: [[]])
        let saved = before.withLosses(of: losses.signals)
        #expect(saved.date == .lost && saved.seriesWithMovedDate.isEmpty)
        #expect(saved.count == .unknown)
        #expect(saved.newest == .lost && saved.newBooksListed == 0 && !saved.newestNamesSeries)
        #expect(saved.fullReads == before.fullReads && saved.lastFullReadAt == before.lastFullReadAt)
    }

    @Test("A book that was made one with another is as old as the older of the two", arguments: [false, true])
    func joinedBookIsNotNew(keepsOther: Bool) throws {
        let join = try #require(VolumeJoin(
            DuplicateVolume(listedID: "listed", otherID: "other"), listedDownload: .remote,
            otherDownload: keepsOther ? .completed(localPath: "1.cbz", byteSize: 1) : .remote, openVolumeIDs: []
        ))
        let (early, late) = (Date(timeIntervalSinceReferenceDate: 1), Date(timeIntervalSinceReferenceDate: 2))
        func firstSeen(_ dates: [String: Date]) -> [String: Date] {
            let index = OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 1, gaps: OPDSCrawlGaps())
            var read = Signals.Read(index: index, stored: [], ids: [:], firstSeen: dates, isFull: true, startedAt: late)
            read.note(join)
            return read.firstSeen
        }
        #expect(firstSeen([join.droppedID: early]) == [join.keptID: early])
        #expect(firstSeen([join.droppedID: early, join.keptID: late]) == [join.keptID: early])
        #expect(firstSeen([join.droppedID: late, join.keptID: early]) == [join.keptID: early])
        #expect(firstSeen([join.keptID: late]) == [join.keptID: late])
    }

    @Test("A record from before the signals still decodes, with its missed volumes")
    func recordWithoutSignalsDecodes() throws {
        var record = OPDSRefreshRecord()
        #expect(record.noteMissing(["gone"], isComplete: true) == [])
        var source = ReadSource()
        source.read(Self.catalog("ab"))
        record.noteSignals(source.signals)
        let data = try JSONEncoder().encode(record)
        #expect(try JSONDecoder().decode(OPDSRefreshRecord.self, from: data) == record)

        var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object.removeValue(forKey: "storedSignals") != nil)
        var old = try JSONDecoder().decode(
            OPDSRefreshRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(old.signals == nil)
        #expect(old.noteMissing(["gone"], isComplete: true) == ["gone"])
    }

    @Test("A record from before the app chose what to read keeps its signals, and has a full read due unless they go by the newest books", arguments: [
        (.date, .full), (.newest, .quick(.newest)), (.newestWithSeries, .quick(.newest)),
    ] as [(OPDSRefreshSignals.Signal, OPDSReadKind)])
    func recordWithoutTheKindOfReadDecodes(signal: OPDSRefreshSignals.Signal, due: OPDSReadKind) throws {
        var record = Self.record(Self.source(signal))
        record.note(
            Self.crawl(3, gaps: OPDSCrawlGaps(reachedLimit: true)), isFirstRead: false, startedAt: Date(), wasAskedFor: false
        )
        record.note(Self.crawl(3), isFirstRead: false, startedAt: Date(), wasAskedFor: false)
        record.needsFullRead = true
        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        )
        for key in ["needsFullRead", "listsOfLastFullRead", "reachedLimit"] {
            #expect(object.removeValue(forKey: key) != nil, "\(key)")
        }
        var signals = try #require(object["storedSignals"] as? [String: Any])
        #expect(signals.removeValue(forKey: "listsSeries") != nil)
        object["storedSignals"] = signals
        let old = try JSONDecoder().decode(
            OPDSRefreshRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(old.signals?.best == signal && old.crawledAt == record.crawledAt)
        #expect(old.listsOfLastFullRead == nil)
        // Nobody knows whether the source has series. The newest books tell of all books, whatever lists them.
        let now = Date(timeIntervalSinceReferenceDate: 3 * 86_400)
        #expect(old.nextRead(wasAskedFor: false, wantsEverything: false, now: now) == due)
    }

    @Test("Signals that cannot be decoded take nothing else of the record with them", arguments: [false, true])
    func undecodableSignalsAreDroppedAlone(lacksAField: Bool) throws {
        var record = OPDSRefreshRecord()
        #expect(record.noteMissing(["gone"], isComplete: true) == [])
        record.note(
            OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 3, gaps: OPDSCrawlGaps(failedFeeds: 1)),
            isFirstRead: false, startedAt: Date(timeIntervalSinceReferenceDate: 0), wasAskedFor: false
        )
        var source = ReadSource()
        source.read(Self.catalog("ab"))
        record.noteSignals(source.signals)

        var object = try #require(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any]
        )
        var signals = try #require(object["storedSignals"] as? [String: Any])
        #expect(signals.removeValue(forKey: lacksAField ? "fullReads" : "date") != nil)
        if !lacksAField { signals["date"] = "guessed" }
        object["storedSignals"] = signals
        var decoded = try JSONDecoder().decode(
            OPDSRefreshRecord.self, from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.signals == nil)
        #expect(decoded.isNotice)
        #expect(decoded.wait == record.wait && decoded.crawledAt == record.crawledAt)
        #expect(decoded.noteMissing(["gone"], isComplete: true) == ["gone"])
    }
}
