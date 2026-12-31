import CoreModels
import Foundation
@testable import OPDSClient
import Testing
@testable import AppUI

/// What Info says of an OPDS source, from what its refreshes stored.
struct OPDSSourceInfoTests {
    private typealias Signals = OPDSRefreshSignals
    private typealias Info = OPDSSourceInfo

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    private static func day(_ day: Int, year: Int = 2026) -> Date {
        calendar.date(from: DateComponents(year: year, month: 12, day: day, hour: 12))!
    }

    /// Signals after two full reads of a source with series, on 24 December, except for what `fields` says.
    private static func signals(_ fields: [String: Any] = [:]) throws -> Signals {
        var object = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(Signals())) as? [String: Any]
        )
        let known: [String: Any] = [
            "fullReads": 2, "listsSeries": true, "lastFullReadAt": day(24).timeIntervalSinceReferenceDate,
        ]
        object.merge(known) { _, new in new }
        object.merge(fields) { _, new in new }
        for (key, value) in fields where value is NSNull { object[key] = nil }
        return try JSONDecoder().decode(Signals.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func facts(
        version: String = "v1", series: Int = 1127, seriesWithDate: Int = 1127, seriesWithCount: Int = 1127,
        comics: Int = 1127, comicsThatStream: Int = 1127, comicsWithPageCount: Int = 1127,
        linksToNewestBooks: Bool = true
    ) throws -> OPDSServerFacts {
        let object: [String: Any] = [
            "version": version,
            "fullRead": [
                "series": series, "seriesWithDate": seriesWithDate, "seriesWithCount": seriesWithCount,
                "comics": comics, "comicsThatStream": comicsThatStream, "comicsWithPageCount": comicsWithPageCount,
                "linksToNewestBooks": linksToNewestBooks,
            ],
        ]
        return try JSONDecoder().decode(OPDSServerFacts.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func record(_ signals: Signals?, _ facts: OPDSServerFacts? = nil) -> OPDSRefreshRecord {
        var record = OPDSRefreshRecord()
        if let signals { record.noteSignals(signals) }
        if let facts { record.noteServer(facts) }
        return record
    }

    private static func info(
        _ record: OPDSRefreshRecord?, search: OPDSSearchSupport? = nil, activity: Info.Activity = .init(),
        now: Date = day(25)
    ) -> Info {
        Info(
            record: record, search: search, wantsEverything: false, activity: activity, now: now, calendar: calendar,
            locale: Locale(identifier: "en_GB")
        )
    }

    private static func row(_ title: String, of info: Info) -> Info.Row? {
        info.sections.flatMap(\.rows).first { $0.title == title }
    }

    private static func crawl(_ gaps: OPDSCrawlGaps) -> OPDSLibraryIndex {
        OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 1, gaps: gaps)
    }

    @Test("A source that was never read is not checked, and nothing says No")
    func neverRead() {
        let info = Self.info(nil)
        #expect(info.text(app: "1.2 (3)", system: "iOS 27.0") == """
        OPDS source, Taiyaku 1.2 (3), iOS 27.0
        OPDS version: Not checked yet
        Last full read: Not checked yet
        Refreshing
        Quick refresh: Not checked yet. The app first reads everything twice.
        Series dates: Not checked yet. Checking whether this server reports changes.
        Newest books: Not checked yet. Checking whether it has every new book.
        Book counts: Not checked yet
        Reading
        Page streaming: Not checked yet
        Page counts: Not checked yet
        Browsing
        Series lists: Not checked yet
        Search: Not checked yet
        """)
        #expect(!info.sections.flatMap(\.rows).contains { $0.value == .state(.no) })
    }

    @Test("Info of a live source has only what is known without a full read")
    func liveSource() throws {
        let info = Info(
            record: Self.record(nil, try Self.facts(version: "v2")),
            search: .template("https://books.example/?q={q}"), browsesLive: true, wantsEverything: false,
            now: Self.day(25), calendar: Self.calendar, locale: Locale(identifier: "en_GB")
        )
        let sentence = "This source is browsed live, so the app keeps no copy of its catalog and has nothing to refresh."
        #expect(info.sections.map(\.title) == [nil])
        #expect(info.sections.flatMap(\.rows).map(\.title) == ["OPDS version", "Search"])
        #expect(info.note == sentence)
        #expect(info.text(app: "1.2 (3)", system: "iOS 27.0") == """
        OPDS source, Taiyaku 1.2 (3), iOS 27.0
        \(sentence)
        OPDS version: 2.0
        Search: Yes
        """)
    }

    @Test("Info of a source that is not live offers to read everything")
    func sourceThatIsNotLive() throws {
        let info = Self.info(Self.record(try Self.signals(), try Self.facts()))
        #expect(info.note == nil)
        #expect(info.offersReadEverything)
        #expect(info.sections.map(\.title) == [nil, "Refreshing", "Reading", "Browsing"])
    }

    @Test("The rows of a Stump over 1.2")
    func stump() throws {
        let signals = try Self.signals(["date": "lost", "count": "lost", "newest": "proven", "newBooksListed": 3])
        let info = Self.info(Self.record(signals, try Self.facts()), search: .template("https://books.example/?q={q}"))
        #expect(info.text(app: "1.2 (3)", system: "iOS 27.0") == """
        OPDS source, Taiyaku 1.2 (3), iOS 27.0
        OPDS version: 1.2
        Last full read: 24 Dec, 1,127 series
        Refreshing
        Quick refresh: Some. Can tell when nothing is new. New books mean reading everything.
        Series dates: No. They don't change when books are added.
        Newest books: Yes. Doesn't say which series a book is in.
        Book counts: No. They didn't match the books.
        Reading
        Page streaming: Yes
        Page counts: Yes
        Browsing
        Series lists: Yes
        Search: Yes
        """)
        #expect(info.sections.map(\.title) == [nil, "Refreshing", "Reading", "Browsing"])
        let dates = Self.row("Series dates", of: info)
        #expect(dates?.spokenText == "Series dates, No, They don't change when books are added.")
        #expect(Self.row("Search", of: info)?.spokenText == "Search, Yes")
    }

    @Test("Quick refresh is Yes only for a signal that is gone by")
    func quickRefreshRows() throws {
        var limited = Self.record(try Self.signals(["date": "proven"]))
        limited.note(
            Self.crawl(OPDSCrawlGaps(reachedLimit: true)), isFirstRead: false, startedAt: Self.day(24),
            wasAskedFor: false
        )
        let cases: [(OPDSRefreshRecord, OPDSRefreshRecord.Basis, Info.State, String)] = [
            (
                Self.record(try Self.signals(["fullReads": 1, "date": "proven"])), .notKnownYet, .notChecked,
                "The app first reads everything twice."
            ),
            (
                Self.record(try Self.signals(["date": "proven"])), .signal(.date), .yes,
                "Reads the series whose date changed."
            ),
            (
                Self.record(try Self.signals(["count": "proven"])), .signal(.count), .yes,
                "Reads the series whose number of books changed."
            ),
            (
                Self.record(try Self.signals(["newest": "proven", "newestNamesSeries": true])),
                .signal(.newestWithSeries), .yes, "Reads the series of new books."
            ),
            (
                Self.record(try Self.signals(["newest": "proven"])), .signal(.newest), .some,
                "Can tell when nothing is new. New books mean reading everything."
            ),
            (
                Self.record(try Self.signals()), .rotation, .no,
                "The app goes through the series a few at a time."
            ),
            (limited, .everything(.limit), .no, "The app can read only part of the catalog."),
            (
                Self.record(try Self.signals(["listsSeries": false, "date": "proven"])),
                .everything(.noSeriesLists), .no, "The catalog has no lists of series."
            ),
            (
                Self.record(try Self.signals(["otherListCount": 21, "date": "proven"])),
                .everything(.tooManyOtherLists), .no, "Too many books are in lists outside the series."
            ),
        ]
        for (record, basis, state, line) in cases {
            #expect(record.basis == basis)
            let row = Self.row("Quick refresh", of: Self.info(record))
            #expect(row?.value == .state(state), "\(basis)")
            #expect(row?.detail == line, "\(basis)")
            for asked in [false, true] {
                let kind = record.nextRead(wasAskedFor: asked, wantsEverything: false, now: Self.day(25))
                let isQuick = [.quick(.date), .quick(.count), .quick(.newestWithSeries)].contains(kind)
                #expect((state == .yes) == isQuick, "\(basis)")
            }
        }
    }

    @Test("Dates that many series lack make quick refresh Some, because each of those is read every time")
    func manySeriesWithoutADate() throws {
        let record = Self.record(try Self.signals(["date": "proven", "manySeriesHaveNoDate": true]))
        #expect(record.basis == .signal(.date))
        let row = Self.row("Quick refresh", of: Self.info(record))
        #expect(row?.value == .state(.some))
        #expect(row?.detail == "Reads the series whose date changed, and each one without a date of its own.")
    }

    @Test("From the second refresh in a row that could not tell what changed, quick refresh is No", arguments: [
        ["date": "proven"], ["date": "proven", "manySeriesHaveNoDate": true], ["count": "proven"],
        ["newest": "proven"], [:],
    ] as [[String: any Sendable]])
    func refreshesThatCouldNotTell(fields: [String: any Sendable]) throws {
        var record = Self.record(try Self.signals(fields))
        let before = Self.row("Quick refresh", of: Self.info(record))
        let basis = record.basis
        let next = record.nextRead(wasAskedFor: false, wantsEverything: false, now: Self.day(25))
        record.noteCouldNotTell()
        #expect(Self.row("Quick refresh", of: Self.info(record)) == before)
        record.noteCouldNotTell()
        // What the refresh goes on with, or a full read of its own, tells nothing of the signal.
        Self.note(&record, counts: true, on: Self.day(25))
        let row = Self.row("Quick refresh", of: Self.info(record))
        #expect(row?.value == .state(.no))
        #expect(row?.detail == "The last refreshes could not tell what changed, so the app read everything.")
        // Only the row goes by it.
        #expect(record.basis == basis)
        #expect(record.nextRead(wasAskedFor: false, wantsEverything: false, now: Self.day(25)) == next)

        record.note(
            Self.fullRead(counts: true), after: next, isFirstRead: false, startedAt: Self.day(25), wasAskedFor: false
        )
        #expect(Self.row("Quick refresh", of: Self.info(record)) == before)
    }

    @Test("Dates that are proven do not make a source at its limit quick")
    func provenDatesAtALimit() throws {
        var limited = Self.record(try Self.signals(["date": "proven"]))
        limited.note(Self.crawl(OPDSCrawlGaps(limitedServers: ["books.example"])), isFirstRead: false,
                     startedAt: Self.day(24), wasAskedFor: false)
        let crowded = Self.record(try Self.signals(["date": "proven", "otherListCount": 21]))
        for record in [limited, crowded] {
            let info = Self.info(record)
            #expect(Self.row("Series dates", of: info)?.value == .state(.yes))
            #expect(Self.row("Quick refresh", of: info)?.value == .state(.no))
        }
        // The own catalog can be whole then, and its host is not to be named.
        #expect(Self.row("Quick refresh", of: Self.info(limited))?.detail == "The app can read only part of the catalog.")
    }

    @Test("Refreshes that could not tell by one signal say nothing of another that takes its place")
    func anotherSignalAfterRefreshesThatCouldNotTell() throws {
        var record = Self.record(try Self.signals(["newest": "proven"]))
        for _ in 1...2 { record.noteCouldNotTell() }
        record.noteSignals(try Self.signals(["newest": "proven", "fullReads": 3]))
        #expect(Self.row("Quick refresh", of: Self.info(record))?.value == .state(.no))
        record.noteSignals(try Self.signals(["newest": "proven", "date": "proven", "fullReads": 4]))
        let row = Self.row("Quick refresh", of: Self.info(record))
        #expect(row?.value == .state(.yes))
        #expect(row?.detail == "Reads the series whose date changed.")
    }

    @Test("Before two full reads have counted, the line says when the last one did not")
    func incompleteReadOfANewSource() throws {
        var record = Self.record(try Self.signals(["fullReads": 1]))
        Self.note(&record, counts: true, on: Self.day(24))
        #expect(Self.row("Quick refresh", of: Self.info(record))?.detail == "The app first reads everything twice.")
        Self.note(&record, counts: false, on: Self.day(25))
        var failed = OPDSRefreshRecord()
        failed.note(
            URLError(.badServerResponse), after: .full, feedCount: nil, isFirstRead: true, hasSeries: false,
            startedAt: Self.day(25), wasAskedFor: false
        )
        for record in [record, failed] {
            let row = Self.row("Quick refresh", of: Self.info(record))
            #expect(row?.value == .state(.notChecked))
            #expect(row?.detail == "The app first reads everything twice, and the last read was not complete.")
        }
    }

    @Test("Proven dates that the server no longer gives leave nothing to go by")
    func provenDatesThatAreGone() throws {
        for fields in [["date": "proven"], ["date": "proven", "manySeriesHaveNoDate": true]] as [[String: Any]] {
            let record = Self.record(try Self.signals(fields), try Self.facts(seriesWithDate: 0))
            #expect(record.basis == .signal(.date))
            let row = Self.row("Quick refresh", of: Self.info(record))
            #expect(row?.value == .state(.no))
            #expect(row?.detail == "The series no longer have dates, so the app reads each one.")
        }
        let counted = Self.record(try Self.signals(["count": "proven"]), try Self.facts(seriesWithDate: 0))
        #expect(Self.row("Quick refresh", of: Self.info(counted))?.value == .state(.yes))
    }

    @Test("Without lists of series the newest books still tell when nothing is new")
    func newestWithoutSeriesLists() throws {
        let signals = try Self.signals(["listsSeries": false, "newest": "proven", "newestNamesSeries": true])
        let record = Self.record(signals)
        #expect(record.basis == .signal(.newest))
        #expect(Self.row("Quick refresh", of: Self.info(record))?.value == .state(.some))
    }

    @Test("Signals that do not say whether there are lists of series are never No", arguments: [false, true])
    func listsOfSeriesUnknown(newestIsProven: Bool) throws {
        let signals = try Self.signals([
            "listsSeries": NSNull(), "date": "proven", "newest": newestIsProven ? "proven" : "unknown",
        ])
        let record = Self.record(signals)
        #expect(record.basis == (newestIsProven ? .signal(.newest) : .everything(.seriesListsNotKnown)))
        let info = Self.info(record)
        let quick = Self.row("Quick refresh", of: info)
        #expect(quick?.value == .state(newestIsProven ? .some : .notChecked))
        #expect((quick?.detail == nil) == !newestIsProven)
        #expect(Self.row("Series lists", of: info)?.value == .state(.notChecked))
    }

    @Test("A week after the last full read the line says that everything is read next")
    func fullReadIsDue() throws {
        let next = " The next refresh reads everything."
        let dates = Self.record(try Self.signals(["date": "proven"]))
        let due = Self.row("Quick refresh", of: Self.info(dates, now: Self.day(31)))
        #expect(due?.value == .state(.yes))
        #expect(due?.detail == "Reads the series whose date changed." + next)
        let rotation = Self.row("Quick refresh", of: Self.info(Self.record(try Self.signals()), now: Self.day(31)))
        #expect(rotation?.detail == "The app goes through the series a few at a time." + next)
        var tooMuch = dates
        tooMuch.needsFullRead = true
        #expect(Self.row("Quick refresh", of: Self.info(tooMuch))?.detail?.hasSuffix(next) == true)
        #expect(Self.row("Quick refresh", of: Self.info(dates))?.detail?.hasSuffix(next) == false)
        // A source that reads everything each time has nothing to announce.
        let none = Self.record(try Self.signals(["listsSeries": false]))
        #expect(Self.row("Quick refresh", of: Self.info(none, now: Self.day(31)))?.detail?.hasSuffix(next) == false)
    }

    /// A full read as a refresh notes it, with a list that stayed unread if it does not count.
    private static func fullRead(counts: Bool) -> OPDSLibraryIndex {
        OPDSLibraryIndex(
            series: [], volumes: [Volume(id: "a1", sourceID: "opds", seriesID: "all", title: "a1")], editions: [],
            feedCount: 1, gaps: OPDSCrawlGaps(failedFeeds: counts ? 0 : 1), hasReadAllLists: counts
        )
    }

    private static func note(_ record: inout OPDSRefreshRecord, counts: Bool, on date: Date) {
        record.note(fullRead(counts: counts), after: .full, isFirstRead: false, startedAt: date, wasAskedFor: false)
    }

    private static let incomplete = "The last full read was not complete, so the next refresh reads everything again."

    @Test("Quick refresh is No while full reads that do not count follow each other", arguments: [false, true])
    func fullReadsThatDoNotCount(isRotation: Bool) throws {
        let line = isRotation
            ? "The app goes through the series a few at a time." : "Reads the series whose date changed."
        var record = Self.record(try Self.signals(isRotation ? [:] : ["date": "proven"]))
        Self.note(&record, counts: false, on: Self.day(25))
        // Within the week of the last one that counted, nothing makes the next refresh read everything.
        let within = Self.row("Quick refresh", of: Self.info(record))
        #expect(within?.value == .state(isRotation ? .no : .yes))
        #expect(within?.detail == line)
        let next = record.nextRead(wasAskedFor: false, wantsEverything: false, now: Self.day(25))
        #expect(next == (isRotation ? .rotation : .quick(.date)))

        Self.note(&record, counts: false, on: Self.day(31))
        let after = Self.row("Quick refresh", of: Self.info(record, now: Self.day(31)))
        #expect(after?.value == .state(.no))
        #expect(after?.detail == Self.incomplete)

        Self.note(&record, counts: true, on: Self.day(31))
        record.noteSignals(try Self.signals([
            "date": isRotation ? "unknown" : "proven", "fullReads": 3,
            "lastFullReadAt": Self.day(31).timeIntervalSinceReferenceDate,
        ]))
        let again = Self.row("Quick refresh", of: Self.info(record, now: Self.day(31)))
        #expect(again?.value == .state(isRotation ? .no : .yes))
        #expect(again?.detail == line)
        // Due a week after the full read that counted, which is then due only once.
        let later = Self.row("Quick refresh", of: Self.info(record, now: Self.day(31, year: 2027)))
        #expect(later?.value == .state(isRotation ? .no : .yes))
        #expect(later?.detail == line + " The next refresh reads everything.")
    }

    @Test("Where the newest books are proven, one full read that does not count is enough for No")
    func uncountedFullReadWithNewestBooks() throws {
        var record = Self.record(try Self.signals(["date": "proven", "newest": "proven"]))
        #expect(Self.row("Quick refresh", of: Self.info(record))?.value == .state(.yes))
        Self.note(&record, counts: false, on: Self.day(25))
        let row = Self.row("Quick refresh", of: Self.info(record))
        #expect(row?.value == .state(.no))
        #expect(row?.detail == Self.incomplete)
    }

    @Test("Quick refresh is No while the full read that is due fails altogether")
    func fullReadsThatFail() throws {
        var record = Self.record(try Self.signals(["date": "proven"]))
        record.note(
            URLError(.badServerResponse), after: .full, feedCount: nil, isFirstRead: false, hasSeries: true,
            startedAt: Self.day(31), wasAskedFor: false
        )
        let row = Self.row("Quick refresh", of: Self.info(record, now: Self.day(31)))
        #expect(row?.value == .state(.no))
        #expect(row?.detail == Self.incomplete)
        // The last full read that counted is still the one from before.
        #expect(Self.row("Last full read", of: Self.info(record, now: Self.day(31)))?.value == .text("24 Dec"))
    }

    @Test("From the second full read in a row that was cut off, quick refresh is No while one is due")
    func fullReadsThatAreCutOff() throws {
        let byDates = "Reads the series whose date changed."
        var record = Self.record(try Self.signals(["date": "proven"]))
        Self.note(&record, counts: true, on: Self.day(24))
        func expect(
            _ state: Info.State, _ line: String, now: Int = 31, _ activity: Info.Activity = .init(),
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            let row = Self.row("Quick refresh", of: Self.info(record, activity: activity, now: Self.day(now)))
            #expect(row?.value == .state(state) && row?.detail == line, sourceLocation: sourceLocation)
        }
        let reading = Info.Activity(isReadingEverything: true, hasBegunFullRead: true)
        record.noteFullReadBegins()
        expect(.yes, byDates + " This refresh reads everything.", reading)
        expect(.yes, byDates + " The next refresh reads everything.")
        record.noteFullReadBegins()
        expect(.yes, byDates + " This refresh reads everything.", reading)
        expect(.no, Self.incomplete)
        record.noteFullReadBegins()
        expect(.no, "The last full read was not complete, so this refresh reads everything again.", reading)
        // Nothing is due within the week, and only the row goes by the number.
        expect(.yes, byDates, now: 25)
        #expect(record.nextRead(wasAskedFor: false, wantsEverything: false, now: Self.day(25)) == .quick(.date))

        // A refresh that reads less does not end them.
        record.note(
            Self.fullRead(counts: true), after: .quick(.date), isFirstRead: false, startedAt: Self.day(25),
            wasAskedFor: false
        )
        expect(.no, Self.incomplete)
        Self.note(&record, counts: true, on: Self.day(25))
        expect(.yes, byDates + " The next refresh reads everything.")
        for _ in 1...2 { record.noteFullReadBegins() }
        record.note(
            URLError(.badServerResponse), after: .full, feedCount: nil, isFirstRead: false, hasSeries: true,
            startedAt: Self.day(25), wasAskedFor: false
        )
        #expect(record.unfinishedFullReads == 0)
    }

    @Test("A full read that only a person made due changes neither state nor line, also after one that did not count")
    func fullReadDueByRequest() throws {
        var record = Self.record(try Self.signals(["date": "proven"]))
        Self.note(&record, counts: false, on: Self.day(25))
        let before = Self.row("Quick refresh", of: Self.info(record))
        #expect(before?.value == .state(.yes))
        record.needsFullRead = true
        var activity = Info.Activity(isReadingEverything: true, hasBegunFullRead: true, isDueByRequest: true)
        #expect(Self.row("Quick refresh", of: Self.info(record, activity: activity)) == before)
        activity.isDueByRequest = false
        let row = Self.row("Quick refresh", of: Self.info(record, activity: activity))
        #expect(row?.value == .state(.no))
        #expect(row?.detail == "The last full read was not complete, so this refresh reads everything again.")
    }

    @Test("A full read that is due after one that counted stays Yes")
    func dueAfterACountedFullRead() throws {
        var record = Self.record(try Self.signals(["date": "proven"]))
        Self.note(&record, counts: true, on: Self.day(24))
        let row = Self.row("Quick refresh", of: Self.info(record, now: Self.day(31)))
        #expect(row?.value == .state(.yes))
        #expect(row?.detail == "Reads the series whose date changed. The next refresh reads everything.")
    }

    @Test("A catalog without series has no number of them after its last full read")
    func noSeriesToCount() throws {
        let info = Self.info(Self.record(try Self.signals(), try Self.facts(series: 0)))
        #expect(Self.row("Last full read", of: info)?.value == .text("24 Dec"))
    }

    @Test("After an update the facts are not checked")
    func factsAreMissing() throws {
        let info = Self.info(Self.record(try Self.signals()))
        #expect(Self.row("Last full read", of: info)?.value == .text("24 Dec"))
        for title in ["OPDS version", "Page streaming", "Page counts"] {
            #expect(Self.row(title, of: info)?.value == .state(.notChecked), "\(title)")
        }
    }

    @Test("The date of the last full read has its year if that is not this one")
    func yearOfTheLastFullRead() throws {
        let record = Self.record(try Self.signals(), try Self.facts(version: "v2"))
        let info = Self.info(record, now: Self.day(2, year: 2027))
        #expect(Self.row("Last full read", of: info)?.value == .text("24 Dec 2026, 1,127 series"))
        #expect(Self.row("OPDS version", of: info)?.value == .text("2.0"))
    }

    @Test(
        "Shares of nine in ten",
        arguments: [
            (10, Info.State.yes, String?.none), (9, .yes, nil), (8, .some, "For 8 of 10 comics."), (0, .no, nil),
        ]
    )
    func sharesOfNineInTen(count: Int, state: OPDSSourceInfo.State, line: String?) throws {
        let facts = try Self.facts(comics: 10, comicsThatStream: count, comicsWithPageCount: count)
        let info = Self.info(Self.record(nil, facts))
        let streaming = Self.row("Page streaming", of: info)
        #expect(streaming?.value == .state(state))
        #expect(streaming?.detail == (state == .no ? "Comics have to be downloaded first." : line))
        let pages = Self.row("Page counts", of: info)
        #expect(pages?.value == .state(state))
        #expect(pages?.detail == line)
    }

    @Test("A source without comics has no Reading section")
    func noComics() throws {
        let facts = try Self.facts(comics: 0, comicsThatStream: 0, comicsWithPageCount: 0)
        #expect(Self.info(Self.record(nil, facts)).sections.map(\.title) == [nil, "Refreshing", "Browsing"])
    }

    @Test("Series dates go by the first of what is known of them")
    func seriesDates() throws {
        func expect(_ state: Info.State, _ line: String?, _ fields: [String: Any], dated: Int = 10) throws {
            let record = Self.record(try Self.signals(fields), try Self.facts(series: 10, seriesWithDate: dated))
            let row = Self.row("Series dates", of: Self.info(record))
            #expect(row?.value == .state(state), "\(fields)")
            #expect(row?.detail == line, "\(fields)")
        }
        try expect(.no, "The catalog has no lists of series.", ["listsSeries": false, "date": "proven"])
        try expect(.no, "The server gives the time of the request.", ["datesAreOfTheRequest": true, "date": "lost"])
        try expect(.some, "Many series have no date of their own.", ["date": "proven", "manySeriesHaveNoDate": true])
        try expect(.yes, nil, ["date": "proven"])
        try expect(
            .no, "The series have no dates of their own.", ["date": "proven", "manySeriesHaveNoDate": true], dated: 0
        )
        try expect(.no, "They don't change when books are added.", ["date": "lost"], dated: 0)
        try expect(.no, "The series have no dates of their own.", [:], dated: 0)
        try expect(.notChecked, "Checking whether this server reports changes.", [:])
    }

    @Test("Newest books go by the first of what is known of them")
    func newestBooks() throws {
        func expect(_ state: Info.State, _ line: String, _ fields: [String: Any], links: Bool = true) throws {
            let record = Self.record(try Self.signals(fields), try Self.facts(linksToNewestBooks: links))
            let row = Self.row("Newest books", of: Self.info(record))
            #expect(row?.value == .state(state), "\(fields)")
            #expect(row?.detail == line, "\(fields)")
        }
        try expect(.yes, "Says which series a book is in.", ["newest": "proven", "newestNamesSeries": true])
        try expect(.yes, "Doesn't say which series a book is in.", ["newest": "proven"])
        try expect(.no, "The list left out a new book.", ["newest": "lost"])
        for newest in ["proven", "lost", "unknown"] {
            try expect(.no, "The catalog has no such list.", ["newest": newest], links: false)
        }
        try expect(.notChecked, "Checking whether it has every new book.", [:])
        // At a limit the app does not look at the list.
        var limited = Self.record(try Self.signals(), try Self.facts())
        for gaps in [OPDSCrawlGaps(reachedLimit: true), OPDSCrawlGaps(limitedServers: ["books.example"])] {
            limited.note(Self.crawl(gaps), isFirstRead: false, startedAt: Self.day(24), wasAskedFor: false)
            let row = Self.row("Newest books", of: Self.info(limited))
            #expect(row?.value == .state(.notChecked) && row?.detail == nil)
        }
    }

    @Test("Book counts go by the first of what is known of them")
    func bookCounts() throws {
        func expect(_ state: Info.State, _ line: String?, _ fields: [String: Any], counted: Int = 9) throws {
            let record = Self.record(try Self.signals(fields), try Self.facts(series: 10, seriesWithCount: counted))
            let row = Self.row("Book counts", of: Self.info(record))
            #expect(row?.value == .state(state), "\(fields) \(counted)")
            #expect(row?.detail == line, "\(fields) \(counted)")
        }
        try expect(.no, "The catalog has no lists of series.", ["listsSeries": false, "count": "proven"])
        try expect(.yes, nil, ["count": "proven"], counted: 8)
        try expect(.no, "They didn't match the books.", ["count": "lost"], counted: 8)
        try expect(.no, "Too few series have one.", [:], counted: 8)
        try expect(.notChecked, nil, [:])
    }

    @Test("Series lists and search say what the catalog has")
    func browsing() throws {
        let info = Self.info(Self.record(try Self.signals(["listsSeries": false])), search: OPDSSearchSupport.none)
        #expect(Self.row("Series lists", of: info)?.value == .state(.no))
        #expect(Self.row("Search", of: info)?.value == .state(.no))
    }
}
