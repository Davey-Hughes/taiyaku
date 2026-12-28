import Foundation
import Testing
@testable import AppUI
@testable import OPDSClient

/// When a refresh of an OPDS source asks iOS to go on, what iOS shows of it and when the task ends.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BackgroundRefreshTests {
    private let system = FakeTaskSystem()
    private let refresh = BackgroundRefresh()
    private let stump = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: nil)
    private let komga = BackgroundRefresh.Item(id: "b", name: "Komga", expectedLists: nil)

    init() {
        refresh.system = system
        refresh.interval = .milliseconds(1)
        refresh.locale = Locale(identifier: "en_US")
    }

    private func read(_ items: BackgroundRefresh.Item...) {
        refresh.update(asked: items, active: Set(items.map(\.id)))
    }

    /// Returns once the task has been told its numbers again, so that they take in what changed before the call.
    private func shownAgain(_ task: FakeTaskSystem.RunningTask) async throws {
        let shows = task.shows.count
        try await eventually("The task is not told its numbers") { task.shows.count > shows }
    }

    @Test("One task is asked for, however many sources join")
    func oneTask() async throws {
        read(stump)
        read(stump, komga)
        #expect(system.requests.map(\.title) == ["Refreshing Stump"])
        #expect(system.requests.map(\.subtitle) == ["Reading the catalog"])
        let task = system.begin()
        #expect(refresh.isRunning)
        #expect(task.shows.last?.title == "Refreshing 2 sources")
        read(stump, komga, BackgroundRefresh.Item(id: "c", name: "Kavita", expectedLists: nil))
        #expect(system.requests.count == 1)
    }

    @Test("The task ends when the last source is read")
    func end() async throws {
        read(stump, komga)
        let task = system.begin()
        read(komga)
        #expect(task.ended == nil)
        try await eventually("The title is not that of the source left") {
            task.shows.last?.title == "Refreshing Komga"
        }
        read()
        #expect(task.ended == true)
        #expect(!refresh.isRunning)
    }

    @Test("A task that has ended takes its display loop with it")
    func loopEndsWithTask() async throws {
        read(stump)
        let first = system.begin()
        try await shownAgain(first)
        read()
        // Only a loop that is left over from the first task can tell the second one anything after its begin.
        refresh.interval = .seconds(3600)
        read(stump)
        let second = system.begin()
        try await Task.sleep(for: .milliseconds(200))
        #expect(second.shows.count == 1)
        read()
    }

    @Test("A source that is asked for but not being read asks for nothing")
    func askedOnly() {
        refresh.update(asked: [stump], active: [])
        refresh.update(asked: [], active: [stump.id])
        #expect(system.requests.isEmpty)
    }

    @Test("A source goes on being followed once it is no longer asked for, until it has been read")
    func noLongerAsked() {
        read(stump)
        let task = system.begin()
        refresh.update(asked: [], active: [stump.id])
        #expect(task.ended == nil)
        refresh.update(asked: [], active: [])
        #expect(task.ended == true)
    }

    @Test("A failed source ends the task without success")
    func failure() {
        read(stump)
        let failed = system.begin()
        refresh.noteFailure(of: stump.id)
        read()
        #expect(failed.ended == false)

        read(stump)
        let next = system.begin()
        // Nobody asked for this one, so it is no part of what the task says it has done.
        refresh.noteFailure(of: komga.id)
        read()
        #expect(next.ended == true)
    }

    @Test("A cancelled refresh ends with a text that says so", arguments: [
        (0, "No lists read"), (1, "1 list read"), (1312, "1,312 lists read"),
    ])
    func cancelled(listsRead: Int, subtitle: String) {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        let task = system.begin()
        count.note(listsRead)
        refresh.noteCancel(of: stump.id)
        read()
        #expect(task.ending == .cancelled(title: "Refresh cancelled", subtitle: subtitle))

        read(stump)
        let next = system.begin()
        read()
        #expect(next.ending == .done)
    }

    @Test("A refresh of which only a part was cancelled ends with how many sources were read")
    func partlyCancelled() {
        let (first, second) = (refresh.beginCount(of: stump.id), refresh.beginCount(of: komga.id))
        read(stump, komga)
        let task = system.begin()
        first.note(3)
        refresh.noteCancel(of: stump.id)
        read(komga)
        #expect(task.ending == nil)
        second.note(4)
        read()
        #expect(task.ending == .cancelled(title: "Refreshed 1 of 2 sources", subtitle: "7 lists read"))
    }

    @Test("A refresh of several sources that were all cancelled ends as cancelled")
    func allCancelled() {
        read(stump, komga)
        let task = system.begin()
        refresh.noteCancel(of: stump.id)
        read(komga)
        refresh.noteCancel(of: komga.id)
        read()
        #expect(task.ending == .cancelled(title: "Refresh cancelled", subtitle: "No lists read"))
    }

    @Test("A failure of one source counts for more than the cancel of another")
    func failureBesideACancel() {
        read(stump, komga)
        let task = system.begin()
        refresh.noteCancel(of: stump.id)
        read(komga)
        refresh.noteFailure(of: komga.id)
        read()
        #expect(task.ending == .failed)
    }

    @Test("A cancel no longer counts once the source is read again for the same task")
    func readAgainAfterACancel() {
        read(stump, komga)
        let task = system.begin()
        refresh.noteCancel(of: stump.id)
        read(komga)
        read(komga, stump)
        _ = refresh.beginCount(of: stump.id)
        read()
        #expect(task.ending == .done)
    }

    @Test("A cancel still counts when the crawl it cancelled begins only afterwards")
    func cancelBeforeTheCrawl() {
        read(stump, komga)
        let task = system.begin()
        refresh.noteCancel(of: stump.id)
        read(komga)
        _ = refresh.beginCount(of: stump.id)
        read()
        #expect(task.ending == .cancelled(title: "Refreshed 1 of 2 sources", subtitle: "No lists read"))
    }

    @Test("A cancel of a source that nobody asked for is no part of the task")
    func cancelOfAnAutomaticRefresh() {
        refresh.update(asked: [stump], active: [stump.id, komga.id])
        let task = system.begin()
        refresh.noteCancel(of: komga.id)
        read(stump)
        read()
        #expect(task.ending == .done)
    }

    @Test("A cancel of the app's own later read leaves a source that was read as it is")
    func cancelOfALaterAutomaticRefresh() {
        read(stump, komga)
        let task = system.begin()
        read(komga)
        refresh.update(asked: [komga], active: [stump.id, komga.id])
        refresh.noteCancel(of: stump.id)
        read(komga)
        read()
        #expect(task.ending == .done)
    }

    @Test("A source that is edited or deleted counts neither as read nor as cancelled", arguments: [false, true])
    func forgottenSource(isOtherCancelled: Bool) {
        read(stump, komga)
        let task = system.begin()
        if isOtherCancelled { refresh.noteCancel(of: komga.id) }
        read(stump)
        refresh.forget(stump.id)
        read()
        #expect(task.ending == (isOtherCancelled ? .cancelled(title: "Refresh cancelled", subtitle: "No lists read") : .done))
    }

    @Test("Only a failure is no success for iOS")
    func success() {
        #expect(BackgroundTaskEnding.done.isSuccess)
        #expect(BackgroundTaskEnding.cancelled(title: "", subtitle: "").isSuccess)
        #expect(!BackgroundTaskEnding.failed.isSuccess)
    }

    @Test("A task that begins only after the cancel ends with the text too")
    func cancelBeforeTheTask() {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        count.note(2)
        refresh.noteCancel(of: stump.id)
        read()
        #expect(system.begin().ending == .cancelled(title: "Refresh cancelled", subtitle: "2 lists read"))
    }

    @Test("A second refresh counts from zero")
    func secondRefresh() async throws {
        let large = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 1324)
        let first = refresh.beginCount(of: large.id)
        read(large)
        let task = system.begin()
        first.note(1324)
        try await eventually("The lists are not shown") { task.shows.last?.subtitle == "1,324 lists read" }
        read()

        let second = refresh.beginCount(of: large.id)
        read(large)
        #expect(system.requests.last?.subtitle == "Reading the catalog")
        let again = system.begin()
        first.note(1000)
        try await shownAgain(again)
        #expect(again.shows.last?.subtitle == "Reading the catalog")
        #expect(again.shows.last?.fraction == 0)
        second.note(1)
        try await eventually("The new count is not shown") { again.shows.last?.subtitle == "1 list read" }
    }

    @Test("A source that fails fails the task, unless it is read again before the task ends", arguments: [false, true])
    func failureBesideAnotherSource(isReadAgain: Bool) {
        read(stump, komga)
        let task = system.begin()
        refresh.noteFailure(of: stump.id)
        read(komga)
        if isReadAgain {
            read(komga, stump)
            _ = refresh.beginCount(of: stump.id)
        }
        read()
        #expect(task.ended == isReadAgain)
    }

    @Test("A source that is read again is not counted with the lists of its ended crawl")
    func countOfAnEndedCrawl() {
        let large = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 1324)
        let count = refresh.beginCount(of: large.id)
        read(large)
        system.begin()
        count.note(1324)
        read()
        // The app tells that a source is being read before its crawl begins.
        read(large)
        #expect(system.requests.last?.subtitle == "Reading the catalog")
        #expect(system.begin().shows.last?.fraction == 0)
    }

    /// How the app can be left without a task or a request while one source goes on and another has been read.
    enum Loss: CaseIterable {
        case expiredAfterTheSourceEnded, expiredBeforeTheSourceEnded, refused
    }

    @Test("Without a task, the lists of an ended crawl are dropped while another source goes on", arguments: Loss.allCases)
    func countOfAnEndedCrawlWithoutTask(loss: Loss) {
        let ended = refresh.beginCount(of: stump.id)
        let going = refresh.beginCount(of: komga.id)
        read(stump, komga)
        ended.note(7)
        going.note(3)
        switch loss {
        case .expiredAfterTheSourceEnded:
            let task = system.begin()
            read(komga)
            task.expire()
        case .expiredBeforeTheSourceEnded:
            system.begin().expire()
            read(komga)
        case .refused:
            read(komga)
            system.requests[0].refused()
        }
        read(komga, stump)
        #expect(system.requests.count == 2)
        #expect(system.requests.last?.subtitle == "3 lists read")
    }

    @Test("A crawl that nobody has asked for yet keeps its count")
    func countOfAnAutomaticCrawl() {
        let count = refresh.beginCount(of: komga.id)
        refresh.update(asked: [], active: [komga.id])
        count.note(5)
        read(komga)
        #expect(system.requests.last?.subtitle == "5 lists read")
    }

    @Test("An older request changes nothing for the newer one", arguments: [false, true])
    func olderRequest(isRefused: Bool) {
        read(stump)
        read()
        read(stump)
        #expect(system.requests.count == 2)
        if isRefused {
            system.requests[0].refused()
        } else {
            let old = system.begin(0)
            #expect(old.ended == true)
            #expect(!refresh.isRunning)
        }
        // The newer request still waits: it asks for no third one, and its task begins.
        read(stump, komga)
        #expect(system.requests.count == 2)
        let task = system.begin()
        #expect(task.ended == nil)
        #expect(refresh.isRunning)
    }

    @Test("A source asked for after iOS has ended the task asks for another")
    func anotherSourceAfterExpiration() {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        let task = system.begin()
        count.note(7)
        task.expire()
        _ = refresh.beginCount(of: komga.id)
        read(stump, komga)
        #expect(system.requests.count == 2)
        #expect(system.requests.last?.title == "Refreshing 2 sources")
        #expect(system.requests.last?.subtitle == "7 lists read")
    }

    @Test("A task that begins after the refresh has ended is ended at once")
    func beganTooLate() {
        var changes = 0
        refresh.didChange = { changes += 1 }
        read(stump)
        read()
        let task = system.begin()
        #expect(task.ended == true)
        #expect(!refresh.isRunning)
        #expect(changes == 0)
    }

    @Test("A request given up after its source failed ends its task without success")
    func beganTooLateAfterAFailure() {
        read(stump)
        refresh.noteFailure(of: stump.id)
        read()
        read(stump)
        #expect(system.begin(0).ended == false)
        // The failure is that of the first request alone.
        read()
        #expect(system.begin(1).ended == true)
    }

    @Test("When iOS ends the task, the change is told before the task is ended")
    func expiration() {
        var events: [String] = []
        refresh.didChange = { [refresh] in events.append(refresh.isRunning ? "running" : "didChange") }
        read(stump)
        let task = system.begin()
        task.onEnd = { events.append("end(\($0))") }
        #expect(events == ["running"])
        events = []
        task.expire()
        #expect(events == ["didChange", "end(failed)"])
    }

    @Test("A task that ends with the refresh is ended after the change is told")
    func orderAtTheEnd() {
        var events: [String] = []
        refresh.didChange = { events.append("didChange") }
        read(stump)
        let task = system.begin()
        task.onEnd = { events.append("end(\($0))") }
        events = []
        read()
        #expect(events == ["didChange", "end(done)"])
    }

    @Test("After iOS has ended a task, the same refresh asks for no other")
    func sameRefreshAfterExpiration() {
        read(stump)
        system.begin().expire()
        read(stump)
        #expect(system.requests.count == 1)
        read()
        read(stump)
        #expect(system.requests.count == 2)
    }

    @Test("A refused request leaves everything as it is, and the next refresh asks again")
    func refusal() {
        var changes = 0
        refresh.didChange = { changes += 1 }
        read(stump)
        system.requests[0].refused()
        read(stump)
        #expect(system.requests.count == 1)
        #expect(!refresh.isRunning)
        #expect(changes == 0)
        read()
        read(stump)
        #expect(system.requests.count == 2)
    }

    @Test("The subtitle counts the lists")
    func subtitle() async throws {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        let task = system.begin()
        #expect(task.shows.last?.subtitle == "Reading the catalog")
        count.note(1)
        try await eventually("One list is not shown") { task.shows.last?.subtitle == "1 list read" }
        count.note(1324)
        try await eventually("The lists are not shown") { task.shows.last?.subtitle == "1,324 lists read" }
    }

    /// What the task shows of the progress once it shows that many lists, which have to be two or more.
    private func fraction(of task: FakeTaskSystem.RunningTask, at lists: Int) async throws -> Double {
        let subtitle = "\(lists.formatted(.number.locale(refresh.locale))) lists read"
        try await eventually("The lists are not shown") { task.shows.last?.subtitle == subtitle }
        return try #require(task.shows.last?.fraction)
    }

    private func isClose(_ fraction: Double?, to expected: Double) -> Bool {
        fraction.map { abs($0 - expected) < 1e-9 } ?? false
    }

    @Test("The progress goes by the lists expected, goes on beyond them and stays under the end", arguments: [500, 50])
    func progress(step: Int) async throws {
        let known = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 1000)
        let count = refresh.beginCount(of: known.id)
        read(known)
        let task = system.begin()
        var last = 0.0
        for lists in stride(from: step, through: 500, by: step) {
            count.note(lists)
            last = try await fraction(of: task, at: lists)
        }
        #expect(isClose(last, to: 0.495))
        for lists in [1000, 2000, 3000] {
            count.note(lists)
            let next = try await fraction(of: task, at: lists)
            #expect(next > last)
            #expect(next < 0.99)
            last = next
        }
    }

    @Test("The progress of a source without a number moves with each list and stays under the end")
    func progressWithoutANumber() async throws {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        let task = system.begin()
        var last = 0.0
        for lists in [10, 500, 50_000, 50_001, 50_002] {
            count.note(lists)
            let next = try await fraction(of: task, at: lists)
            #expect(next > last)
            #expect(next < 0.99)
            last = next
        }
    }

    @Test("The look for removed books after a crawl moves the progress by the books that are left")
    func progressOfTheLook() async throws {
        let (count, other) = (refresh.beginCount(of: stump.id), refresh.beginCount(of: komga.id))
        read(stump, komga)
        let task = system.begin()
        count.note(10)
        other.note(10)
        let before = try await fraction(of: task, at: 20)
        count.noteCheck(done: 0, left: 4)
        try await shownAgain(task)
        // The other source still reads its lists.
        #expect(task.shows.last?.subtitle == "20 lists read" && task.shows.last?.fraction == before)
        read(stump)
        try await eventually("The look is not told") { task.shows.last?.subtitle == "Checking for removed books" }
        count.noteCheck(done: 1, left: 3)
        try await shownAgain(task)
        try await shownAgain(task)
        #expect(isClose(task.shows.last?.fraction, to: before + (0.99 - before) / 4))
        read()
        #expect(task.ending == .done)
    }

    @Test("The progress goes on when a large source joins one that is nearly read")
    func progressAfterASourceJoins() async throws {
        let small = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 100)
        let large = BackgroundRefresh.Item(id: "b", name: "Komga", expectedLists: 3512)
        let smallCount = refresh.beginCount(of: small.id)
        read(small)
        let task = system.begin()
        smallCount.note(90)
        let before = try await fraction(of: task, at: 90)
        let largeCount = refresh.beginCount(of: large.id)
        read(small, large)
        largeCount.note(1)
        #expect(try await fraction(of: task, at: 91) > before)
    }

    @Test("The progress goes on when a source without a number ends beside one with a number")
    func progressAfterASourceEnds() async throws {
        let known = BackgroundRefresh.Item(id: "b", name: "Komga", expectedLists: 3000)
        let counts = [refresh.beginCount(of: stump.id), refresh.beginCount(of: known.id)]
        read(stump, known)
        let task = system.begin()
        counts[0].note(2000)
        let before = try await fraction(of: task, at: 2000)
        read(known)
        counts[1].note(1)
        #expect(try await fraction(of: task, at: 2001) > before)
    }

    @Test("A large source that is cancelled early does not hold the progress back")
    func progressAfterACancel() async throws {
        let cancelled = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 3512)
        let other = BackgroundRefresh.Item(id: "b", name: "Komga", expectedLists: 100)
        let counts = [refresh.beginCount(of: cancelled.id), refresh.beginCount(of: other.id)]
        read(cancelled, other)
        let task = system.begin()
        counts[0].note(10)
        _ = try await fraction(of: task, at: 10)
        read(other)
        counts[1].note(90)
        _ = try await fraction(of: task, at: 100)
        counts[1].note(100)
        #expect(try await fraction(of: task, at: 110) > 0.9)
    }

    @Test("When a source is read again, the progress stays and goes on with its first list")
    func progressOfASourceReadAgain() async throws {
        let known = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 100)
        let count = refresh.beginCount(of: known.id)
        read(known, komga)
        let task = system.begin()
        count.note(50)
        let before = try await fraction(of: task, at: 50)
        read(komga)
        read(known, komga)
        let again = refresh.beginCount(of: known.id)
        try await eventually("The new crawl is not shown") { task.shows.last?.subtitle == "Reading the catalog" }
        #expect(task.shows.last?.fraction == before)
        again.note(1)
        try await eventually("The new count is not shown") { task.shows.last?.subtitle == "1 list read" }
        let after = try #require(task.shows.last?.fraction)
        #expect(after > before)
    }

    @Test("A task after one that iOS has ended starts at zero and still tells all lists")
    func progressOfASecondTask() async throws {
        let count = refresh.beginCount(of: stump.id)
        read(stump)
        let first = system.begin()
        count.note(7)
        #expect(try await fraction(of: first, at: 7) > 0)
        first.expire()
        count.note(9)
        read(stump, komga)
        let second = system.begin()
        #expect(second.shows.first?.subtitle == "9 lists read")
        #expect(second.shows.first?.fraction == 0)
    }

    @Test("The lists of a source that has been read still count")
    func listsOfAnEndedSource() async throws {
        let first = BackgroundRefresh.Item(id: "a", name: "Stump", expectedLists: 100)
        let second = BackgroundRefresh.Item(id: "b", name: "Komga", expectedLists: 300)
        let counts = [refresh.beginCount(of: first.id), refresh.beginCount(of: second.id)]
        read(first, second)
        let task = system.begin()
        counts[0].note(100)
        read(second)
        counts[1].note(100)
        let shown = try await fraction(of: task, at: 200)
        #expect(isClose(shown, to: 0.495))
    }

    @Test("A record tells the lists of a full read only if it missed nothing")
    func record() {
        var record = OPDSRefreshRecord()
        #expect(record.listsOfLastFullRead == nil)
        func note(_ gaps: OPDSCrawlGaps) {
            let index = OPDSLibraryIndex(series: [], volumes: [], editions: [], feedCount: 1324, gaps: gaps)
            record.note(index, isFirstRead: false, startedAt: Date(), wasAskedFor: true)
        }
        for gaps in [OPDSCrawlGaps(), OPDSCrawlGaps(readOutOfTurn: true)] {
            note(gaps)
            #expect(record.listsOfLastFullRead == 1324)
        }
        note(OPDSCrawlGaps(failedFeeds: 1))
        #expect(record.listsOfLastFullRead == nil)
        note(OPDSCrawlGaps(unreadableItems: 1))
        #expect(record.listsOfLastFullRead == nil)
        note(OPDSCrawlGaps())
        record.note(
            URLError(.timedOut), feedCount: nil, isFirstRead: false, hasSeries: true, startedAt: Date(),
            wasAskedFor: true
        )
        #expect(record.listsOfLastFullRead == nil)
    }

    // MARK: - In the app

    /// A library with one series, whose app can ask for tasks. Its root is held back until the gate opens. A test has
    /// to leave the app before that: after its last list a crawl asks for nothing more, and it saves also while the app
    /// may not work.
    private func heldLibrary() async throws -> (library: OPDSLibrary, gate: CatalogServer.Gate) {
        let library = try await OPDSLibrary()
        library.environment.allowBackgroundRefresh(through: system)
        library.environment.backgroundRefresh.interval = .milliseconds(1)
        library.serveSeries(["a"])
        return (library, library.server.hold("/opds"))
    }

    @Test("A refresh that a person asked for goes on while the app is away", arguments: [false, true])
    func goesOn(refreshesAll: Bool) async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let refresh = RefreshUnderWay {
            if refreshesAll {
                await environment.refreshAllSources()
            } else {
                try await library.refresh()
            }
        }
        await gate.reached()
        #expect(system.requests.map(\.title) == ["Refreshing Komga"])
        let task = system.begin()
        environment.didEnterBackground()
        #expect(environment.foregroundGate.isOpen)
        var wasOpenAtTheEnd: Bool?
        task.onEnd = { _ in wasOpenAtTheEnd = environment.foregroundGate.isOpen }

        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(task.ended == true)
        #expect(wasOpenAtTheEnd == false)
        #expect(!environment.foregroundGate.isOpen)
        #expect(environment.opdsRefreshRecords[library.source.id]?.listsOfLastFullRead == 2)
    }

    @Test("The task shows how many lists the refresh has read")
    func listsOfTheCrawl() async throws {
        let (library, gate) = try await heldLibrary()
        let secondGate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let task = system.begin()
        #expect(task.shows.last?.subtitle == "Reading the catalog")
        library.environment.didEnterBackground()
        gate.open()
        await secondGate.reached()
        try await eventually("The root is not counted") { task.shows.last?.subtitle == "1 list read" }
        secondGate.open()
        try await refresh.end().get()
        try await library.comeBack()

        // The last refresh tells how many there are.
        let (nextRoot, nextGate) = (library.server.hold("/opds"), library.server.hold("/series/a"))
        let next = RefreshUnderWay { try await library.refresh() }
        await nextRoot.reached()
        let nextTask = system.begin()
        nextRoot.open()
        await nextGate.reached()
        try await eventually("The root is not counted again") { nextTask.shows.last?.subtitle == "1 list read" }
        #expect(isClose(nextTask.shows.last?.fraction, to: 0.495))
        nextGate.open()
        try await next.end().get()
    }

    @Test("A refresh that the app began by itself waits")
    func automaticRefreshWaits() async throws {
        let (library, gate) = try await heldLibrary()
        let refresh = RefreshUnderWay { await library.environment.refreshOnForegroundIfNeeded() }
        await gate.reached()
        library.environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()
        #expect(system.requests.isEmpty)

        try await library.comeBack()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(system.requests.isEmpty)
    }

    @Test("The task begins only after the app has left")
    func beginsInTheAbsence() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        #expect(!environment.foregroundGate.isOpen)
        gate.open()
        try await library.waitsForTheApp()

        let task = system.begin()
        #expect(environment.foregroundGate.isOpen)
        #expect(environment.screenAwake.reasons == [])
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(task.ended == true)
        #expect(!environment.foregroundGate.isOpen)
    }

    @Test("When iOS ends the task, the refresh waits, and goes on at the return")
    func expiresInTheAbsence() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let task = system.begin()
        environment.didEnterBackground()
        // The connection is lost with the task, and that is no fault of the server.
        library.server.dropRequests(for: "/series/a", count: 1)
        let secondGate = library.server.hold("/series/a")
        gate.open()
        await secondGate.reached()
        task.expire()
        #expect(task.ended == false)
        #expect(!environment.foregroundGate.isOpen)
        secondGate.open()
        try await library.waitsForTheApp()
        #expect(refresh.result == nil)

        try await library.comeBack()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        let record = try #require(environment.opdsRefreshRecords[library.source.id])
        #expect(record.problem == nil)
        #expect(record.lastGoodAt != nil)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(system.requests.count == 1)
    }

    @Test("The end of a task in front changes nothing")
    func expiresInFront() async throws {
        let (library, gate) = try await heldLibrary()
        let foregroundGate = library.environment.foregroundGate
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        system.begin().expire()
        #expect(foregroundGate.isOpen)
        #expect(foregroundGate.departures == 0)
        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(foregroundGate.isOpen)
    }

    @Test("A refresh that fails ends the task without success")
    func failedRefresh() async throws {
        let (library, gate) = try await heldLibrary()
        library.server["/opds"] = .status(500)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let task = system.begin()
        library.environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: (any Error).self) { try result.get() }
        #expect(task.ended == false)

        try await library.comeBack()
        library.serveSeries(["a"])
        let nextGate = library.server.hold("/opds")
        let next = RefreshUnderWay { try await library.refresh() }
        await nextGate.reached()
        let nextTask = system.begin()
        library.environment.didEnterBackground()
        nextGate.open()
        try await next.end().get()
        #expect(nextTask.ended == true)
    }

    @Test("Cancelling after an earlier failure is no failure")
    func cancelAfterAFailure() async throws {
        let (library, gate) = try await heldLibrary()
        library.server["/opds"] = .status(500)
        let failed = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let failedTask = system.begin()
        gate.open()
        _ = try await failed.end()
        #expect(failedTask.ended == false)

        library.serveSeries(["a"])
        let nextGate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await nextGate.reached()
        let task = system.begin()
        library.environment.didEnterBackground()
        library.environment.cancelRefresh(of: library.source)
        #expect(task.ending == .cancelled(title: "Refresh cancelled", subtitle: "No lists read"))
        #expect(!library.environment.foregroundGate.isOpen)
        nextGate.open()
        _ = try await refresh.end()
        #expect(system.requests.count == 2)
    }

    @Test("A task that begins during a save that then fails ends without success")
    func beginsDuringAFailingSave() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        // The batches of a first read are saved before its crawl ends, so this one is not the first.
        gate.open()
        try await library.refresh()
        library.serveSeries(["b"])
        let (lastList, save) = (library.server.hold("/series/b"), CatalogServer.Gate())
        try await library.failSaves(true, ofSeries: "b", after: save)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await lastList.reached()
        environment.didEnterBackground()
        lastList.open()
        await save.reached()
        let task = system.begin()
        save.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(task.ended == false)
        // The next return does it again, so nothing is told of it.
        #expect(environment.refreshNotices(for: .all).isEmpty)
        #expect(!environment.foregroundGate.isOpen)
    }

    @Test("A refresh that the app does again after its save failed in an absence asks for no task")
    func doneAgain() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let lastList = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        gate.open()
        await lastList.reached()
        try await library.failSaves(true)
        environment.didEnterBackground()
        lastList.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }

        try await library.failSaves(false)
        try await library.comeBack()
        #expect(library.seriesTitles == ["a"])
        #expect(library.server.requestCount(for: "/opds") == 2)
        #expect(system.requests.count == 1)
    }

    @Test("An interrupted source is not begun again while the app is away with a task running")
    func interruptedSourceWaitsForTheReturn() async throws {
        let start = Date()
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        environment.allowBackgroundRefresh(through: system)
        library.serveSeries(["a"])
        // The batches of a first read are saved before its crawl ends, so the save that fails is not of the first.
        try await library.refresh()
        library.serveSeries(["a", "b"])
        other.listOPDSSeries(["c"])
        let otherSource = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let otherGate = other.hold("/opds")
        let refresh = RefreshUnderWay { try await environment.refreshSource(otherSource) }
        await otherGate.reached()

        let saveGate = CatalogServer.Gate()
        try await library.failSaves(true, ofSeries: "b", after: saveGate)
        let earlierReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(120))
        }
        await saveGate.reached()
        environment.didEnterBackground()
        let task = system.begin()
        #expect(environment.foregroundGate.isOpen)
        // The earlier return now finds that the save has failed.
        saveGate.open()
        try await earlierReturn.end().get()
        #expect(library.server.requestCount(for: "/opds") == 2)

        try await library.failSaves(false)
        try await library.comeBack(now: start.addingTimeInterval(240))
        #expect(library.server.requestCount(for: "/opds") == 3)
        #expect(library.seriesTitles == ["a", "b"])
        otherGate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(task.ended == true)
    }

    @Test("The spinner of a pull closes when the app leaves with a task running")
    func pull() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let work = Task { await environment.refreshAllSources() }
        let pull = RefreshUnderWay { await environment.waitForPull(work) }
        await gate.reached()
        system.begin()
        try await Task.sleep(for: .milliseconds(50))
        #expect(pull.result == nil)
        environment.didEnterBackground()
        try await pull.end().get()
        #expect(environment.isRefreshing)
        #expect(environment.foregroundGate.isOpen)

        gate.open()
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A return with a task running refreshes the Taiyaku sources")
    func returnRefreshesTaiyaku() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("Before")
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        await gate.reached()
        try await eventually("The Taiyaku library is not refreshed") {
            library.seriesTitles == ["Before"] && !environment.isRefreshing(source)
        }
        system.begin()
        environment.didEnterBackground()

        taiyaku.listTaiyakuSeries("After")
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: Date().addingTimeInterval(120))
        }
        try await eventually("The Taiyaku library is as it was before the absence") {
            library.seriesTitles == ["After"]
        }
        #expect(taiyaku.requestCount(for: "/api/library/series") == 2)
        #expect(refresh.result == nil)
        gate.open()
        for activation in [refresh, onReturn] { try await activation.end().get() }
        #expect(library.server.requestCount(for: "/opds") == 1)
    }

    @Test("Cancelling one of two sources leaves the task to the other")
    func cancelOneOfTwo() async throws {
        let (library, gate) = try await heldLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        other.listOPDSSeries(["b"])
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let otherGate = other.hold("/opds")
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        await gate.reached()
        await otherGate.reached()
        let task = system.begin()
        #expect(task.shows.last?.title == "Refreshing 2 sources")
        environment.cancelRefresh(of: library.source)
        try await eventually("The title is not that of the source left") {
            task.shows.last?.title == "Refreshing Other"
        }
        #expect(task.ended == nil)

        environment.didEnterBackground()
        for gate in [gate, otherGate] { gate.open() }
        try await refresh.end().get()
        #expect(library.seriesTitles == ["b"])
        #expect(task.ending == .cancelled(title: "Refreshed 1 of 2 sources", subtitle: "2 lists read"))
        #expect(system.requests.count == 1)
    }

    @Test("Deleting one of two sources after the other was cancelled ends the task as cancelled")
    func deleteAfterACancel() async throws {
        let (library, gate) = try await heldLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        other.listOPDSSeries(["b"])
        let otherSource = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let otherGate = other.hold("/opds")
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        await gate.reached()
        await otherGate.reached()
        let task = system.begin()
        environment.cancelRefresh(of: library.source)
        try environment.deleteSource(otherSource)
        #expect(task.ending == .cancelled(title: "Refresh cancelled", subtitle: "No lists read"))
        for gate in [gate, otherGate] { gate.open() }
        _ = try await refresh.end()
    }

    @Test("A refresh that is cancelled and begun again has a task of its own")
    func cancelAndBeginAgain() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let secondGate = library.server.hold("/series/a")
        let cancelled = RefreshUnderWay { try await library.refresh() }
        gate.open()
        await secondGate.reached()
        let task = system.begin()
        #expect(task.shows.last?.subtitle == "1 list read")

        let nextGate = library.server.hold("/opds")
        environment.cancelRefresh(of: library.source)
        let next = RefreshUnderWay { try await library.refresh() }
        #expect(task.ending == .cancelled(title: "Refresh cancelled", subtitle: "1 list read"))
        secondGate.open()
        _ = try await cancelled.end()
        await nextGate.reached()
        #expect(system.requests.count == 2)
        #expect(system.requests.last?.subtitle == "Reading the catalog")
        let nextTask = system.begin()
        environment.didEnterBackground()
        nextGate.open()
        try await next.end().get()
        #expect(nextTask.ending == .done)
        #expect(library.seriesTitles == ["a"])
    }

    @Test("The screen may go off while the app is away")
    func screen() async throws {
        let (library, gate) = try await heldLibrary()
        let environment = library.environment
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        system.begin()
        #expect(environment.screenAwake.reasons == [.refresh])
        environment.didEnterBackground()
        #expect(environment.foregroundGate.isOpen)
        #expect(environment.screenAwake.reasons == [])

        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation() }
        try await eventually("The screen can go off after the return") {
            environment.screenAwake.reasons == [.refresh]
        }
        gate.open()
        for activation in [refresh, onReturn] { try await activation.end().get() }
        #expect(environment.screenAwake.reasons == [])
    }
}

/// Stands in for iOS: it keeps what it is asked for, and the test begins, refuses and ends the tasks.
@MainActor
final class FakeTaskSystem: BackgroundTaskSystem {
    struct Request {
        let title: String
        let subtitle: String
        let began: @MainActor (any RunningBackgroundTask) -> Void
        let refused: @MainActor () -> Void
    }

    @MainActor
    final class RunningTask: RunningBackgroundTask {
        struct Show: Equatable {
            let title: String
            let subtitle: String
            let fraction: Double
        }

        var onExpiration: (@MainActor () -> Void)?
        var onEnd: (@MainActor (BackgroundTaskEnding) -> Void)?
        private(set) var shows: [Show] = []
        /// Nil while it goes on.
        private(set) var ending: BackgroundTaskEnding?
        /// The success that iOS is told, or nil while it goes on.
        var ended: Bool? { ending.map(\.isSuccess) }

        func show(title: String, subtitle: String, fraction: Double) {
            shows.append(Show(title: title, subtitle: subtitle, fraction: fraction))
        }

        func end(_ ending: BackgroundTaskEnding) {
            #expect(self.ending == nil, "A task is ended once")
            self.ending = ending
            onEnd?(ending)
        }

        /// Ends the task as iOS or the person does.
        func expire() {
            onExpiration?()
        }
    }

    private(set) var requests: [Request] = []

    func request(
        title: String, subtitle: String,
        began: @escaping @MainActor (any RunningBackgroundTask) -> Void, refused: @escaping @MainActor () -> Void
    ) {
        requests.append(Request(title: title, subtitle: subtitle, began: began, refused: refused))
    }

    /// Starts the task of one request, by default the last.
    @discardableResult
    func begin(_ index: Int? = nil) -> RunningTask {
        let task = RunningTask()
        requests[index ?? requests.count - 1].began(task)
        return task
    }
}
