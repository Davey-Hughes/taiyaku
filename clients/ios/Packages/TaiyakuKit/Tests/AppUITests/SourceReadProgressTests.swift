import Foundation
import Observation
import Testing
@testable import AppUI
import CoreModels
import OPDSClient

/// What the line of a source that is being read says, and when it changes.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SourceReadProgressTests {
    @Test("The line says how far the read is", arguments: [
        (OPDSCrawlProgress.Stage.catalog, "Stump: reading the catalog"),
        (.findingSeries(found: 340), "Stump: 340 series found"),
        (.findingSeries(found: 1127), "Stump: 1,127 series found"),
        (.series(read: 400, listed: 1127, library: nil), "Stump: 400 of 1,127 series"),
        (.series(read: 1400, listed: 1600, library: "Manga"), "Stump: 1,400 of 1,600 series in Manga"),
        (.lists(read: 1340), "Stump: 1,340 lists read"),
        (.lastLists, "Stump: reading the last lists"),
    ])
    func texts(stage: OPDSCrawlProgress.Stage, text: String) async throws {
        for isWaiting in [false, true] {
            let progress = SourceReadProgress(source: Self.stump, startedAt: .now)
            let report = OPDSCrawlProgress(stage: stage, isWaitingForServer: isWaiting)
            progress.report(report)
            try await eventually("The report is not shown") { progress.stage == .opds(report) }
            #expect(Self.text(of: progress) == text + (isWaiting ? ", waiting for the server" : ""))
        }
    }

    @Test("The line of a read without a count says what is done")
    func textsWithoutACount() async throws {
        let opds = SourceReadProgress(source: Self.stump, startedAt: .now)
        #expect(Self.text(of: opds) == "Stump: reading the catalog")
        opds.noteSaving()
        try await eventually("Saving is not shown") { opds.stage == .saving }
        #expect(Self.text(of: opds) == "Stump: saving")

        for (requests, text) in [
            (0, "checking for removed books"), (1, "checking for removed books, 1 request done"),
            (1200, "checking for removed books, 1,200 requests done"),
        ] {
            opds.reportCheck(requestsDone: requests)
            try await eventually("The look is not shown") { opds.stage == .checkingForRemovedBooks(requests) }
            #expect(Self.text(of: opds) == "Stump: \(text)")
        }

        let home = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: nil)
        let taiyaku = SourceReadProgress(source: home, startedAt: .now)
        #expect(taiyaku.text(sourceName: "Home") == "Home: reading the library")
    }

    @Test("Numbers are written as the reader writes them")
    func numbersOfAnotherLocale() async throws {
        let progress = SourceReadProgress(source: Self.stump, startedAt: .now)
        progress.report(Self.read(400))
        try await eventually("The report is not shown") { progress.stage == .opds(Self.read(400)) }
        #expect(progress.text(sourceName: "Stump", locale: Locale(identifier: "de_DE")) == "Stump: 400 of 1.127 series")
    }

    @Test("Reports are shown at most every interval, and the last one in the end")
    func reportsAreShownAtMostEveryInterval() async throws {
        let interval = Duration.milliseconds(200)
        let progress = SourceReadProgress(source: Self.stump, startedAt: .now, interval: interval)
        let changes = AppUITestBox<[ContinuousClock.Instant]>([])
        Self.noteChanges(of: progress, in: changes)
        progress.report(Self.read(0))
        try await eventually("The first report is not shown") { progress.stage == .opds(Self.read(0)) }

        Thread.detachNewThread {
            for count in 1...1000 {
                progress.report(Self.read(count))
                // The reports go on over several intervals, and the last one comes within one.
                Thread.sleep(forTimeInterval: 0.0005)
            }
        }
        try await eventually("The last report is not shown") { progress.stage == .opds(Self.read(1000)) }
        let times = changes.get()
        #expect(times.count > 2)
        for (earlier, later) in zip(times, times.dropFirst()) {
            #expect(later - earlier >= interval)
        }
    }

    @Test("A report does not wait for the main actor")
    func reportReturnsAtOnce() {
        let progress = SourceReadProgress(source: Self.stump, startedAt: .now)
        let hasReturned = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            for count in 0..<1000 { progress.report(Self.read(count)) }
            hasReturned.signal()
        }
        // This holds the main actor.
        #expect(hasReturned.wait(timeout: .now() + 10) == .success)
    }

    @Test("No report of the crawl takes the place of saving, whether it came before or after")
    func savingStays() async throws {
        let interval = Duration.milliseconds(20)
        let progress = SourceReadProgress(source: Self.stump, startedAt: .now, interval: interval)
        progress.report(Self.read(1))
        try await eventually("The first report is not shown") { progress.stage == .opds(Self.read(1)) }
        // This one still waits for the interval when the save begins.
        progress.report(Self.read(2))
        progress.noteSaving()
        progress.report(Self.read(3))
        try await eventually("Saving is not shown") { progress.stage == .saving }
        progress.report(Self.read(4))
        try await Task.sleep(for: interval * 5)
        #expect(progress.stage == .saving)
    }

    @Test("A crawl that begins after a save, while the source is still being read, is shown again")
    func crawlAfterASave() async throws {
        let progress = SourceReadProgress(source: Self.stump, startedAt: .now, interval: .milliseconds(20))
        progress.noteSaving()
        try await eventually("Saving is not shown") { progress.stage == .saving }
        progress.noteCrawl()
        progress.report(Self.read(1))
        try await eventually("The later crawl is not shown") { progress.stage == .opds(Self.read(1)) }
    }

    private static let stump = Source(id: "stump", kind: .opds, name: "Stump", baseURL: nil)

    private static func text(of progress: SourceReadProgress) -> String {
        progress.text(sourceName: "Stump", locale: Locale(identifier: "en_US"))
    }

    private nonisolated static func read(_ count: Int) -> OPDSCrawlProgress {
        OPDSCrawlProgress(stage: .series(read: count, listed: 1127, library: nil), isWaitingForServer: false)
    }

    private static func noteChanges(
        of progress: SourceReadProgress, in changes: AppUITestBox<[ContinuousClock.Instant]>
    ) {
        withObservationTracking {
            _ = progress.stage
        } onChange: {
            changes.modify { $0.append(.now) }
            Task { @MainActor in noteChanges(of: progress, in: changes) }
        }
    }
}
