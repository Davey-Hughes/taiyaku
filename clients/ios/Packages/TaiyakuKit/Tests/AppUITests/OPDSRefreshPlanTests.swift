import CoreModels
import Foundation
@testable import OPDSClient
import Storage
import Testing
@testable import AppUI

/// What a refresh of an OPDS source has the crawl read, by what the reads before it stored and found.
struct OPDSRefreshPlanTests {
    /// Read on this day, or still to be read.
    private static func entry(
        _ key: String, date: String? = nil, count: Int? = nil, in library: String = "", day: Double? = 1
    ) -> StoredOPDSEntry {
        StoredOPDSEntry(
            entry: OPDSSeriesEntry(
                libraryID: library, address: "https://books.example/\(key)", title: key, updated: date, count: count
            ),
            booksReadAt: day.map { Date(timeIntervalSinceReferenceDate: $0 * 86_400) }, volumeIDs: []
        )
    }

    private func known(
        _ kind: OPDSReadKind, _ stored: [StoredOPDSEntry], signals: OPDSRefreshSignals = OPDSRefreshSignals(),
        found: Set<String> = []
    ) async throws -> OPDSKnownCatalog {
        let plan = await OPDSReadingPlan.plan(for: kind, signals: signals, stored: stored, foundVolumeIDs: found)
        guard case .changes(let known) = plan else { throw CocoaError(.featureUnsupported) }
        return known
    }

    @Test("A series is known to the crawl only if its books were read and it has what the signal goes by", arguments: [
        (.quick(.date), ["both", "dated"], "ignore"),
        (.quick(.count), ["both", "counted", "in 1970"], "ignore"),
        (.quick(.newestWithSeries), ["both", "dated", "counted", "in 1970", "bare"], "readTheirSeries"),
        (.quick(.newest), ["both", "dated", "counted", "in 1970", "bare"], "stopIfAnyIsNew"),
        (.rotation, ["both", "dated", "counted", "in 1970", "bare"], "ignore"),
    ] as [(OPDSReadKind, Set<String>, String)])
    func knownEntries(kind: OPDSReadKind, titles: Set<String>, newestBooks: String) async throws {
        let known = try await known(kind, [
            Self.entry("both", date: "2026-12-01", count: 1), Self.entry("dated", date: "2026-12-01"),
            Self.entry("counted", count: 1), Self.entry("in 1970", date: "1970-01-01T00:00:00Z", count: 1),
            Self.entry("bare"), Self.entry("still to be read", date: "2026-12-01", count: 1, day: nil),
        ])
        #expect(Set(known.entries.map(\.title)) == titles)
        #expect("\(known.newestBooks)" == newestBooks)
        #expect(known.alsoRead.isEmpty == (kind != .rotation))
    }

    @Test("A full read is given nothing to leave out")
    func fullRead() async {
        let plan = await OPDSReadingPlan.plan(
            for: .full, signals: OPDSRefreshSignals(), stored: [Self.entry("a")], foundVolumeIDs: []
        )
        guard case .everything = plan else {
            Issue.record("\(plan)")
            return
        }
    }

    @Test("Series that share a date with 49 others are read each time, also with some whose books are still to be read")
    func sharedDates() async throws {
        let live = Self.entry("live", date: "2026-12-02")
        for count in [49, 50] {
            let shared = (0..<count).map {
                Self.entry("s\($0)", date: $0 % 2 == 0 ? "2026-12-01T00:00:00Z" : "2026-12-01T01:00:00+01:00", day: $0 < 10 ? nil : 1)
            }
            // One in two libraries is no other series.
            let twin = Self.entry("s20", date: "2026-12-01T00:00:00Z", in: "manga")
            let known = try await known(.quick(.date), shared + [twin, live])
            #expect(known.entries.count == (count == 49 ? 41 : 1), "\(count)")
            #expect(known.entries.contains(live.entry))
        }
    }

    /// `count` is that of all series, of which one is still to be read.
    @Test("A rotation reads the tenth of the series that was read longest ago, and at least 50", arguments: [
        (30, 29), (120, 50), (500, 50), (501, 51), (1000, 100),
    ])
    func rotation(count: Int, due: Int) async throws {
        let stored = (1..<count).map { Self.entry("s\($0)", day: Double(count - $0)) }
        // That the last one was read later for another library says nothing of the first.
        let twin = Self.entry("s\(count - 1)", in: "manga", day: Double(2 * count))
        let known = try await known(.rotation, stored + [twin, Self.entry("unread", day: nil)])
        // The crawl reads the last one in any case, so it takes no place.
        #expect(known.alsoRead == Set(stored.suffix(due).map(\.entry.address)))
        #expect(known.entries.count == count)
    }

    @Test("Books that no list has which the crawl reads are known, and dates of the request are left out")
    func knownFromSignals() async throws {
        var signals = OPDSRefreshSignals()
        signals.note(OPDSRefreshSignals.Read(
            index: OPDSLibraryIndex(
                series: [], volumes: [Volume(id: "a1", sourceID: "opds", seriesID: "all", title: "a1")], editions: [],
                feedCount: 1, gaps: OPDSCrawlGaps(), hasReadAllLists: true,
                newestBooks: OPDSNewestBooks(pages: [[("n1", nil), ("a1", nil)]], isCutOff: false),
                datesAreOfTheRequest: true
            ),
            stored: [], ids: [:], firstSeen: [:], isFull: true, startedAt: Date()
        ))
        let stored = [Self.entry("a", date: "2026-12-01", count: 1)]
        let known = try await known(.quick(.newest), stored, signals: signals, found: ["a1"])
        #expect(known.knownVolumeIDs == ["a1", "n1"])
        #expect(known.datesAreOfTheRequest)
        #expect(known.entries == [Self.entry("a", count: 1).entry])
        #expect(try await !self.known(.quick(.newest), stored).datesAreOfTheRequest)
    }
}
