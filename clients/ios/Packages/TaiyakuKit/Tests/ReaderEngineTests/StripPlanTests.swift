import Testing
@testable import ReaderEngine

struct StripPlanTests {
    private static let decodedSize = 100
    private static let encodedSize = 10

    /// A strip not fetched yet.
    private static let unread = StripRecord()

    /// One that has been fetched, and of which `encoded` and `decoded` are held.
    private static func fetched(encoded: Bool = false, decoded: Bool = false, size: Int = encodedSize) -> StripRecord {
        StripRecord(encodedBytes: size, decodedBytes: decodedSize, holdsEncoded: encoded, holdsDecoded: decoded)
    }

    private static let failed = StripRecord(failure: .fetch)

    private func plan(
        _ strips: [Int: StripRecord],
        onScreen: [Int] = [10],
        running: StripPlan.Step? = nil,
        settled: Set<Int> = Set(0..<40),
        fetchesAhead: Bool = true,
        room: Int = 10_000
    ) -> StripPlan {
        StripPlan.compute(
            pagesOnScreen: onScreen,
            pageCount: 40,
            radius: 3,
            strips: strips,
            running: running,
            settled: settled,
            fetchesAhead: fetchesAhead,
            imageLimit: Self.decodedSize,
            room: room
        )
    }

    private func window(_ record: StripRecord) -> [Int: StripRecord] {
        Dictionary(uniqueKeysWithValues: (7...13).map { ($0, record) })
    }

    // MARK: - What comes next

    @Test func thePagesOnScreenComeFirstThenTheOnesAfterThem() {
        var strips = window(Self.unread)
        var order: [StripPlan.Step] = []
        // One step more than there are, in case they never end.
        for _ in 0..<9 {
            guard let next = plan(strips, onScreen: [10, 11]).next else { break }
            order.append(next)
            switch next {
            case let .fetch(page): strips[page] = Self.fetched(encoded: true)
            case let .decode(page): strips[page]?.holdsDecoded = true
            }
        }
        #expect(order == [
            .fetch(10), .decode(10), .fetch(11), .decode(11), .fetch(12), .decode(12), .fetch(13), .decode(13),
        ])
    }

    @Test func aPageBehindTheReaderIsDecodedButNeverFetched() {
        var strips = window(Self.fetched(encoded: true, decoded: true))
        strips[9] = Self.fetched(encoded: true)
        strips[8] = Self.unread
        #expect(plan(strips).next == .decode(9))
        strips[9]?.holdsDecoded = true
        #expect(plan(strips).next == nil)
    }

    @Test func aPageTheReaderHasLeftGivesUpItsTurn() {
        let strips = window(Self.unread)
        #expect(plan(strips, onScreen: [11], running: .fetch(10)).next == .fetch(11))
    }

    @Test func aPageAheadGivesWayToOneOnScreen() {
        let strips = window(Self.unread)
        #expect(plan(strips, onScreen: [10], running: .fetch(12)).next == .fetch(10))
    }

    @Test func aPageStillWantedIsNotInterrupted() {
        var strips = window(Self.unread)
        #expect(plan(strips, onScreen: [11, 10], running: .fetch(10)).next == .fetch(10))
        strips[10] = Self.fetched(encoded: true, decoded: true)
        #expect(plan(strips, running: .fetch(12)).next == .fetch(12))
    }

    @Test func aDecodeUnderWayIsFinished() {
        #expect(plan(window(Self.unread), onScreen: [12], running: .decode(10)).next == .decode(10))
    }

    /// A page still on its way may turn out to be a strip, and would then come first.
    @Test func noPageIsFetchedBeforeTheOnesAheadOfItAreSettled() {
        var strips = window(Self.unread)
        strips[10] = nil
        #expect(plan(strips, onScreen: [10, 11], settled: [11, 12]).next == nil)
        #expect(plan(strips, running: .fetch(11), settled: [11, 12]).next == .fetch(11))
        #expect(plan(strips, onScreen: [10, 11], settled: [10, 11]).next == .fetch(11))
        strips[11] = nil
        #expect(plan(strips, settled: [10, 12]).next == nil)
        #expect(plan(strips, onScreen: [10, 11], settled: [10, 12]).next == nil)
        #expect(plan(strips, settled: [10, 11, 12]).next == .fetch(12))
    }

    @Test func nothingIsDoneWithoutAPageOnScreen() {
        #expect(plan(window(Self.unread), onScreen: []).next == nil)
    }

    // MARK: - Originals that cannot be had

    @Test func aFailedPageIsPassedOver() {
        var strips = window(Self.unread)
        strips[10] = Self.failed
        #expect(plan(strips).next == .fetch(11))
        #expect(plan(strips, fetchesAhead: false).next == nil)
        #expect(plan(strips, onScreen: [11], fetchesAhead: false).next == .fetch(11))
    }

    @Test(arguments: [StripRecord.RetryReason.visit, .answer])
    func anOriginalThatFailedIsTriedAgainAFewTimesForEachReason(reason: StripRecord.RetryReason) {
        var strip = Self.unread
        for _ in 0..<StripRecord.retriesPerReason {
            strip.failure = .fetch
            strip.retry(for: reason)
            #expect(strip.failure == nil)
        }
        strip.failure = .fetch
        strip.retry(for: reason)
        #expect(strip.failure == .fetch)

        // The other reason still counts, and one that comes while nothing has failed takes nothing away.
        let other: StripRecord.RetryReason = reason == .visit ? .answer : .visit
        for _ in 0..<5 { strip.retry(for: other) }
        #expect(strip.failure == nil)
        strip.failure = .fetch
        strip.retry(for: other)
        #expect(strip.failure == nil)

        strip.failure = .fetch
        strip.forgetFailure()
        #expect(strip == Self.unread)
    }

    /// The file is the same when it is asked for again.
    @Test func anOriginalThatCannotBeReadIsNotTriedAgain() {
        var strip = Self.fetched(encoded: true)
        strip.failure = .decode
        strip.retry(for: .visit)
        strip.retry(for: .answer)
        #expect(strip.failure == .decode)
        #expect(plan([10: strip]).next == nil)
    }

    // MARK: - What is kept

    @Test func theStripsNearTheReaderStayWhileThereIsRoom() {
        let strips = Dictionary(uniqueKeysWithValues: (0..<40).map { ($0, Self.fetched(encoded: true, decoded: true)) })
        let plan = plan(strips)
        #expect(plan.keptEncoded == Set(4...16))
        #expect(plan.keptDecoded == Set(7...13))
    }

    /// Two images and seven originals fit, which is what keeps a strip from being downloaded again.
    @Test func originalsAreKeptBeforeImages() {
        let plan = plan(window(Self.fetched(encoded: true, decoded: true)), room: 280)
        #expect(plan.keptEncoded == Set(7...13))
        #expect(plan.keptDecoded == [10, 11])
    }

    /// An original given up for the image on screen would be downloaded again a page later.
    @Test func anImageOnScreenTakesNoRoomFromOriginals() {
        let plan = plan(window(Self.fetched(encoded: true, decoded: true)), room: 70)
        #expect(plan.keptEncoded == Set(7...13))
        #expect(plan.keptDecoded == [10])
    }

    @Test func aStripThatMayNotFitIsNotFetchedAhead() {
        #expect(plan([12: Self.unread], room: 20).next == nil)
        #expect(plan([12: Self.unread], room: 30).next == .fetch(12))
        #expect(plan([12: Self.unread], onScreen: [12], room: 0).next == .fetch(12))
    }

    @Test func theStripOnScreenIsKeptWhateverItTakes() {
        let strips = window(Self.fetched(encoded: true))
        let plan = plan(strips, room: 0)
        #expect(plan.keptEncoded == [10])
        #expect(plan.keptDecoded == [10])
        #expect(plan.next == .decode(10))
    }

    @Test(arguments: [0, 50, 105, 115, 170, 215, 225, 260, 300, 1000])
    func noStripIsFetchedTwiceWhileTheReaderStays(room: Int) {
        var strips = window(Self.unread)
        var fetches: [Int] = []
        for _ in 0..<40 {
            let plan = plan(strips, room: room)
            for page in strips.keys {
                if !plan.keptEncoded.contains(page) { strips[page]?.holdsEncoded = false }
                if !plan.keptDecoded.contains(page) { strips[page]?.holdsDecoded = false }
            }
            switch plan.next {
            case let .fetch(page):
                fetches.append(page)
                // Larger the further on, so that some turn out too large for the room left to them.
                strips[page] = Self.fetched(encoded: true, size: Self.encodedSize * (page - 9))
            case let .decode(page):
                strips[page]?.holdsDecoded = true
            case nil:
                break
            }
        }
        #expect(plan(strips, room: room).next == nil)
        #expect(fetches.first == 10)
        #expect(Set(fetches).count == fetches.count)
        #expect(strips[10]?.holdsDecoded == true)
    }
}
