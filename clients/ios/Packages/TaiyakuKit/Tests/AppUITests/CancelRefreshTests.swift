import CoreModels
import Foundation
import OPDSClient
import Testing
@testable import AppUI

/// Cancelling the refresh of one OPDS source, and what the app then leaves alone.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct CancelRefreshTests {
    // MARK: - The record

    @Test("A cancelled source is due again after a day, and when the clock was set back")
    func dueAfterACancel() {
        var record = OPDSRefreshRecord()
        let start = Date(timeIntervalSinceReferenceDate: 788_000_000)
        record.noteCancel(at: start, isFirstRead: true)
        #expect(!record.isDue(at: start))
        #expect(!record.isDue(at: start + 24 * 3600 - 1))
        #expect(record.isDue(at: start + 24 * 3600))
        #expect(record.isDue(at: start - 1))
        #expect(record.isOnFirstRead)
        record.noteReadAfterCancel()
        #expect(record.isDue(at: start) && record.isOnFirstRead)
        #expect(record.remark() == nil)
    }

    @Test("A cancel leaves the missed volumes, the problem and whether it was closed as they were")
    func cancelKeepsTheRest() throws {
        let start = Date(timeIntervalSinceReferenceDate: 788_000_000)
        var record = OPDSRefreshRecord()
        #expect(record.noteMissing(["gone"], isComplete: true) == [])
        record.note(
            URLError(.badServerResponse), feedCount: nil, isFirstRead: false, hasSeries: true, startedAt: start,
            wasAskedFor: false
        )
        let before = record
        var closed = record
        closed.close()

        record.noteCancel(at: start, isFirstRead: false)
        closed.noteCancel(at: start, isFirstRead: false)
        var stored = try JSONDecoder().decode(OPDSRefreshRecord.self, from: JSONEncoder().encode(record))

        #expect(stored.cancelledAt == start)
        var readAgain = stored
        readAgain.noteReadAfterCancel()
        #expect(readAgain == before)
        #expect(stored.noteMissing(["gone"], isComplete: true) == ["gone"])
        #expect(stored.isNotice)
        #expect(!stored.isOnFirstRead)
        #expect(closed.problem != nil && !closed.isNotice)
    }

    @Test("An edit of a source takes away its cancel, and keeps that it was on its first read")
    func editAfterACancel() {
        var record = OPDSRefreshRecord()
        record.noteCancel(at: Date(timeIntervalSinceReferenceDate: 788_000_000), isFirstRead: true)
        let edited = record.afterEdit
        #expect(edited?.isOnFirstRead == true)
        #expect(edited?.cancelledAt == nil)
    }

    @Test("Sources says when a refresh was cancelled, with the day when that was not today")
    func textOfACancel() throws {
        let locale = Locale(identifier: "en_GB")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        let cancelled = try #require(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 14, minute: 5))
        )
        var record = OPDSRefreshRecord()
        record.noteCancel(at: cancelled, isFirstRead: false)
        func remark(daysLater days: Double) -> String? {
            record.remark(now: cancelled + days * 24 * 3600, calendar: calendar, locale: locale)
        }
        let today = "Cancelled at 14:05. The app reads it again after a day, or when you refresh."
        let later = "Cancelled on 24 Dec at 14:05. The app reads it again after a day, or when you refresh."
        #expect(remark(daysLater: 0) == today)
        #expect(remark(daysLater: 1) == later)

        record.note(
            URLError(.networkConnectionLost), feedCount: nil, isFirstRead: false, hasSeries: true,
            startedAt: cancelled, wasAskedFor: false
        )
        #expect(record.lastTryGotNoAnswer == true)
        #expect(remark(daysLater: 0) == today)
        #expect(remark(daysLater: 1) == later)
    }

    @Test("A record of an earlier version has no cancel")
    func recordOfAnEarlierVersion() throws {
        let stored = #"{"crawledAt":788000000,"wait":12,"missedVolumes":[],"closed":[]}"#
        let record = try JSONDecoder().decode(OPDSRefreshRecord.self, from: Data(stored.utf8))
        #expect(record.cancelledAt == nil)
    }

    // MARK: - A cancelled read

    @Test("A cancelled first read keeps its series, stays stopped for a day, and then has batches again")
    func cancelledFirstRead() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        library.server.countOPDSSeries(["a", "last"])
        let gate = library.server.hold("/series/last")
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        environment.cancelRefresh(of: source)
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(library.seriesTitles == ["a"])
        #expect(!environment.isRefreshing && !environment.isRefreshing(source))
        #expect(environment.refreshNotices(for: .all).isEmpty && environment.lastErrorMessage == nil)
        #expect(environment.opdsRefreshRecords[source.id]?.isOnFirstRead == true)
        #expect(environment.opdsRefreshesAskedFor == [])

        let reads = library.server.requestCount(for: "/opds")
        try await library.comeBack(now: Date() + 23 * 3600)
        #expect(library.server.requestCount(for: "/opds") == reads)
        let next = RefreshUnderWay { try await library.comeBack(now: Date() + 24 * 3600 + 60) }
        try await eventually("The read has no batches") { environment.firstReadBatches[source.id] != nil }
        gate.open()
        try await next.end().get()
        #expect(library.seriesTitles == ["a", "last"])
        #expect(environment.unfinishedFirstReads == [])
    }

    @Test("A cancelled source stays stopped for a day after a relaunch too")
    func staysCancelledAfterARelaunch() async throws {
        let library = try await OPDSLibrary()
        try await cancelFirstRead(in: library).open()
        let relaunched = relaunch(library)
        let reads = library.server.requestCount(for: "/opds")
        for (wait, count) in [(23.0 * 3600, 0), (24 * 3600 + 60, 1)] {
            let activation = RefreshUnderWay { await relaunched.handleForegroundActivation(now: Date() + wait) }
            try await activation.end().get()
            #expect(library.server.requestCount(for: "/opds") == reads + count, "\(wait)")
        }
    }

    @Test("Cancelling a later refresh before its save notes only the cancel and the cut-off read, and waits a day")
    func cancelledLaterRefresh() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        library.serveSeries(["a"])
        try await library.refresh()
        var expected = try #require(environment.opdsRefreshRecords[source.id])
        #expect(expected.lastGoodAt != nil)

        library.serveSeries(["a", "b"])
        let gate = library.server.hold("/series/b")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.cancelRefresh(of: source)
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        gate.open()
        #expect(library.seriesTitles == ["a"])
        let record = try #require(environment.opdsRefreshRecords[source.id])
        // Its full read began, and never came to its end.
        expected.noteFullReadBegins()
        expected.noteCancel(at: try #require(record.cancelledAt), isFirstRead: false)
        #expect(record == expected)

        // The usual wait of so small a source is seconds, and is over long before the day is.
        let reads = library.server.requestCount(for: "/opds")
        try await library.comeBack(now: Date() + 23 * 3600)
        #expect(library.server.requestCount(for: "/opds") == reads)
        try await library.comeBack(now: Date() + 24 * 3600 + 60)
        #expect(library.server.requestCount(for: "/opds") == reads + 1)
    }

    @Test("A cancel during the save shows what is stored by then, and removes nothing")
    func cancelDuringTheSave() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        // One complete refresh has missed "gone", so the next one that comes to its end removes it.
        library.serveSeries(["a", "gone"])
        try await library.refresh()
        library.serveSeries(["a"])
        try await library.refresh()
        var expected = try #require(environment.opdsRefreshRecords[library.source.id])

        // A save goes in steps of about 200 volumes, so the large series is stored before "b" is written.
        library.serveSeries(["large", "b"])
        library.server["/series/large"] = .feed(CatalogServer.volumes((1...201).map { "large-\($0)" }))
        let save = try await environment.holdSaves(ofSeries: "b")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await save.reached()
        environment.cancelRefresh(of: library.source)
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(library.seriesTitles == ["a", "gone", "large"])
        let stored = try environment.catalogStore.fetchSeries(sourceID: library.source.id, includeEPUBOnly: true)
        #expect(stored.map(\.title).sorted() == library.seriesTitles)
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])
        #expect(try library.volumeIDs(inSeries: "gone") == ["gone-1"])
        let record = try #require(environment.opdsRefreshRecords[library.source.id])
        // Its full read began, and never came to its end.
        expected.noteFullReadBegins()
        expected.noteCancel(at: try #require(record.cancelledAt), isFirstRead: false)
        #expect(record == expected)
    }

    @Test("After a cancel during the save an open search does not show a series that has left the library")
    func searchAfterACancelDuringTheSave() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        func serve(manga: [String], comics: [String]) {
            server["/opds"] = .feed(CatalogServer.navigation([], links: [("Libraries", "/libraries")]))
            server["/libraries"] = .feed(CatalogServer.navigation(
                [], links: [("Manga", "/libraries/manga"), ("Comics", "/libraries/comics")]
            ))
            for (name, titles) in [("manga", manga), ("comics", comics)] {
                server["/libraries/\(name)"] = .feed(
                    CatalogServer.navigation([], links: [("Series", "/libraries/\(name)/series")])
                )
                server["/libraries/\(name)/series"] = .feed(CatalogServer.navigation(titles))
                for title in titles { server["/series/\(title)"] = .feed(CatalogServer.volumes(["\(title)-1"])) }
            }
        }
        serve(manga: ["River", "Riverside"], comics: ["a"])
        try await library.refresh()
        let manga = try #require(environment.opdsLibraries.first { $0.name == "Manga" })
        environment.selectedLibraryScope = .opdsLibrary(sourceID: library.source.id, libraryID: manga.id)
        environment.librarySearchText = "river"
        await search(in: environment)
        #expect(searchResults(in: environment) == ["River", "Riverside"])

        // The large series ends the first step of the save, so "Riverside" has moved before "b" is written.
        serve(manga: ["River"], comics: ["a", "Riverside", "large", "b"])
        server["/series/large"] = .feed(CatalogServer.volumes((1...201).map { "large-\($0)" }))
        let save = try await environment.holdSaves(ofSeries: "b")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await save.reached()
        let version = environment.dataVersion
        environment.cancelRefresh(of: library.source)
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(library.seriesTitles == ["River", "Riverside", "a", "large"])
        #expect(environment.dataVersion == version + 1)
        #expect(searchResults(in: environment) == [])
        await search(in: environment)
        #expect(searchResults(in: environment) == ["River"])
    }

    @Test("A cancel before the save shows the series of a batch, and leaves the results of an open search in place")
    func searchAfterACancelBeforeTheSave() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        library.server.countOPDSSeries(["River", "Riverside", "last"])
        let (second, last) = (library.server.hold("/series/Riverside"), library.server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["River"] }
        environment.librarySearchText = "river"
        await search(in: environment)
        environment.isLibraryScrolledDown = true
        second.open()
        let batches = try #require(environment.firstReadBatches[source.id])
        try await eventually("The batch is not saved") { batches.hasUnshownSeries && !batches.isRunning }

        let version = environment.dataVersion
        environment.cancelRefresh(of: source)
        _ = try await refresh.end()
        last.open()
        #expect(library.seriesTitles == ["River", "Riverside"])
        #expect(environment.dataVersion == version + 1)
        #expect(searchResults(in: environment) == ["River"])
        await search(in: environment)
        #expect(searchResults(in: environment) == ["River", "Riverside"])
    }

    @Test("The other sources of a refresh of all are read on")
    func othersGoOn() async throws {
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        let otherSource = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        library.serveSeries(["a"])
        other.listOPDSSeries(["b"])
        let gates = [library.server.hold("/series/a"), other.hold("/series/b")]
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        for gate in gates { await gate.reached() }
        environment.cancelRefresh(of: library.source)
        try await eventually("The cancelled read does not end") { !environment.isRefreshing(library.source) }
        #expect(environment.isRefreshing && environment.isRefreshing(otherSource))
        for gate in gates { gate.open() }
        try await refresh.end().get()
        #expect(library.seriesTitles == ["b"])
        #expect(environment.opdsRefreshRecords[library.source.id]?.cancelledAt != nil)
        #expect(environment.opdsRefreshRecords[otherSource.id]?.cancelledAt == nil)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("Only the refresh of an OPDS source can be cancelled")
    func whatCanBeCancelled() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (taiyakuSource, taiyaku) = try await library.addTaiyakuSource()
        library.serveSeries(["a"])
        taiyaku.listTaiyakuSeries("b")
        #expect(!environment.canCancelRefresh(of: library.source))
        let gates = [library.server.hold("/opds"), taiyaku.hold("/api/library/series")]
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        for gate in gates { await gate.reached() }
        #expect(environment.canCancelRefresh(of: library.source))
        #expect(environment.isRefreshing(taiyakuSource) && !environment.canCancelRefresh(of: taiyakuSource))
        environment.cancelRefresh(of: taiyakuSource)
        for gate in gates { gate.open() }
        try await refresh.end().get()
        #expect(!environment.canCancelRefresh(of: library.source))
        #expect(library.seriesTitles == ["a", "b"])
    }

    @Test("A cancel also ends the second try of a refresh whose save an absence cut off")
    func cancelledSecondTry() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let save = CatalogServer.Gate()
        try await library.failSaves(true, after: save)
        let first = RefreshUnderWay { try await library.refresh() }
        await save.reached()
        environment.didEnterBackground()
        save.open()
        _ = try await first.end()
        try await library.failSaves(false)

        let gate = library.server.hold("/series/a")
        let secondTry = RefreshUnderWay { try await library.comeBack() }
        await gate.reached()
        environment.cancelRefresh(of: library.source)
        gate.open()
        try await secondTry.end().get()
        #expect(library.server.requestCount(for: "/opds") == 2)
        try await library.comeBack()
        #expect(library.server.requestCount(for: "/opds") == 2)
    }

    // MARK: - What comes while the cancelled read is still ending

    @Test("Refreshes asked for right after a cancel wait for the cancelled read, and share one of their own")
    func refreshWhileTheCancelledReadEnds() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        #expect(environment.screenAwake.reasons == [.refresh])
        environment.cancelRefresh(of: source)
        let next = (1...2).map { _ in RefreshUnderWay { await environment.refreshForRow(of: source) } }
        #expect(environment.screenAwake.reasons == [])

        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        waits.end()
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        try await eventually("The screen can go off") { environment.screenAwake.reasons == [.refresh] }
        gate.open()
        for refresh in next { try await refresh.end().get() }
        #expect(library.seriesTitles == ["a", "last"])
        #expect(library.server.requestCount(for: "/opds") == 2)
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt == nil)
        #expect(isSynced(source, in: environment))
        #expect(environment.screenAwake.reasons == [])
    }

    @Test("Nothing can be cancelled while a cancelled read is still ending, and its end is told to who asked")
    func nothingToCancelWhileTheReadEnds() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        #expect(environment.canCancelRefresh(of: source))
        environment.cancelRefresh(of: source)
        #expect(environment.isRefreshing(source) && !environment.canCancelRefresh(of: source))
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        let isTold = AppUITestBox(false)
        let canCancel = withObservationTracking {
            environment.canCancelRefresh(of: source)
        } onChange: {
            isTold.set(true)
        }
        #expect(!canCancel && !isTold.get())

        waits.end()
        _ = try await first.end()
        try await eventually("The new read cannot be cancelled") { environment.canCancelRefresh(of: source) }
        #expect(isTold.get())
        gate.open()
        try await next.end().get()
        #expect(!environment.canCancelRefresh(of: source))
    }

    @Test("Everything can be asked for again once a full read is cancelled, also while that is still ending")
    func everythingWhileTheCancelledReadEnds() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        #expect(environment.isReadingEverything(of: source))
        environment.cancelRefresh(of: source)
        let isTold = AppUITestBox(false)
        let isReadingEverything = withObservationTracking {
            environment.isReadingEverything(of: source)
        } onChange: {
            isTold.set(true)
        }
        #expect(environment.isRefreshing(source) && !isReadingEverything && !isTold.get())
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        #expect(environment.isReadingEverything(of: source) && isTold.get())

        waits.end()
        _ = try await first.end()
        gate.open()
        try await next.end().get()
        #expect(!environment.isReadingEverything(of: source))
    }

    @Test("A return leaves a source alone whose cancelled read is still ending, and takes no request for it away")
    func returnWhileTheCancelledReadEnds() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        try await library.comeBack()
        #expect(first.result == nil)
        #expect(environment.opdsRefreshesAskedFor == [source.id])
        waits.end()
        gate.open()
        _ = try await first.end()
        try await next.end().get()
        #expect(library.server.requestCount(for: "/opds") == 2)
    }

    @Test("A return that reads another source does not read one again whose cancelled read ends meanwhile", arguments: [
        false, true,
    ])
    func returnBesideAnotherSource(isAskedFor: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        let otherGate = try await addSourceThatIsHeld(to: environment)
        environment.cancelRefresh(of: source)
        let back = RefreshUnderWay { try await library.comeBack() }
        await otherGate.reached()
        var next: RefreshUnderWay?
        if isAskedFor {
            next = RefreshUnderWay { try await library.refresh() }
            try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        }
        waits.end()
        _ = try await first.end()
        gate.open()
        try await next?.end().get()
        otherGate.open()
        try await back.end().get()
        #expect(library.server.requestCount(for: "/opds") == (isAskedFor ? 2 : 1))
        #expect((environment.opdsRefreshRecords[source.id]?.cancelledAt == nil) == isAskedFor)
    }

    @Test("A return that reads another source leaves one alone that a person refreshes meanwhile", arguments: [
        false, true,
    ])
    func refreshBesideAReturn(isCancelled: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = try await cancelFirstRead(in: library)
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let back = RefreshUnderWay { try await library.comeBack() }
        await otherGate.reached()
        #expect(library.server.requestCount(for: "/opds") == 1)

        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        if isCancelled { environment.cancelRefresh(of: source) }
        gate.open()
        _ = try await refresh.end()
        otherGate.open()
        try await back.end().get()
        #expect(library.server.requestCount(for: "/opds") == 2)
        #expect((environment.opdsRefreshRecords[source.id]?.cancelledAt != nil) == isCancelled)
    }

    @Test("The time of a cancel is when the person asked, so a return before the read has ended waits out the day too")
    func timeOfTheCancel() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        let returnDate = Date()
        waits.end()
        gate.open()
        _ = try await first.end()
        #expect(try #require(environment.opdsRefreshRecords[source.id]?.cancelledAt) <= returnDate)
        try await library.comeBack(now: returnDate)
        #expect(library.server.requestCount(for: "/opds") == 1)
    }

    @Test("Who waited for a cancelled read waits for the next one too when that is cancelled as it begins")
    func cancelOfTheReadThatOthersWaitedFor() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        let waiting = (1...2).map { _ in RefreshUnderWay { try await library.refresh() } }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        // Called as the first of the two begins its read, before the other one goes on.
        var cancels = 0
        environment.screenAwake = ScreenAwake { isHeld in
            guard isHeld, cancels == 0 else { return }
            cancels += 1
            environment.cancelRefresh(of: source)
        }
        waits.end()
        _ = try await first.end()
        try await eventually("Neither has ended") { waiting.contains { $0.result != nil } }
        #expect(cancels == 1)
        gate.open()
        var succeeded = 0
        for refresh in waiting {
            if case .success = try await refresh.end() { succeeded += 1 }
        }
        #expect(succeeded == 1)
        #expect(library.seriesTitles == ["a", "last"])
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt == nil)
    }

    @Test("A second cancel does nothing, also to a refresh that was asked for in between")
    func secondCancel() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        #expect(environment.cancelRefresh(of: source))
        #expect(!environment.cancelRefresh(of: source))
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        #expect(!environment.cancelRefresh(of: source))
        #expect(environment.opdsRefreshesAskedFor == [source.id])
        waits.end()
        gate.open()
        _ = try await first.end()
        try await next.end().get()
        #expect(library.seriesTitles == ["a", "last"])
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt == nil)
    }

    @Test("A cancel after the end of a refresh leaves what came of it", arguments: [false, true])
    func cancelAfterTheEnd(beforeItsCallerGoesOn: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        library.serveSeries(["a"])
        let wasBeingRead = AppUITestBox<Bool?>(nil)
        let saidItCancelled = AppUITestBox<Bool?>(nil)
        let cancel: @MainActor @Sendable () -> Void = {
            wasBeingRead.set(environment.isRefreshing(source))
            saidItCancelled.set(environment.cancelRefresh(of: source))
        }
        if beforeItsCallerGoesOn {
            // The read stores its record as the last thing it does, and whoever waits for it goes on only after this.
            withObservationTracking {
                _ = environment.opdsRefreshRecords
            } onChange: {
                Task { @MainActor in cancel() }
            }
        }
        await environment.refreshForRow(of: source)
        if !beforeItsCallerGoesOn { cancel() }
        #expect(wasBeingRead.get() == beforeItsCallerGoesOn)
        #expect(saidItCancelled.get() == false)
        #expect(library.seriesTitles == ["a"])
        #expect(environment.opdsRefreshRecords[source.id]?.lastGoodAt != nil)
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt == nil)
        #expect(isSynced(source, in: environment))
    }

    @Test("A source that is edited or deleted right after a cancel has no cancel", arguments: [false, true])
    func changeAfterACancel(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        let waiting = RefreshUnderWay { try await library.refresh() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor == [source.id] }
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            try await edit(library)
            gate.open()
            // The read after an edit does not wait for the one before it.
            try await RefreshUnderWay { try await library.refresh() }.end().get()
        }
        #expect(first.result == nil)
        waits.end()
        gate.open()
        for refresh in [first, waiting] {
            let result = try await refresh.end()
            #expect(throws: CancellationError.self) { try result.get() }
        }
        #expect(library.server.requestCount(for: "/opds") == (isDeleted ? 1 : 2))
        #expect(environment.opdsRefreshRecords.values.allSatisfy { $0.cancelledAt == nil })
        #expect(library.seriesTitles == (isDeleted ? [] : ["a", "last"]))
    }

    @Test("The end of a read from before an edit does not note the cancel of the read after it")
    func cancelAfterAnEdit() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        let gate = library.server.hold("/series/last")
        let (first, firstWaits) = try await beginFirstReadThatEndsLate(in: library)
        try await edit(library)
        let (second, secondWaits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        firstWaits.end()
        _ = try await first.end()
        #expect(second.result == nil)
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt == nil)
        secondWaits.end()
        _ = try await second.end()
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt != nil)
        gate.open()
    }

    // MARK: - A pull after a cancel

    @Test("A pull on all reads a cancelled source at once, and only once, while another is still being read", arguments: [
        false, true,
    ])
    func pullOnAllAfterACancel(isAutomatic: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.longestPull = .seconds(60)
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let first = RefreshUnderWay {
            if isAutomatic {
                try await library.comeBack()
            } else {
                await environment.refreshCurrentScopeForPull()
            }
        }
        for gate in [gate, otherGate] { await gate.reached() }
        environment.cancelRefresh(of: source)
        try await eventually("The cancelled read does not end") {
            environment.opdsRefreshRecords[source.id]?.cancelledAt != nil
        }

        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("The source is not read again") { library.server.requestCount(for: "/opds") == 2 }
        gate.open()
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        #expect(first.result == nil && pull.result == nil)
        otherGate.open()
        for refresh in [first, pull] { try await refresh.end().get() }
        #expect(library.seriesTitles == ["a", "other"])
        #expect(library.server.requestCount(for: "/opds") == 2)

        // The next refresh of all has nothing to do with that cancel.
        await environment.refreshAllSources()
        #expect(library.server.requestCount(for: "/opds") == 3)
    }

    @Test("A pull on all beside a return reads a source once that was cancelled before the return", arguments: [
        false, true,
    ])
    func pullOnAllBesideAReturn(isStillEnding: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.longestPull = .seconds(60)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library)
        environment.cancelRefresh(of: source)
        if !isStillEnding {
            waits.end()
            _ = try await first.end()
        }
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let back = RefreshUnderWay { try await library.comeBack() }
        await otherGate.reached()
        #expect(library.server.requestCount(for: "/opds") == 1)

        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor.contains(source.id) }
        waits.end()
        gate.open()
        try await eventually("The series are not shown") { library.seriesTitles == ["a", "last"] }
        #expect(back.result == nil && pull.result == nil)
        otherGate.open()
        for refresh in [first, back, pull] { _ = try await refresh.end() }
        #expect(library.server.requestCount(for: "/opds") == 2)
    }

    /// What a person does after they cancelled a source for which they had pulled before.
    enum StepAfterCancel: CaseIterable { case nothing, pull, refreshAndPull }

    @Test(
        "A cancel ends what an earlier pull on all asked for, and a later pull counts",
        arguments: StepAfterCancel.allCases
    )
    func cancelAfterAPullOnAll(next: StepAfterCancel) async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.longestPull = .seconds(60)
        // So many that the source is not due again after the pause between two returns.
        library.serveSeries((1...50).map { "s\($0)" })
        try await library.refresh()
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let back = RefreshUnderWay { try await library.comeBack(now: Date() + 61) }
        await otherGate.reached()
        #expect(library.server.requestCount(for: "/opds") == 1)
        var pulls = [RefreshUnderWay { await environment.refreshCurrentScopeForPull() }]
        try await eventually("The pull asks for nothing") { environment.opdsRefreshesAskedFor.count == 2 }

        let gate = library.server.hold("/series/s50")
        let refresh = RefreshUnderWay { await environment.refreshForRow(of: source) }
        await gate.reached()
        environment.cancelRefresh(of: source)
        gate.open()
        try await refresh.end().get()
        #expect(environment.opdsRefreshRecords[source.id]?.cancelledAt != nil)
        var reads = 2
        if next == .refreshAndPull {
            await environment.refreshForRow(of: source)
            reads += 1
        }
        if next != .nothing {
            pulls.append(RefreshUnderWay { await environment.refreshCurrentScopeForPull() })
            reads += 1
            try await eventually("The source is not read") { library.server.requestCount(for: "/opds") == reads }
        }
        otherGate.open()
        for refresh in pulls + [back] { try await refresh.end().get() }
        #expect(library.server.requestCount(for: "/opds") == reads)
        #expect((environment.opdsRefreshRecords[source.id]?.cancelledAt != nil) == (next == .nothing))
    }

    @Test("A pull on a source whose cancelled read is still ending does not join the pull from before the cancel")
    func pullOnTheSourceAfterACancel() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.longestPull = .seconds(60)
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let other = RefreshUnderWay { await environment.refreshAllSources() }
        environment.selectedLibraryScope = .source(sourceID: source.id)
        let gate = library.server.hold("/series/last")
        let (first, waits) = try await beginFirstReadThatEndsLate(in: library) {
            await environment.refreshCurrentScopeForPull()
        }
        await otherGate.reached()
        environment.cancelRefresh(of: source)
        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("Nobody asks") { environment.opdsRefreshesAskedFor.contains(source.id) }
        waits.end()
        try await first.end().get()
        try await eventually("The source is not read again") { library.server.requestCount(for: "/opds") == 2 }
        gate.open()
        try await pull.end().get()
        #expect(library.seriesTitles == ["a", "last"])
        #expect(other.result == nil)
        otherGate.open()
        try await other.end().get()
        #expect(library.server.requestCount(for: "/opds") == 2)
    }

    @Test("A refresh of all reads a source at once whose refresh was cancelled by itself")
    func refreshOfAllAfterACancel() async throws {
        let library = try await OPDSLibrary()
        try await cancelFirstRead(in: library).open()
        await library.environment.refreshAllSources()
        #expect(library.server.requestCount(for: "/opds") == 2)
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A pull on all waits for the read of a cancelled source that a person began before it")
    func pullOnAllDuringTheReadAfterACancel() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        environment.longestPull = .seconds(60)
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let back = RefreshUnderWay { try await library.comeBack() }
        for gate in [gate, otherGate] { await gate.reached() }
        environment.cancelRefresh(of: source)
        try await eventually("The cancelled read does not end") {
            environment.opdsRefreshRecords[source.id]?.cancelledAt != nil
        }
        let refresh = RefreshUnderWay { await environment.refreshForRow(of: source) }
        try await eventually("The source is not read again") { library.server.requestCount(for: "/opds") == 2 }

        let pull = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("The pull asks for nothing") { environment.opdsRefreshesAskedFor.count == 2 }
        otherGate.open()
        try await back.end().get()
        // Long enough for a pull that waits only for the run to end.
        try await Task.sleep(for: .milliseconds(100))
        #expect(refresh.result == nil && pull.result == nil)
        gate.open()
        for refresh in [refresh, pull] { try await refresh.end().get() }
        #expect(library.seriesTitles == ["a", "other"])
        #expect(library.server.requestCount(for: "/opds") == 2)
    }

    @Test("A pull after a cancel does not join the one before it when a source cancelled earlier is deleted meanwhile")
    func pullAfterACancelAndADeletion() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, CatalogServer())
        environment.longestPull = .seconds(60)
        try await cancelFirstRead(in: library).open()
        let source = try await environment.saveSource(
            kind: .opds, name: "Second", baseURL: server.url("/opds"), sourceCredentials: nil
        )
        server.listOPDSSeries(["b"])
        let gate = server.hold("/series/b")
        let otherGate = try await addSourceThatIsHeld(to: environment)
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        for gate in [gate, otherGate] { await gate.reached() }

        try environment.deleteSource(library.source)
        environment.cancelRefresh(of: source)
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        try await eventually("The source is not read again") { server.requestCount(for: "/opds") == 2 }
        for gate in [gate, otherGate] { gate.open() }
        for pull in [first, second] { try await pull.end().get() }
        #expect(library.seriesTitles == ["b", "other"])
        #expect(server.requestCount(for: "/opds") == 2)
    }

    /// Only a task that begins at once can come after the last look of the run at its sources and before its end, so
    /// earlier systems skip this.
    @available(macOS 26, iOS 26, *)
    @Test("A pull just before a refresh of all ends still counts as asking for a cancelled source")
    func pullAsTheRefreshOfAllEnds() async throws {
        let library = try await OPDSLibrary()
        let (environment, source, other) = (library.environment, library.source, CatalogServer())
        library.serveSeries(["a"])
        other.listOPDSSeries(["other"])
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let (gate, otherGate) = (library.server.hold("/series/a"), other.hold("/series/other"))
        let first = RefreshUnderWay { await environment.refreshAllSources() }
        for gate in [gate, otherGate] { await gate.reached() }
        environment.cancelRefresh(of: source)
        try await eventually("The cancelled read does not end") {
            environment.opdsRefreshRecords[source.id]?.cancelledAt != nil
        }
        let pull = AppUITestBox<Task<Void, Never>?>(nil)
        withObservationTracking {
            // The run changes it as the last thing before its end.
            _ = environment.coverRefreshToken
        } onChange: {
            MainActor.assumeIsolated {
                pull.set(Task.immediate { await environment.refreshAllSources() })
            }
        }
        otherGate.open()
        try await first.end().get()
        #expect(environment.opdsRefreshesAskedFor == [source.id])
        gate.open()
        let end = try #require(pull.get())
        try await RefreshUnderWay { await end.value }.end().get()
        #expect(environment.opdsRefreshesAskedFor == [])
        #expect(library.server.requestCount(for: "/opds") == 2)
        // One more would mean that the pull came after the end, and began a run of its own.
        #expect(other.requestCount(for: "/opds") == 1)
    }

    @Test("Without a cancel a second pull or refresh of all waits for the first")
    func pullWithoutACancel() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        environment.longestPull = .seconds(60)
        library.serveSeries(["a"])
        let other = CatalogServer()
        other.listOPDSSeries(["other"])
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let gate = other.hold("/series/other")
        let first = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        await gate.reached()
        try await eventually("The first source is not read") { library.seriesTitles == ["a"] }
        let second = RefreshUnderWay { await environment.refreshCurrentScopeForPull() }
        let third = RefreshUnderWay { await environment.refreshAllSources() }
        // Long enough for one that waits for nothing to end, or to read again.
        try await Task.sleep(for: .milliseconds(100))
        #expect(second.result == nil && third.result == nil)
        gate.open()
        for refresh in [first, second, third] { try await refresh.end().get() }
        #expect(library.server.requestCount(for: "/opds") == 1)
        #expect(other.requestCount(for: "/opds") == 1)
    }

    // MARK: - The read after a cancel

    @Test("When iOS closes the app during the read after a cancelled first read, the next launch reads at once")
    func closedDuringTheNextFirstRead() async throws {
        let library = try await OPDSLibrary()
        let gate = try await cancelFirstRead(in: library)
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("The source is not read") { library.server.requestCount(for: "/opds") == 2 }
        let relaunched = relaunch(library)
        let activation = RefreshUnderWay { await relaunched.handleForegroundActivation() }
        try await eventually("The return does not read the source") { library.server.requestCount(for: "/opds") == 3 }
        gate.open()
        for refresh in [next, activation] { try await refresh.end().get() }
    }

    @Test("When iOS closes the app during the read after a cancelled later read, the usual wait is left, not the day")
    func closedDuringTheNextLaterRead() async throws {
        let library = try await OPDSLibrary()
        let (environment, source) = (library.environment, library.source)
        // So many that the usual wait is more than a minute and less than an hour.
        library.serveSeries((1...50).map { "s\($0)" })
        try await library.refresh()
        let gate = library.server.hold("/series/s50")
        let cancelled = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.cancelRefresh(of: source)
        let result = try await cancelled.end()
        #expect(throws: CancellationError.self) { try result.get() }
        let next = RefreshUnderWay { try await library.refresh() }
        try await eventually("The source is not read") { library.server.requestCount(for: "/opds") == 3 }

        let relaunched = relaunch(library)
        let early = RefreshUnderWay { await relaunched.handleForegroundActivation(now: Date() + 61) }
        try await early.end().get()
        #expect(library.server.requestCount(for: "/opds") == 3)
        let due = RefreshUnderWay { await relaunched.handleForegroundActivation(now: Date() + 3600) }
        try await eventually("The return does not read the source") { library.server.requestCount(for: "/opds") == 4 }
        gate.open()
        for refresh in [next, due] { try await refresh.end().get() }
    }

    @Test("A notice from before a cancelled refresh comes back as it was, and is not said again")
    func earlierNotice() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a", "b"])
        library.server["/series/b"] = .status(500)
        try await library.refresh()
        let notices = environment.refreshNotices(for: .all)
        #expect(notices.count == 1)
        #expect(environment.takeNoticesToAnnounce(of: notices) == notices)

        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        #expect(environment.refreshNotices(for: .all).isEmpty)
        environment.cancelRefresh(of: library.source)
        _ = try await refresh.end()
        gate.open()
        #expect(environment.refreshNotices(for: .all) == notices)
        #expect(environment.takeNoticesToAnnounce(of: notices).isEmpty)
    }

    @Test("When the first read after a move is cancelled, the next one has each book once, with its page", arguments: [
        false, true,
    ])
    func cancelAfterAMove(duringTheSave: Bool) async throws {
        let library = try await MovingLibrary(.toALowerPath)
        let environment = library.environment
        environment.opdsCrawlPatience = .withoutPauses
        // The first series fills a step of the save, so it is stored before "New" is written. The two books of "Beta"
        // can be told apart by their addresses alone.
        let books = (1...201).map { Book($0, "Volume \($0)", series: "Alpha") }
            + [202, 203].map { Book($0, "Volume 1", series: "Beta", position: 1) }
        library.server.serve(books)
        try await library.refresh()
        for (number, page) in [(7, 5), (203, 8)] {
            library.read(try #require(try library.volumesByPath()["/books/\(number)"]), page: page)
        }
        let before = try library.contentsByPath()
        #expect(before.count == 203 && before["/books/203"] == Content(page: 8))

        let server = try await library.moveServer()
        server.serve(books + [Book(204, "Volume 1", series: "New")], below: "/komga")
        let gate = duringTheSave ? try await environment.holdSaves(ofSeries: "New") : server.hold("/komga/opds")
        let first = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        // What the app knows of the move, for the refresh that can finish it.
        func notes() -> [NSDictionary?] {
            ["dev.taiyaku.opdsPendingServerMove.v1", "dev.taiyaku.opdsFormerAddresses.v1"].map {
                library.defaults.dictionary(forKey: $0) as NSDictionary?
            }
        }
        let notesBefore = notes()
        #expect(notesBefore.allSatisfy { $0?[library.source.id] != nil })
        environment.cancelRefresh(of: library.source)
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(notes() == notesBefore)
        gate.open()

        try await library.refresh()
        var expected = Dictionary(uniqueKeysWithValues: before.map { ("/komga\($0.key)", $0.value) })
        expected["/komga/books/204"] = Content()
        #expect(try library.contentsByPath() == expected)
    }

    // MARK: - Helpers

    /// Begins a first read that ends only after its `waits` have, also when it is cancelled, so that what a test does
    /// in between comes before that end for certain. Its series are "a" and "last", and it stores neither. The reads
    /// that follow have batches without a wait. Without a `refresh` it is that of the source alone.
    private func beginFirstReadThatEndsLate(
        in library: OPDSLibrary, by refresh: (@MainActor () async throws -> Void)? = nil
    ) async throws -> (read: RefreshUnderWay, waits: HeldWaits) {
        let (environment, waits) = (library.environment, HeldWaits())
        // The end of the batches waits for this, and a task of its own hears nothing of the cancel.
        environment.firstReadBatchSleep = { duration in _ = await Task { try await waits.sleep(for: duration) }.result }
        library.server.countOPDSSeries(["a", "last"])
        let read = RefreshUnderWay(refresh ?? { try await library.refresh() })
        try await eventually("No batch waits") { !waits.asked.isEmpty }
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
        return (read, waits)
    }

    /// Cancels a first read before it has saved anything. Returns the gate that holds its last series back.
    private func cancelFirstRead(in library: OPDSLibrary) async throws -> CatalogServer.Gate {
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let first = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        library.environment.cancelRefresh(of: library.source)
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        return gate
    }

    /// Adds an OPDS source whose read goes on until the gate opens.
    private func addSourceThatIsHeld(to environment: AppEnvironment) async throws -> CatalogServer.Gate {
        let server = CatalogServer()
        server.listOPDSSeries(["other"])
        _ = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: server.url("/opds"), sourceCredentials: nil
        )
        return server.hold("/series/other")
    }

    /// Runs the open search as Library does when its request changes.
    private func search(in environment: AppEnvironment) async {
        let request = environment.librarySearchRequest
        await environment.librarySearch.run(request, load: {
            [sources = environment.sources, opdsLibraries = environment.opdsLibraries,
             catalog = environment.catalogStore] in
            try LibrarySearchLookup(
                scope: request.scope, sources: sources, libraries: [], opdsLibraries: opdsLibraries, catalog: catalog
            )
        }) { _, _ in nil }
    }

    private func searchResults(in environment: AppEnvironment) -> [String] {
        environment.librarySearch.presentation(for: environment.librarySearchRequest).items.map(\.title).sorted()
    }

    private func relaunch(_ library: OPDSLibrary) -> AppEnvironment {
        AppEnvironment(
            database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
    }

    private func edit(_ library: OPDSLibrary) async throws {
        _ = try await library.environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Renamed", baseURL: library.server.url("/opds"),
            sourceCredentials: nil
        )
    }

    /// Whether the row of the source says "Synced at" and when.
    private func isSynced(_ source: Source, in environment: AppEnvironment) -> Bool {
        if case .synced = environment.sourceResults[source.id] { true } else { false }
    }
}
