import CoreModels
import GRDB
import Storage
import Testing

@Suite("PageMatchStoreTests")
struct PageMatchStoreTests {
    private let database: DatabaseManager
    private let store: PageMatchStore

    init() throws {
        database = try DatabaseManager.inMemory()
        store = PageMatchStore(database: database)
    }

    private func pair(_ aPage: Int, _ bPage: Int, _ a: String = "aa", _ b: String = "bb") -> PageMatchPair {
        PageMatchPair(a: PageRef(sha256: a, page: aPage), b: PageRef(sha256: b, page: bPage))
    }

    private func matched(_ s: Double) -> PageMeasurement {
        .matched(score: 0.9, s: s, dx: 0.01, dy: -0.02, aspectA: 0.7, aspectB: 0.68)
    }

    private func count(_ table: String) throws -> Int {
        try database.dbQueue.read { db in try Table(table).fetchCount(db) }
    }

    /// Writes a row the store itself would not write.
    private func insertRow(page: Int, version: Int, kind: String = "blank") throws {
        try database.dbQueue.write { db in
            try db.execute(
                sql: "INSERT OR IGNORE INTO page_match_files VALUES ('aa', 'bb', ?, 1)",
                arguments: [version]
            )
            try db.execute(
                sql: """
                INSERT INTO page_matches (
                    lowSHA256, highSHA256, lowPage, highPage, kind, aspectLow, aspectHigh, measuredAt
                ) VALUES ('aa', 'bb', ?, ?, ?, 0.7, 0.7, 1)
                """,
                arguments: [page, page, kind]
            )
        }
    }

    @Test func roundTripsEveryKind() throws {
        let kept: [PageMatchPair: PageMeasurement] = [
            pair(0, 1): .matched(score: 0.93, s: 1.0475, dx: 0.0125, dy: -0.021, aspectA: 0.7, aspectB: 0.66),
            pair(2, 3): .weak(score: 0.31, aspectA: 0.71, aspectB: 0.67),
            pair(4, 5): .blank(aspectA: 0.72, aspectB: 0.68),
            pair(6, 7): .landscape(aspectA: 1.4, aspectB: 0.69),
        ]
        for (pair, measurement) in kept {
            try store.save(measurement, for: pair)
        }
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0))) == kept)
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0, "aa", "cc"))).isEmpty)
    }

    @Test func answersEitherDirectionFromOneRow() throws {
        let fromHigh = pair(5, 4, "bb", "aa")
        #expect(PageMatchFiles(fromHigh) == PageMatchFiles(pair(4, 5)))

        try store.save(matched(1.25), for: fromHigh)
        #expect(try store.measurements(for: PageMatchFiles(fromHigh)) == [pair(4, 5): matched(1.25).inverted])

        try store.save(matched(1.04), for: pair(4, 5))
        #expect(try store.measurements(for: PageMatchFiles(fromHigh)) == [pair(4, 5): matched(1.04)])
        #expect(try count("page_matches") == 1)
    }

    @Test func aPairOfOneFileIsOrderedByPage() throws {
        try store.save(matched(1.25), for: pair(9, 3, "aa", "aa"))
        let kept = try store.measurements(for: PageMatchFiles(pair(3, 9, "aa", "aa")))
        #expect(kept == [pair(3, 9, "aa", "aa"): matched(1.25).inverted])
    }

    @Test func dropsTheLeastRecentlyUsedFilesPastTheLimit() throws {
        func files(_ n: Int) -> PageMatchPair { pair(0, 0, "aa", "b\(n)") }

        for n in 1...PageMatch.filePairLimit {
            try store.save(matched(1.04), for: files(n))
        }
        try store.markUsed([PageMatchFiles(files(1))])
        try store.save(matched(1.04), for: files(PageMatch.filePairLimit + 1))

        #expect(try store.measurements(for: PageMatchFiles(files(2))).isEmpty)
        #expect(try store.measurements(for: PageMatchFiles(files(1))).count == 1)
        #expect(try store.measurements(for: PageMatchFiles(files(3))).count == 1)
        #expect(try count("page_match_files") == PageMatch.filePairLimit)
        #expect(try count("page_matches") == PageMatch.filePairLimit)
    }

    @Test func keepsTheNewest400PagesOfAPair() throws {
        let other = pair(0, 0, "aa", "cc")
        try store.save(matched(1.04), for: other)
        for page in 0..<PageMatch.pagesPerFilePair {
            try store.save(matched(1.04), for: pair(page, page))
        }
        // Measured again, so page 1 is the oldest.
        try store.save(matched(1.05), for: pair(0, 0))
        try store.save(matched(1.04), for: pair(400, 400))

        let kept = try store.measurements(for: PageMatchFiles(pair(0, 0)))
        #expect(kept.count == 400)
        #expect(kept[pair(0, 0)] == matched(1.05))
        #expect(kept[pair(1, 1)] == nil)
        #expect(kept[pair(2, 2)] != nil)
        #expect(kept[pair(400, 400)] != nil)
        #expect(try store.measurements(for: PageMatchFiles(other)).count == 1)
    }

    @Test func namesThePairsItHasOfTheFilesItIsAskedAbout() throws {
        for (a, b) in [("aa", "cc"), ("bb", "aa"), ("aa", "zz"), ("yy", "zz")] {
            try store.save(matched(1.04), for: pair(0, 0, a, b))
        }
        let files: Set<String> = ["aa", "bb", "cc", "dd"]
        #expect(try store.filePairs(among: files) == [PageMatchFiles("aa", "bb"), PageMatchFiles("aa", "cc")])
        // To be named or read is not to be used.
        _ = try store.measurements(for: PageMatchFiles("cc", "aa"))
        #expect(try store.filePairs(among: files) == [PageMatchFiles("aa", "bb"), PageMatchFiles("aa", "cc")])
        for (earlier, later) in [("bb", "cc"), ("cc", "bb")] {
            try store.markUsed([PageMatchFiles("aa", earlier), PageMatchFiles(later, "aa")])
            #expect(try store.filePairs(among: files) == [PageMatchFiles("aa", later), PageMatchFiles("aa", earlier)])
        }
    }

    @Test func doesNotNameFilesMeasuredByAnotherMatcher() throws {
        try insertRow(page: 1, version: PageMatch.matcherVersion + 1)
        #expect(try store.filePairs(among: ["aa", "bb"]).isEmpty)
    }

    @Test func aRefusedWriteStillAnswersWhatIsStored() throws {
        try store.save(matched(1.04), for: pair(1, 1))
        try database.dbQueue.write { db in
            try db.execute(sql: """
            CREATE TRIGGER refuse BEFORE UPDATE ON page_match_files
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """)
        }
        #expect(throws: (any Error).self) { try store.markUsed([PageMatchFiles(pair(0, 0))]) }
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0))) == [pair(1, 1): matched(1.04)])
    }

    @Test func aClockSetBackStillDropsTheLeastRecentlyUsedFiles() throws {
        func files(_ n: Int) -> PageMatchPair { pair(0, 0, "aa", "b\(n)") }

        for n in 1...PageMatch.filePairLimit {
            try store.save(matched(1.04), for: files(n))
        }
        try database.dbQueue.write { db in
            try db.execute(sql: "UPDATE page_match_files SET usedAt = usedAt + 1000000")
        }
        try store.markUsed([PageMatchFiles(files(1))])
        try store.save(matched(1.04), for: files(PageMatch.filePairLimit + 1))

        #expect(try store.measurements(for: PageMatchFiles(files(PageMatch.filePairLimit + 1))).count == 1)
        #expect(try store.measurements(for: PageMatchFiles(files(1))).count == 1)
        #expect(try store.measurements(for: PageMatchFiles(files(2))).isEmpty)
        #expect(try store.measurements(for: PageMatchFiles(files(3))).count == 1)

        // Enough more that every stamp left was made after the clock was set back.
        let more = (PageMatch.filePairLimit + 2)...(2 * PageMatch.filePairLimit + 2)
        for n in more {
            try store.save(matched(1.04), for: files(n))
        }
        #expect(try store.measurements(for: PageMatchFiles(files(more.upperBound))).count == 1)
        #expect(try store.measurements(for: PageMatchFiles(files(more.lowerBound))).isEmpty)
    }

    @Test func aClockSetBackStillDropsTheOldestPages() throws {
        for page in 0..<PageMatch.pagesPerFilePair {
            try store.save(matched(1.04), for: pair(page, page))
        }
        try database.dbQueue.write { db in
            try db.execute(sql: "UPDATE page_matches SET measuredAt = measuredAt + 1000000")
        }
        try store.save(matched(1.04), for: pair(400, 400))
        try store.save(matched(1.04), for: pair(401, 401))

        let kept = try store.measurements(for: PageMatchFiles(pair(0, 0)))
        #expect(kept.count == 400)
        #expect(kept[pair(400, 400)] != nil)
        #expect(kept[pair(401, 401)] != nil)
        #expect(kept[pair(1, 1)] == nil)
        #expect(kept[pair(2, 2)] != nil)
    }

    @Test func measurementsFromAnotherMatcherVersionAreNotRead() throws {
        try insertRow(page: 1, version: 0)
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0))).isEmpty)
    }

    @Test func savingUnderANewMatcherVersionDropsTheOldRows() throws {
        try insertRow(page: 1, version: 0)
        try store.save(matched(1.04), for: pair(2, 2))
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0))) == [pair(2, 2): matched(1.04)])
    }

    @Test func aRowThatDoesNotReadAsAMeasurementIsLeftOut() throws {
        try insertRow(page: 1, version: PageMatch.matcherVersion, kind: "unheard of")
        try insertRow(page: 2, version: PageMatch.matcherVersion, kind: "matched")
        try store.save(matched(1.04), for: pair(3, 3))
        #expect(try store.measurements(for: PageMatchFiles(pair(0, 0))) == [pair(3, 3): matched(1.04)])
    }
}
