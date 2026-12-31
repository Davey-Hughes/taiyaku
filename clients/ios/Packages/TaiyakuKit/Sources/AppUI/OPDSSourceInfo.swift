import CoreModels
import Foundation
import OPDSClient

/// What the app found out about the server of an OPDS source, as rows to show and as text for a report.
///
/// The text goes to strangers, so no row may hold an address, a user name, or the name of a source, library or series.
struct OPDSSourceInfo: Equatable {
    enum State: String {
        case yes = "Yes"
        case no = "No"
        case some = "Some"
        case notChecked = "Not checked yet"
    }

    enum Value: Equatable {
        case state(State)
        case text(String)

        var words: String {
            switch self {
            case .state(let state): state.rawValue
            case .text(let text): text
            }
        }
    }

    struct Row: Equatable, Identifiable {
        let title: String
        let value: Value
        let detail: String?
        var id: String { title }

        /// What VoiceOver says of the row: the value before the line that explains it.
        var spokenText: String {
            [title, value.words, detail].compactMap { $0 }.joined(separator: ", ")
        }

        fileprivate init(_ title: String, _ value: Value, _ detail: String? = nil) {
            (self.title, self.value, self.detail) = (title, value, detail)
        }

        fileprivate init(_ title: String, _ state: State, _ detail: String? = nil) {
            self.init(title, .state(state), detail)
        }
    }

    struct Section: Equatable, Identifiable {
        let title: String?
        let rows: [Row]
        var id: String { title ?? "" }
    }

    /// What is asked for or read of the source while Info is shown.
    struct Activity {
        /// Whether that is everything, so that it is this refresh and not the next one that a line speaks of.
        var isReadingEverything = false
        /// Whether a full read is under way, which `OPDSRefreshRecord.unfinishedFullReads` then counts.
        var hasBegunFullRead = false
        /// Whether a full read is due only because a person asked for everything.
        var isDueByRequest = false
    }

    let sections: [Section]
    /// Why a source has no refresh to speak of.
    let note: String?
    /// Whether a person can ask for a full read here.
    let offersReadEverything: Bool

    /// `version` is that of a source without a record, and `wantsEverything` is as in `OPDSRefreshRecord.nextRead`.
    init(
        record: OPDSRefreshRecord?, version: OPDSVersion? = nil, search: OPDSSearchSupport?, browsesLive: Bool = false,
        wantsEverything: Bool, activity: Activity = Activity(), now: Date, calendar: Calendar, locale: Locale
    ) {
        let known = Known(
            record: record ?? OPDSRefreshRecord(), version: version ?? record?.server?.version, search: search,
            wantsEverything: wantsEverything, activity: activity, now: now, calendar: calendar, locale: locale
        )
        // Every other row is about a full read, or about what one found.
        guard !browsesLive else {
            sections = [Section(title: nil, rows: [Self.version(known), Self.searching(known)])]
            note = "This source is browsed live, so the app keeps no copy of its catalog and has nothing to refresh."
            offersReadEverything = false
            return
        }
        var groups: [(title: String?, rows: [(Known) -> Row])] = [
            (nil, [Self.version, Self.lastFullRead]),
            ("Refreshing", [Self.quickRefresh, Self.seriesDates, Self.newestBooks, Self.bookCounts]),
        ]
        // Neither says anything of ebooks.
        if known.facts?.comics != 0 {
            groups.append(("Reading", [Self.pageStreaming, Self.pageCounts]))
        }
        groups.append(("Browsing", [Self.seriesLists, Self.searching]))
        sections = groups.map { group in Section(title: group.title, rows: group.rows.map { $0(known) }) }
        note = nil
        offersReadEverything = true
    }

    /// `app` and `system` are the versions of the app and of iOS.
    func text(app: String, system: String) -> String {
        var lines = ["OPDS source, Taiyaku \(app), \(system)"]
        lines += [note].compactMap { $0 }
        for section in sections {
            lines += [section.title].compactMap { $0 }
            lines += section.rows.map { row in
                "\(row.title): \(row.value.words)" + (row.detail.map { ". \($0)" } ?? "")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// What the rows are made from.
    private struct Known {
        let record: OPDSRefreshRecord
        let version: OPDSVersion?
        let search: OPDSSearchSupport?
        let wantsEverything: Bool
        let activity: Activity
        let now: Date
        let calendar: Calendar
        let locale: Locale

        var signals: OPDSRefreshSignals? { record.signals }
        var facts: OPDSServerFacts.FullRead? { record.server?.fullRead }
        /// Dates that are proven stay so when the server gives none any more, because nothing tests them then.
        var hasNoSeriesDates: Bool { facts?.seriesWithDate == 0 }
        /// Whether the last full read was not complete. One alone that was cut off says nothing of the source.
        var lacksFullRead: Bool {
            record.lastFullReadCounted == false
                || record.unfinishedFullReads - (activity.hasBegunFullRead ? 1 : 0) >= 2
        }
    }

    private static let noSeriesLists = "The catalog has no lists of series."

    private static func version(_ known: Known) -> Row {
        let title = "OPDS version"
        return switch known.version {
        case .v1: Row(title, .text("1.2"))
        case .v2: Row(title, .text("2.0"))
        case nil: Row(title, .notChecked)
        }
    }

    private static func lastFullRead(_ known: Known) -> Row {
        let title = "Last full read"
        guard let date = known.signals?.lastFullReadAt else { return Row(title, .notChecked) }
        var style = Date.FormatStyle(locale: known.locale, calendar: known.calendar, timeZone: known.calendar.timeZone)
            .day().month()
        if !known.calendar.isDate(date, equalTo: known.now, toGranularity: .year) {
            style = style.year()
        }
        // A catalog without lists of series has none to count, and "0 series" would read as an empty library.
        let series = known.facts.flatMap { facts in
            facts.series > 0 ? ", \(facts.series.formatted(.number.locale(known.locale))) series" : nil
        }
        return Row(title, .text(date.formatted(style) + (series ?? "")))
    }

    private static func quickRefresh(_ known: Known) -> Row {
        let title = "Quick refresh"
        let basis = known.record.basis
        // One alone can be due to a book on another server, or to a server that listed nothing for a moment.
        let couldNotTell = known.record.refreshesThatCouldNotTell >= 2
        let (state, line): (State, String?) = switch basis {
        case .notKnownYet where known.record.lastFullReadCounted == false:
            (.notChecked, "The app first reads everything twice, and the last read was not complete.")
        case .notKnownYet: (.notChecked, "The app first reads everything twice.")
        // Before what they go by, because it is of no use while it does not tell.
        case .signal where couldNotTell, .rotation where couldNotTell:
            (.no, "The last refreshes could not tell what changed, so the app read everything.")
        case .signal(.date) where known.hasNoSeriesDates:
            (.no, "The series no longer have dates, so the app reads each one.")
        case .signal(.date) where known.signals?.manySeriesHaveNoDate == true:
            (.some, "Reads the series whose date changed, and each one without a date of its own.")
        case .signal(.date): (.yes, "Reads the series whose date changed.")
        case .signal(.count): (.yes, "Reads the series whose number of books changed.")
        case .signal(.newestWithSeries): (.yes, "Reads the series of new books.")
        case .signal(.newest): (.some, "Can tell when nothing is new. New books mean reading everything.")
        case .rotation: (.no, "The app goes through the series a few at a time.")
        case .everything(.limit): (.no, "The app can read only part of the catalog.")
        case .everything(.noSeriesLists): (.no, noSeriesLists)
        case .everything(.seriesListsNotKnown): (.notChecked, nil)
        case .everything(.tooManyOtherLists): (.no, "Too many books are in lists outside the series.")
        }
        let goesByLess = switch basis {
        case .signal, .rotation: true
        case .notKnownYet, .everything: false
        }
        let next = known.record.nextRead(wasAskedFor: false, wantsEverything: known.wantsEverything, now: known.now)
        let isDue = goesByLess && next == .full && !known.activity.isDueByRequest
        let refresh = known.activity.isReadingEverything ? "this refresh" : "the next refresh"
        // Only a full read that counts ends this, so it can go on for as long as a list fails or each read is cut off.
        if isDue, known.lacksFullRead {
            return Row(title, .no, "The last full read was not complete, so \(refresh) reads everything again.")
        }
        let announcement = " \(refresh.prefix(1).uppercased())\(refresh.dropFirst()) reads everything."
        return Row(title, state, line.map { isDue ? $0 + announcement : $0 })
    }

    private static func seriesDates(_ known: Known) -> Row {
        let title = "Series dates"
        let signals = known.signals
        if signals?.listsSeries == false { return Row(title, .no, noSeriesLists) }
        if signals?.datesAreOfTheRequest == true { return Row(title, .no, "The server gives the time of the request.") }
        if signals?.date == .lost { return Row(title, .no, "They don't change when books are added.") }
        if known.hasNoSeriesDates { return Row(title, .no, "The series have no dates of their own.") }
        if signals?.date == .proven {
            return signals?.manySeriesHaveNoDate == true
                ? Row(title, .some, "Many series have no date of their own.") : Row(title, .yes)
        }
        return Row(title, .notChecked, "Checking whether this server reports changes.")
    }

    private static func newestBooks(_ known: Known) -> Row {
        let title = "Newest books"
        // First, because the signal stays proven when the list is gone: no full read can test it any more.
        if known.facts?.linksToNewestBooks == false { return Row(title, .no, "The catalog has no such list.") }
        if known.signals?.newest == .proven {
            let names = known.signals?.newestNamesSeries == true
            let line = names ? "Says which series a book is in." : "Doesn't say which series a book is in."
            return Row(title, .yes, line)
        }
        if known.signals?.newest == .lost { return Row(title, .no, "The list left out a new book.") }
        // A refresh that reaches a limit leaves out the look at this list.
        if known.record.reachedLimit == true { return Row(title, .notChecked) }
        return Row(title, .notChecked, "Checking whether it has every new book.")
    }

    private static func bookCounts(_ known: Known) -> Row {
        let title = "Book counts"
        if known.signals?.listsSeries == false { return Row(title, .no, noSeriesLists) }
        if known.signals?.count == .proven { return Row(title, .yes) }
        if known.signals?.count == .lost { return Row(title, .no, "They didn't match the books.") }
        if let facts = known.facts, !isNearlyAll(facts.seriesWithCount, of: facts.series) {
            return Row(title, .no, "Too few series have one.")
        }
        return Row(title, .notChecked)
    }

    private static func pageStreaming(_ known: Known) -> Row {
        share("Page streaming", of: known, \.comicsThatStream, none: "Comics have to be downloaded first.")
    }

    private static func pageCounts(_ known: Known) -> Row {
        share("Page counts", of: known, \.comicsWithPageCount)
    }

    private static func share(
        _ title: String, of known: Known, _ count: KeyPath<OPDSServerFacts.FullRead, Int>, none: String? = nil
    ) -> Row {
        guard let facts = known.facts else { return Row(title, .notChecked) }
        let having = facts[keyPath: count]
        if isNearlyAll(having, of: facts.comics) { return Row(title, .yes) }
        if having == 0 { return Row(title, .no, none) }
        let format = IntegerFormatStyle<Int>.number.locale(known.locale)
        return Row(title, .some, "For \(having.formatted(format)) of \(facts.comics.formatted(format)) comics.")
    }

    /// By the share of the series that has to have a count before the signals trust the counts.
    private static func isNearlyAll(_ part: Int, of whole: Int) -> Bool {
        part * 10 >= whole * 9
    }

    private static func seriesLists(_ known: Known) -> Row {
        let state: State = switch known.signals?.listsSeries {
        case true?: .yes
        case false?: .no
        case nil: .notChecked
        }
        return Row("Series lists", state)
    }

    private static func searching(_ known: Known) -> Row {
        Row("Search", known.search.map { $0.canSearch ? .yes : .no } ?? State.notChecked)
    }
}

extension AppEnvironment {
    /// What Info says of an OPDS source.
    func opdsSourceInfo(
        of source: Source, now: Date = .now, calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent
    ) -> OPDSSourceInfo {
        OPDSSourceInfo(
            record: opdsRefreshRecords[source.id],
            version: opdsVersions[source.id],
            search: opdsSearchSupport[source.id],
            browsesLive: source.browsesLive,
            wantsEverything: unfinishedFirstReads.contains(source.id),
            activity: OPDSSourceInfo.Activity(
                isReadingEverything: isReadingEverything(of: source),
                hasBegunFullRead: hasBegunFullRead(of: source),
                isDueByRequest: fullReadsDueByRequest.contains(source.id)
            ),
            now: now,
            calendar: calendar,
            locale: locale
        )
    }
}
