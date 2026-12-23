import Foundation
import Testing
@testable import AppUI
import CoreModels

/// When a source that a person adds is read, and when a first read that failed is tried again.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct FirstReadTests {
    // MARK: - The sheet

    @Test("A source is read though the sheet that added it has gone", arguments: NewServer.kinds)
    func sheetHasGone(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let gate = new.server.hold(new.catalog)
        let sheet = RefreshUnderWay {
            try await environment.saveAndRefresh {
                let source = try await new.save(in: environment)
                withUnsafeCurrentTask { $0?.cancel() }
                return source
            }
        }
        try await eventually("The source is not asked for") { new.readCount == 1 }
        // The sheet does not stay open until the catalog is read.
        try await sheet.end().get()
        #expect(library.seriesTitles == [])
        gate.open()
        try await eventually("The source is not read") { library.seriesTitles == ["a"] }
    }

    @Test("A sheet that has gone before the save adds nothing and reads nothing", arguments: NewServer.kinds)
    func sheetHasGoneBeforeTheSave(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        let sheet = RefreshUnderWay {
            withUnsafeCurrentTask { $0?.cancel() }
            try await environment.saveAndRefresh { try await new.save(in: environment) }
        }
        let result = try await sheet.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.sources.map(\.id) == [library.source.id])
        #expect(environment.unfinishedFirstReads == [library.source.id])
        #expect(new.server.requests.isEmpty)
    }

    @Test("Cancelling while a key is asked for adds nothing and reads nothing", arguments: [true, false])
    func cancelledBeforeTheSave(isCancelled: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, CatalogServer())
        server["/api/keys"] = .feed(#"{"secret":"tyk_new"}"#)
        server.listTaiyakuSeries("a")
        let gate = server.hold("/api/keys")
        let sheet = Task {
            try await environment.saveAndRefresh {
                try await environment.saveTaiyakuSourceWithAutoMint(
                    name: "New", baseURL: server.url(""), authMode: .basic, username: "reader", password: "hunter2"
                )
            }
        }
        await gate.reached()
        if isCancelled { sheet.cancel() } else { gate.open() }
        // The server has not answered then, so only the cancellation can end the save.
        let result = try await RefreshUnderWay { _ = try await sheet.value }.end()
        gate.open()
        if isCancelled {
            #expect(throws: (any Error).self) { try result.get() }
            #expect(environment.sources.map(\.id) == [library.source.id])
            #expect(environment.unfinishedFirstReads == [library.source.id])
            #expect(server.requests.map(\.url?.path) == ["/api/keys"])
        } else {
            try await eventually("The source is not read") { library.seriesTitles == ["a"] }
        }
    }

    @Test("The read that follows a save counts as asked for", arguments: [false, true])
    func readIsAskedFor(isEdit: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .opds))
        library.serveSeries(["a"])
        try await library.refresh()
        new.list("b")
        let gate = new.server.hold(new.catalog)
        let source = try await environment.saveAndRefresh {
            try await new.save(in: environment, existingID: isEdit ? library.source.id : nil)
        }
        try await eventually("The source is not asked for") { new.readCount == 1 }
        #expect(environment.opdsRefreshesAskedFor == [source.id])
        #expect(environment.screenAwake.reasons == [.refresh])
        gate.open()
        try await eventually("The source is not read") { library.seriesTitles.contains("b") }
        #expect(environment.opdsRefreshesAskedFor == [])
    }

    @Test("A first read that fails is told", arguments: NewServer.kinds)
    func failureIsTold(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.server[new.catalog] = .status(500)
        let source = try await environment.saveAndRefresh { try await new.save(in: environment) }
        try await eventually("The failure is not told") {
            environment.lastErrorMessage != nil || !environment.refreshNotices(for: .all).isEmpty
        }
        if kind == .opds {
            #expect(environment.refreshNotices(for: .source(sourceID: source.id)).count == 1)
            #expect(environment.lastErrorMessage == nil)
        } else {
            #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        }
    }

    @Test(
        "A first Taiyaku read that an absence cut off is not told, because the return does it again",
        arguments: [
            (beginsWhileAway: false, returnEndsFirst: false, wasEmpty: false), (false, true, false), (true, true, false),
            (false, false, true), (false, true, true),
        ]
    )
    func firstReadLostInAnAbsence(beginsWhileAway: Bool, returnEndsFirst: Bool, wasEmpty: Bool) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.list("c")
        let source = try await new.save(in: environment)
        if wasEmpty {
            new.server[new.catalog] = .feed(#"{"series":[],"unfiled":[]}"#)
            try await environment.refreshSource(source)
            #expect(!environment.unfinishedFirstReads.contains(source.id))
            new.list("c")
        }
        let readsBefore = new.readCount
        new.server.dropRequests(for: new.catalog, count: 1)
        let gate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh {
            if beginsWhileAway { environment.didEnterBackground() }
            return source
        }
        await gate.reached()
        environment.didEnterBackground()
        // The request of the return does not wait for the one from before.
        new.server.hold(new.catalog).open()

        if returnEndsFirst { try await library.comeBack(now: start.addingTimeInterval(30)) }
        gate.open()
        try await eventually("The first read does not end") { !environment.isRefreshing(source) }
        #expect(environment.lastErrorMessage == nil)
        if !returnEndsFirst { try await library.comeBack(now: start.addingTimeInterval(30)) }
        #expect(new.readCount == readsBefore + 2)
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(environment.lastErrorMessage == nil)
    }

    /// When the lost first read ends.
    enum EndOfAFirstRead: CaseIterable {
        case beforeTheReturn, duringTheReadOfTheReturn, afterThatRead
    }

    @Test(
        "A first Taiyaku read that an absence cut off is told once when the read of the return fails too",
        arguments: EndOfAFirstRead.allCases
    )
    func lostFirstReadIsToldAfterTheReturn(end: EndOfAFirstRead) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        if end == .beforeTheReturn {
            gate.open()
            try await first.end().get()
            #expect(environment.lastErrorMessage == nil)
        }

        let returnGate = new.server.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        await returnGate.reached()
        if end == .duringTheReadOfTheReturn {
            gate.open()
            try await first.end().get()
        }
        #expect(environment.lastErrorMessage == nil)
        returnGate.open()
        try await onReturn.end().get()
        if end == .afterThatRead {
            #expect(environment.lastErrorMessage == nil)
            gate.open()
            try await first.end().get()
        }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)

        environment.lastErrorMessage = nil
        environment.didDismissRootAlert()
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(50))
        #expect(new.readCount == 3)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A lost first read is told while the return still reads another source")
    func lostFirstReadDoesNotWaitForOtherSources() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        let otherGate = library.server.hold("/opds")
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        await otherGate.reached()
        try await eventually("The failure is not told") { environment.lastErrorMessage != nil }
        #expect(new.readCount == 2)
        #expect(onReturn.result == nil)
        otherGate.open()
        try await onReturn.end().get()
    }

    @Test(
        "A lost first read is told at once when the return joins an activation and does not do it again",
        arguments: [false, true]
    )
    func lostFirstReadThatNoReturnDoesAgain(endsBeforeTheReturn: Bool) async throws {
        let start = Date()
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let (activation, otherGate) = await activationThatGoesOn(in: library, from: start)
        new.server.dropRequests(for: new.catalog, count: 1)
        let gate = new.server.hold(new.catalog)
        let source = try await environment.saveAndRefresh { try await new.save(in: environment) }
        await gate.reached()
        environment.didEnterBackground()
        if endsBeforeTheReturn {
            gate.open()
            try await eventually("The first read does not end") { !environment.isRefreshing(source) }
            #expect(environment.lastErrorMessage == nil)
        }

        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        gate.open()
        try await eventually("The failure is not told") { environment.lastErrorMessage != nil }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        #expect(activation.result == nil)
        #expect(new.readCount == 1)
        otherGate.open()
        for refresh in [activation, onReturn] { try await refresh.end().get() }
    }

    @Test("The lost first reads of two sources are both told")
    func lostFirstReadsOfTwoSources() async throws {
        let start = Date()
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (activation, otherGate) = await activationThatGoesOn(in: library, from: start)
        for new in [NewServer(kind: .taiyaku), NewServer(kind: .taiyaku)] {
            new.server.dropRequests(for: new.catalog, count: 1)
            let (first, gate) = try await firstReadThatIsLost(in: environment, new)
            gate.open()
            try await first.end().get()
            // Only the return at the end of the test may choose what it reads.
            environment.foregroundGate.open()
        }
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        try await eventually("The failures are not told") { environment.lastErrorMessage != nil }
        #expect(environment.lastErrorMessage?.components(separatedBy: "New: ").count == 3)
        otherGate.open()
        for refresh in [activation, onReturn] { try await refresh.end().get() }
    }

    @Test("A lost first read is not told when its source was edited or deleted since", arguments: [false, true])
    func lostFirstReadOfASourceThatChanged(isDeleted: Bool) async throws {
        let start = Date()
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let (activation, otherGate) = await activationThatGoesOn(in: library, from: start)
        new.server.dropRequests(for: new.catalog, count: 1)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        let source = try #require(environment.sources.first { $0.name == "New" })
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            _ = try await NewServer(kind: .taiyaku).save(in: environment, existingID: source.id)
        }
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        otherGate.open()
        for refresh in [activation, onReturn] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A lost first read is not told while the app is away again, nor before the next return has read the source",
        arguments: [false, true]
    )
    func secondAbsenceAfterALostFirstRead(endsWhileAway: Bool) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        let returnGate = new.server.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        await returnGate.reached()
        environment.didEnterBackground()
        if endsWhileAway {
            returnGate.open()
            try await onReturn.end().get()
            #expect(environment.lastErrorMessage == nil)
        }

        let nextGate = new.server.hold(new.catalog)
        let onNextReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        // The next return waits for the read of the one before, and begins its own when that fails.
        returnGate.open()
        await nextGate.reached()
        #expect(environment.lastErrorMessage == nil)
        nextGate.open()
        for refresh in [onReturn, onNextReturn] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        #expect(new.readCount == 3)
    }

    @Test("A lost first read is not told by a return whose app has left again at once, but by the next one")
    func lostFirstReadAndAShortReturn() async throws {
        let start = Date()
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let (activation, otherGate) = await activationThatGoesOn(in: library, from: start)
        new.server.dropRequests(for: new.catalog, count: 1)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        let shortReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        // Its turn on the main actor is after the call above, and before what that call leaves to other tasks.
        await Task { environment.didEnterBackground() }.value
        otherGate.open()
        try await library.waitsForTheApp()
        #expect(environment.lastErrorMessage == nil)

        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(40))
        }
        for refresh in [activation, shortReturn, onReturn] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        #expect(new.readCount == 1)
    }

    @Test("A first read that is lost as the app comes back is not told before the return has begun its reads")
    func lostFirstReadBeforeTheReturnHasChosen() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.list("c")
        new.server.dropRequests(for: new.catalog, count: 1)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        // A return does this first, and all else in a task of its own.
        environment.foregroundGate.open()
        gate.open()
        try await first.end().get()
        #expect(environment.lastErrorMessage == nil)
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(library.seriesTitles == ["a", "b", "c"])
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A refresh by hand that fails tells of the source, and the lost first read is not told after it")
    func refreshByHandAfterALostFirstRead() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()
        let returnGate = new.server.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        await returnGate.reached()

        new.server.hold(new.catalog).open()
        let source = try #require(environment.sources.first { $0.name == "New" })
        await environment.refresh(scope: .source(sourceID: source.id))
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        environment.lastErrorMessage = nil
        environment.didDismissRootAlert()
        returnGate.open()
        try await onReturn.end().get()
        #expect(environment.lastErrorMessage == nil)
    }

    /// What an alert cannot be shown over.
    enum Modal: CaseIterable {
        case sheet, connectSheet, reader
    }

    @Test(
        "A lost first read is not told while a sheet or the reader is open, and only if nobody edits the source there",
        arguments: Modal.allCases, [false, true]
    )
    func lostFirstReadUnderAModal(modal: Modal, isEdited: Bool) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        let sheetID = UUID()
        switch modal {
        case .sheet: environment.registerChildModal(sheetID)
        case .connectSheet: environment.didPresentConnectSheet()
        case .reader: environment.didPresentReaderSession()
        }
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(new.readCount == 2)
        #expect(environment.lastErrorMessage == nil)
        // An alert that was never on the screen does not have to go away first.
        environment.lastErrorMessage = "The server is offline."
        environment.lastErrorMessage = nil
        #expect(!environment.isAwaitingRootAlertDismiss)

        if isEdited {
            let source = try #require(environment.sources.first { $0.name == "New" })
            _ = try await NewServer(kind: .taiyaku).save(in: environment, existingID: source.id)
        }
        switch modal {
        case .sheet: environment.unregisterChildModal(sheetID)
        case .connectSheet: environment.didDismissConnectSheet()
        case .reader: environment.didDismissReaderSession()
        }
        #expect((environment.lastErrorMessage?.hasPrefix("New: ") == true) == !isEdited)
    }

    @Test("A lost first read is told by itself once another alert has gone")
    func lostFirstReadBesideAnotherAlert() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        environment.rootAlertDismissDelay = .zero
        new.server.dropRequests(for: new.catalog, count: 100)
        let (first, gate) = try await firstReadThatIsLost(in: environment, new)
        gate.open()
        try await first.end().get()

        environment.presentRootAlert(title: "Some Files Were Not Imported", message: "Not imported:")
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(new.readCount == 2)
        #expect(environment.lastErrorMessage == "Not imported:")
        #expect(environment.rootAlertTitle == "Some Files Were Not Imported")

        // The button of the alert and its binding both do this, one after the other.
        for _ in 1...2 { environment.lastErrorMessage = nil }
        try await eventually("The failure is not told") { environment.lastErrorMessage != nil }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        #expect(environment.rootAlertTitle == "Something Went Wrong")
        #expect(environment.canPresentRootAlert)
    }

    /// Adds a Taiyaku source and pulls to refresh it. The app leaves while the server holds the answer back.
    private func firstReadThatIsLost(
        in environment: AppEnvironment, _ new: NewServer
    ) async throws -> (first: RefreshUnderWay, gate: CatalogServer.Gate) {
        let source = try await new.save(in: environment)
        let gate = new.server.hold(new.catalog)
        let first = RefreshUnderWay { await environment.refresh(scope: .source(sourceID: source.id)) }
        await gate.reached()
        environment.didEnterBackground()
        return (first, gate)
    }

    /// Begins an activation that goes on until the gate opens, because the OPDS source is being read.
    private func activationThatGoesOn(
        in library: OPDSLibrary, from date: Date
    ) async -> (activation: RefreshUnderWay, gate: CatalogServer.Gate) {
        library.serveSeries(["a"])
        let gate = library.server.hold("/opds")
        let activation = RefreshUnderWay { [environment = library.environment] in
            await environment.handleForegroundActivation(now: date)
        }
        await gate.reached()
        return (activation, gate)
    }

    @Test("A Taiyaku read that fails is told when no absence explains that, or no return does it again", arguments: [
        (hasLeft: false, wasReadBefore: false, answer: CatalogServer.Answer.failure(.networkConnectionLost)),
        (hasLeft: true, wasReadBefore: false, answer: .status(401)),
        (hasLeft: true, wasReadBefore: true, answer: .failure(.networkConnectionLost)),
    ])
    func taiyakuFailureIsTold(hasLeft: Bool, wasReadBefore: Bool, answer: CatalogServer.Answer) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.list("a")
        let source = try await new.save(in: environment)
        if wasReadBefore { try await environment.refreshSource(source) }
        new.server[new.catalog] = answer
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { await environment.refreshSourceReportingError(source) }
        await gate.reached()
        if hasLeft { environment.didEnterBackground() }
        gate.open()
        try await refresh.end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
    }

    // MARK: - The next return

    @Test("A return within the minute reads a source whose first read is not done, and no other", arguments: NewServer.kinds)
    func returnWithinTheMinute(kind: SourceKind) async throws {
        let start = Date()
        let (library, taiyaku) = try await libraryThatWasRead(at: start)
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("c")
        _ = try await new.save(in: environment)
        for seconds in [30.0, 40] {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(seconds))
            #expect(library.seriesTitles == ["a", "b", "c"])
            #expect(new.readCount == 1)
            #expect(library.server.requests.count == 2)
            #expect(taiyaku.requestCount(for: "/api/library/series") == 1)
        }
    }

    // After an absence a Taiyaku source is read again, which has a test of its own.
    @Test(
        "A return within the minute leaves a first read under way alone, and a pull reads the other sources at once",
        arguments: [(SourceKind.opds, false), (.opds, true), (.taiyaku, false)]
    )
    func returnDuringAFirstRead(kind: SourceKind, hasLeft: Bool) async throws {
        let start = Date()
        let (library, taiyaku) = try await libraryThatWasRead(at: start)
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("c")
        let gate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh { try await new.save(in: environment) }
        await gate.reached()

        if hasLeft { environment.didEnterBackground() }
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(new.readCount == 1)

        let pull = try await pullThatReadsTheOthers(in: library, taiyaku)
        #expect(pull.result == nil)
        gate.open()
        try await pull.end().get()
        #expect(library.seriesTitles == ["a", "a2", "b2", "c"])
    }

    @Test(
        "A pull reads the other sources at once while a return waits for a new one that gives no answer",
        arguments: NewServer.kinds
    )
    func pullWhileANewSourceGivesNoAnswer(kind: SourceKind) async throws {
        let start = Date()
        let (library, taiyaku) = try await libraryThatWasRead(at: start)
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.server.dropRequests(for: new.catalog, count: 100)
        let gate = new.server.hold(new.catalog)
        _ = try await new.save(in: environment)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(30))
        }
        await gate.reached()

        let pull = try await pullThatReadsTheOthers(in: library, taiyaku)
        #expect(onReturn.result == nil)
        #expect(pull.result == nil)
        gate.open()
        for refresh in [onReturn, pull] { try await refresh.end().get() }
        // The pull shares the read that the return began.
        #expect(new.readCount == new.requestsWithoutAnswer)
    }

    @Test("After an absence the first read of a Taiyaku source is done again, though the one before has not ended")
    func absenceDuringATaiyakuFirstRead() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server[new.catalog] = .status(500)
        let firstGate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh { try await new.save(in: environment) }
        await firstGate.reached()

        new.list("c")
        let secondGate = new.server.hold(new.catalog)
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        try await eventually("The source is not read again") { new.readCount == 2 }

        // The app has not left since the second read began, and that goes on when the first one ends.
        for (seconds, firstHasEnded) in [(35.0, false), (40, true)] {
            if firstHasEnded {
                firstGate.open()
                try await eventually("The first read does not end") { environment.lastErrorMessage != nil }
            }
            let onNextReturn = RefreshUnderWay {
                await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(seconds))
            }
            try await onNextReturn.end().get()
            #expect(new.readCount == 2)
        }
        secondGate.open()
        try await onReturn.end().get()
        #expect(library.seriesTitles == ["a", "b", "c"])
    }

    @Test("An automatic refresh of all leaves out a source that is being read", arguments: NewServer.kinds)
    func automaticRefreshDuringAFirstRead(kind: SourceKind) async throws {
        let start = Date()
        let (library, taiyaku) = try await libraryThatWasRead(at: start, pages: 30)
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("c")
        let gate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh { try await new.save(in: environment) }
        try await eventually("The new source is not asked for") { new.readCount == 1 }

        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(120))
        }
        try await onReturn.end().get()
        #expect(new.readCount == 1)

        // The OPDS source that was read is not due, so only the pull reads it.
        #expect(library.server.requestCount(for: "/opds") == 1)
        let pull = try await pullThatReadsTheOthers(in: library, taiyaku)
        gate.open()
        try await pull.end().get()
        // Of a Taiyaku source, only the reads of a refresh of several are shared.
        #expect(new.readCount == (kind == .opds ? 1 : 2))
        #expect(library.seriesTitles == ["a", "a2", "b2", "c"])
    }

    @Test("A Taiyaku read that begins while the app is away is done again on the return")
    func taiyakuReadThatBeginsWhileAway() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.list("c")
        let firstGate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh {
            let source = try await new.save(in: environment)
            environment.didEnterBackground()
            return source
        }
        try await eventually("The source is not asked for") { new.readCount == 1 }

        let secondGate = new.server.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        try await eventually("The source is not read again") { new.readCount == 2 }
        firstGate.open()
        secondGate.open()
        try await onReturn.end().get()
        #expect(library.seriesTitles == ["a", "b", "c"])
    }

    @Test("A Taiyaku read from before an edit does not count for the read after it", arguments: [false, true])
    func editDuringATaiyakuRead(oldReadEndsFirst: Bool) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let environment = library.environment
        let (old, new) = (NewServer(kind: .taiyaku), NewServer(kind: .taiyaku))
        let source = try await old.save(in: environment)
        let oldGate = old.server.hold(old.catalog)
        let oldRead = RefreshUnderWay { try await environment.refreshSource(source) }
        await oldGate.reached()

        let edited = try await new.save(in: environment, existingID: source.id)
        new.server[new.catalog] = .status(500)
        let newGate = new.server.hold(new.catalog)
        let newRead = RefreshUnderWay { await environment.refreshSourceReportingError(edited) }
        await newGate.reached()
        if oldReadEndsFirst {
            oldGate.open()
            _ = try await oldRead.end()
        } else {
            newGate.open()
            try await newRead.end().get()
        }

        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        try await onReturn.end().get()
        // The return leaves a read under way alone, and does one that failed again.
        #expect(new.readCount == (oldReadEndsFirst ? 1 : 2))
        oldGate.open()
        newGate.open()
        _ = try await oldRead.end()
        try await newRead.end().get()
    }

    @Test("A first read from before an absence is done again when the read that followed it has ended")
    func laterTaiyakuReadEndsFirst() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.server[new.catalog] = .status(500)
        let firstGate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh { try await new.save(in: environment) }
        await firstGate.reached()

        let secondGate = new.server.hold(new.catalog)
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        try await eventually("The source is not read again") { new.readCount == 2 }
        secondGate.open()
        try await onReturn.end().get()

        let onNextReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(35))
        }
        try await onNextReturn.end().get()
        #expect(new.readCount == 3)
        firstGate.open()
    }

    @Test("A new source whose server is down is asked for once per return", arguments: NewServer.kinds)
    func serverIsDown(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        library.serveSeries(["a"])
        new.server.dropRequests(for: new.catalog, count: 100)
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        _ = try await new.save(in: environment)
        // The third one is outside the minute, and the last one is within that of the refresh that follows it.
        for (returns, seconds) in [30.0, 59, 120, 150].enumerated() {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(seconds))
            #expect(new.readCount == (returns + 1) * new.requestsWithoutAnswer, "\(seconds)")
        }
    }

    @Test("A new source that was read and could not be saved is not read again at every return")
    func readButNotSaved() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        taiyaku.listTaiyakuSeries("b")
        let start = Date()
        await environment.refreshOnForegroundIfNeeded(now: start)
        #expect(library.seriesTitles == ["b"])

        library.serveSeries(["a"])
        try await library.failSaves(true)
        let before = library.server.requests.count
        // It waits four seconds for each of its two feeds.
        for (seconds, requests) in [(10.0, 2), (15, 2), (20, 4)] {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(seconds))
            #expect(library.server.requests.count == before + requests, "\(seconds)")
            #expect(environment.unfinishedFirstReads == [library.source.id])
        }
    }

    @Test(
        "A return that does an interrupted refresh again asks a new source that failed no second time",
        arguments: NewServer.kinds
    )
    func interruptedRefreshBesideANewSource(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, other, new) = (library.environment, CatalogServer(), NewServer(kind: kind))
        library.serveSeries(["a"])
        other["/opds"] = .feed(CatalogServer.volumes(["b"]))
        new.server[new.catalog] = .status(500)
        try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        _ = try await new.save(in: environment)
        // These wait for the app, and keep the activation under way.
        let waiting = kind == .opds ? [other, new.server] : [other]
        let gates = waiting.map { server in
            server.dropRequests(for: "/opds", count: 1)
            return server.hold("/opds")
        }
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let start = Date()
        let activation = RefreshUnderWay { await environment.handleForegroundActivation(now: start) }
        for gate in gates { await gate.reached() }
        try await eventually("The new source is not asked for") { new.readCount == 1 }

        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        for gate in gates { gate.open() }
        try await library.waitsForTheApp(requests: waiting.count)

        try await library.failSaves(false)
        try await library.comeBack(now: start.addingTimeInterval(3600))
        try await activation.end().get()
        // The interrupted refresh was done again, and only that one.
        #expect(library.seriesTitles.contains("a"))
        #expect(new.readCount == 2)
        #expect(environment.unfinishedFirstReads.count == 1)
    }

    /// A library whose OPDS source with the series "a" and Taiyaku source with the series "b" were read then.
    ///
    /// Before the app reads the OPDS source again by itself, it waits four seconds for its root and each page of "a".
    private func libraryThatWasRead(
        at date: Date, pages: Int = 1
    ) async throws -> (library: OPDSLibrary, taiyaku: CatalogServer) {
        let library = try await OPDSLibrary()
        let taiyaku = try await library.addTaiyakuSource().server
        library.serveSeries(["a"])
        for page in 1...pages {
            let next = page < pages ? "/series/a?page=\(page + 1)" : nil
            library.server[page == 1 ? "/series/a" : "/series/a?page=\(page)"] =
                .feed(CatalogServer.volumes(["a-\(page)"], next: next))
        }
        taiyaku.listTaiyakuSeries("b")
        await library.environment.refreshOnForegroundIfNeeded(now: date)
        #expect(library.seriesTitles == ["a", "b"])
        return (library, taiyaku)
    }

    /// Changes both sources of that library, asks for a refresh of all, and returns once both have been read.
    private func pullThatReadsTheOthers(
        in library: OPDSLibrary, _ taiyaku: CatalogServer
    ) async throws -> RefreshUnderWay {
        library.serveSeries(["a", "a2"])
        taiyaku.listTaiyakuSeries("b2")
        let pull = RefreshUnderWay { await library.environment.refreshAllSources() }
        try await eventually("The other sources wait for the new one") {
            library.seriesTitles == ["a", "a2", "b2"]
        }
        return pull
    }

    // MARK: - What the screens show

    @Test(
        "A source is being read from the return of its save until the read ends",
        arguments: NewServer.kinds, [false, true]
    )
    func savedSourceIsBeingRead(kind: SourceKind, fails: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        if fails { new.server[new.catalog] = .status(500) }
        let gate = new.server.hold(new.catalog)
        let source = try await environment.saveAndRefresh { try await new.save(in: environment) }
        #expect(environment.isRefreshing(source))
        await gate.reached()
        #expect(environment.isRefreshing(source))
        #expect(!environment.isRefreshing(library.source))
        gate.open()
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
        #expect(library.seriesTitles == (fails ? [] : ["a"]))
    }

    @Test("A source is no longer being read when its refresh ends before it asks for anything")
    func refreshThatEndsEarly() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let source = Source(id: "gone", kind: .opds, name: "Gone", baseURL: CatalogServer().url("/opds"))
        try await environment.saveAndRefresh { source }
        #expect(environment.isRefreshing(source))
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
    }

    @Test("Each source of a refresh of all is being read until its own read ends", arguments: [false, true])
    func sourcesOfARefreshOfAll(isAutomatic: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (taiyakuSource, taiyaku) = try await library.addTaiyakuSource()
        library.serveSeries(["a"])
        taiyaku.listTaiyakuSeries("b")
        let gate = library.server.hold("/opds")
        let taiyakuGate = taiyaku.hold("/api/library/series")
        let refresh = RefreshUnderWay {
            if isAutomatic {
                await environment.refreshOnForegroundIfNeeded()
            } else {
                await environment.refreshAllSources()
            }
        }
        await gate.reached()
        await taiyakuGate.reached()
        #expect(environment.isRefreshing(library.source))
        #expect(environment.isRefreshing(taiyakuSource))

        taiyakuGate.open()
        try await eventually("The source is still being read") { !environment.isRefreshing(taiyakuSource) }
        #expect(environment.isRefreshing(library.source))
        gate.open()
        try await refresh.end().get()
        #expect(!environment.isRefreshing(library.source))
    }

    @Test(
        "A source with two reads under way is being read until both end, and the screens change only then",
        arguments: [false, true]
    )
    func overlappingReads(laterEndsFirst: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        let catalog = "/api/library/series"
        taiyaku.listTaiyakuSeries("a")
        let changes = AppUITestBox(0)
        func observe() {
            withObservationTracking {
                _ = environment.isRefreshing(source)
            } onChange: {
                changes.set(changes.get() + 1)
            }
        }
        func read(_ count: Int) async throws -> (gate: CatalogServer.Gate, refresh: RefreshUnderWay) {
            let gate = taiyaku.hold(catalog)
            let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
            try await eventually("The source is not asked for") { taiyaku.requestCount(for: catalog) == count }
            return (gate, refresh)
        }

        observe()
        var reads = [try await read(1)]
        #expect(changes.get() == 1)
        observe()
        reads.append(try await read(2))
        if laterEndsFirst { reads.reverse() }
        reads[0].gate.open()
        _ = try await reads[0].refresh.end()
        #expect(environment.isRefreshing(source))
        #expect(changes.get() == 1)
        reads[1].gate.open()
        _ = try await reads[1].refresh.end()
        #expect(!environment.isRefreshing(source))
        #expect(changes.get() == 2)
    }

    @Test(
        "A source that is deleted or edited while it is read is no longer being read",
        arguments: NewServer.kinds, [false, true]
    )
    func changeDuringARead(kind: SourceKind, isEdit: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (old, new) = (NewServer(kind: kind), NewServer(kind: kind))
        let gate = old.server.hold(old.catalog)
        let source = try await environment.saveAndRefresh { try await old.save(in: environment) }
        await gate.reached()
        if isEdit {
            _ = try await new.save(in: environment, existingID: source.id)
        } else {
            try environment.deleteSource(source)
        }
        #expect(!environment.isRefreshing(source))
        gate.open()
        try await eventually("The refresh does not end") { !environment.isRefreshing }
        #expect(!environment.isRefreshing(source))
    }

    @Test(
        "A source that is edited while it is read is being read until the read after the edit ends",
        arguments: NewServer.kinds
    )
    func readAfterAnEdit(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, old, new) = (library.environment, NewServer(kind: kind), NewServer(kind: kind))
        let source = try await old.save(in: environment)
        let oldGate = old.server.hold(old.catalog)
        let oldRead = RefreshUnderWay { try await environment.refreshSource(source) }
        await oldGate.reached()

        new.list("a")
        let newGate = new.server.hold(new.catalog)
        try await environment.saveAndRefresh { try await new.save(in: environment, existingID: source.id) }
        #expect(environment.isRefreshing(source))
        oldGate.open()
        _ = try await oldRead.end()
        await newGate.reached()
        #expect(environment.isRefreshing(source))
        newGate.open()
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A source whose refresh waits for the app is being read")
    func refreshThatWaitsForTheApp() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/opds", count: 1)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        environment.didEnterBackground()
        gate.open()
        try await library.waitsForTheApp()
        #expect(environment.isRefreshing(library.source))

        try await library.comeBack()
        try await refresh.end().get()
        #expect(!environment.isRefreshing(library.source))
        #expect(library.seriesTitles == ["a"])
    }

    @Test("A source is being read while its catalog is read again for a mark that the server refused")
    func readAfterARefusedMark() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("a")
        // Of a volume in a series, only that series is read again.
        taiyaku["/api/library/series"] = .feed(#"""
        {"series":[],"unfiled":[{"id":1,"slug":"a","title":"a","aligned":false,"pages":1,"opens":"raw","unread":true,
         "editions":[{"key":"raw","label":"Raw","pages":1,"members":1,"missing":0}]}]}
        """#)
        try await environment.refreshSource(source)
        let volumeID = try #require(environment.series.first?.standaloneVolumeID)
        let volume = try #require(try environment.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))

        taiyaku["/api/library/marks"] = .status(400)
        let gate = taiyaku.hold("/api/library/series")
        environment.markVolume(volume, completed: true)
        try await eventually("The catalog is not read") { taiyaku.requestCount(for: "/api/library/series") == 2 }
        #expect(environment.isRefreshing(source))
        gate.open()
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
    }

    @Test("The series of a source are there when the screens hear that its read has ended", arguments: NewServer.kinds)
    func seriesAtTheEndOfARead(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        // The other source is read until the end of the test, so that only this one leaves the sources being read.
        let otherGate = library.server.hold("/opds")
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        await otherGate.reached()
        await gate.reached()

        let titles = AppUITestBox<[String]?>(nil)
        withObservationTracking {
            _ = environment.isRefreshing(source)
        } onChange: {
            // As the screens do, which draw themselves again at the next turn of the main actor.
            Task { @MainActor in titles.set(library.seriesTitles) }
        }
        gate.open()
        try await eventually("The source is still being read") { titles.get() != nil }
        #expect(!environment.isRefreshing(source))
        #expect(titles.get() == ["a"])
        otherGate.open()
        _ = try await refresh.end()
    }

    @Test("A source of a refresh of all is no longer being read when the screens hear of its series")
    func endOfAReadInARefreshOfAll() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let isBeingRead = AppUITestBox<Bool?>(nil)
        withObservationTracking {
            _ = environment.series
        } onChange: {
            Task { @MainActor in isBeingRead.set(environment.isRefreshing(library.source)) }
        }
        await environment.refreshAllSources()
        try await eventually("The series are not there") { isBeingRead.get() != nil }
        #expect(library.seriesTitles == ["a"])
        #expect(isBeingRead.get() == false)
    }

    @Test("The read after an edit takes away what came of an earlier refresh or connection test", arguments: NewServer.kinds)
    func earlierResultAfterAnEdit(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        environment.noteResult(.synced(.now), of: library.source)
        let otherResult = environment.sourceResults
        environment.noteResult(.message("Connection failed: The server gave no answer."), of: source)
        try await environment.saveAndRefresh { try await new.save(in: environment, existingID: source.id) }
        #expect(environment.sourceResults == otherResult)
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
        #expect(library.seriesTitles == ["a"])
        #expect(environment.sourceResults == otherResult)
    }

    @Test("A refresh of all that fails takes away what came of an earlier refresh", arguments: NewServer.kinds)
    func earlierResultAfterAFailure(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let new = NewServer(kind: kind)
        new.server[new.catalog] = .status(500)
        let source = try await new.save(in: environment)
        environment.noteResult(.synced(.now), of: source)
        #expect(environment.sourceResults[source.id] != nil)
        await environment.refreshAllSources()
        #expect(new.readCount > 0)
        #expect(environment.sourceResults[source.id] == nil)
    }

    @Test("The result of a connection test is left out when a read or an edit overtook the test", arguments: NewServer.kinds)
    func overtakenConnectionTest(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        let connected = SourceResult.message("Connected")
        func result(after happening: () async throws -> Void) async throws -> SourceResult? {
            environment.noteResult(nil, of: source)
            let mark = environment.connectionTestMark(of: source)
            try await happening()
            environment.noteResult(connected, of: source, testedSince: mark)
            return environment.sourceResults[source.id]
        }

        #expect(try await result {} == connected)
        #expect(try await result { try await environment.refreshSource(source) } == nil)

        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        // Also a test that began during the read.
        #expect(try await result {} == nil)
        gate.open()
        _ = try await refresh.end()
        #expect(try await result {} == connected)

        #expect(try await result { _ = try await new.save(in: environment, existingID: source.id) } == nil)
        #expect(try await result { try environment.deleteSource(source) } == nil)
    }

    @Test("What came of a refresh is left out while a later read is under way", arguments: NewServer.kinds)
    func resultWhileALaterReadIsUnderWay(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        environment.noteResult(.message("Sync failed: The server gave no answer."), of: source)
        #expect(environment.sourceResults[source.id] == nil)
        gate.open()
        _ = try await refresh.end()
        let synced = SourceResult.synced(.now)
        environment.noteResult(synced, of: source)
        #expect(environment.sourceResults[source.id] == synced)
    }

    @Test("An edited or deleted source loses what came of an earlier refresh or connection test", arguments: [false, true])
    func resultOfAChangedSource(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .opds))
        let source = try await new.save(in: environment)
        environment.noteResult(.synced(.now), of: library.source)
        let otherResult = environment.sourceResults
        environment.noteResult(.synced(.now), of: source)
        #expect(environment.sourceResults.count == 2)
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            _ = try await new.save(in: environment, existingID: source.id)
        }
        #expect(environment.sourceResults == otherResult)
    }

    @Test("A read with no result to take away does not tell the screens of one", arguments: NewServer.kinds)
    func readWithoutAResult(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        let changes = AppUITestBox(0)
        withObservationTracking {
            _ = environment.sourceResults
        } onChange: {
            changes.set(changes.get() + 1)
        }
        try await environment.refreshSource(source)
        #expect(changes.get() == 0)
        // As the row does after a refresh with a problem.
        environment.noteResult(nil, of: source)
        #expect(changes.get() == 0)
    }

    @Test("The sources being read are those of the scope, in the order of the sources")
    func sourcesBeingReadInAScope() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let taiyaku = try await library.addTaiyakuSource().server
        for name in ["Stump", "Kavita", "Calibre"] {
            try await environment.saveSource(
                kind: .opds, name: name, baseURL: library.server.url("/opds"), sourceCredentials: nil
            )
        }
        let sources = environment.sources
        #expect(sources.map(\.name) == ["Taiyaku", "Calibre", "Kavita", "Komga", "Stump"])
        #expect(environment.sourcesBeingRead(in: .all) == [])

        let gates = [library.server.hold("/opds"), taiyaku.hold("/api/library/series")]
        let beingRead = sources.filter { $0.name != "Kavita" }
        // They do not begin in the order of the sources.
        let reads = beingRead.reversed().map { source in
            RefreshUnderWay { try await environment.refreshSource(source) }
        }
        try await eventually("Not every source is being read") { beingRead.allSatisfy(environment.isRefreshing) }
        #expect(environment.sourcesBeingRead(in: .all) == beingRead)
        let expected: [(scope: LibraryScope, beingRead: [Source])] = [
            (.taiyakuLibrary(sourceID: sources[0].id, libraryID: "1"), [sources[0]]),
            (.opdsLibrary(sourceID: sources[1].id, libraryID: "1"), [sources[1]]),
            (.source(sourceID: sources[2].id), []),
            (.source(sourceID: sources[3].id), [sources[3]]),
        ]
        for (scope, beingRead) in expected {
            #expect(environment.sourcesBeingRead(in: scope) == beingRead)
        }

        for gate in gates { gate.open() }
        for read in reads { _ = try await read.end() }
        #expect(environment.sourcesBeingRead(in: .all) == [])
    }

    // MARK: - The marker

    @Test("A source has the marker until a read of it is saved, a partial one too", arguments: [false, true])
    func markerOfAnOPDSSource(isPartial: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        #expect(environment.unfinishedFirstReads == [library.source.id])

        library.server["/opds"] = .status(500)
        await environment.refreshSourceReportingError(library.source)
        #expect(environment.unfinishedFirstReads == [library.source.id])

        library.serveSeries(["a", "b"])
        if isPartial { library.server["/series/b"] = .status(500) }
        try await library.refresh()
        #expect(environment.refreshNotices(for: .all).count == (isPartial ? 1 : 0))
        #expect(environment.unfinishedFirstReads == [])
    }

    @Test("A Taiyaku source has the marker until a read of it is saved")
    func markerOfATaiyakuSource() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        #expect(environment.unfinishedFirstReads == [library.source.id, source.id])

        await environment.refreshSourceReportingError(source)
        #expect(environment.unfinishedFirstReads == [library.source.id, source.id])

        taiyaku.listTaiyakuSeries("a")
        try await environment.refreshSource(source)
        #expect(environment.unfinishedFirstReads == [library.source.id])
    }

    @Test("A local source has no marker")
    func markerOfALocalSource() async throws {
        let library = try await OPDSLibrary()
        _ = try await library.environment.saveSource(
            kind: .local, name: "On this device", baseURL: nil, sourceCredentials: nil
        )
        #expect(library.environment.unfinishedFirstReads == [library.source.id])
    }

    @Test("The marker goes with its source, also when that is deleted while it is read", arguments: [false, true])
    func markerOfADeletedSource(isBeingRead: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let refresh = isBeingRead ? RefreshUnderWay { try await library.refresh() } : nil
        if isBeingRead { await gate.reached() }
        try environment.deleteSource(library.source)
        gate.open()
        _ = try await refresh?.end()
        #expect(environment.unfinishedFirstReads == [])
        #expect(relaunch(library).unfinishedFirstReads == [])
    }

    @Test("The marker is there after a new launch, until the source is read")
    func markerAfterALaunch() async throws {
        let library = try await OPDSLibrary()
        let environment = relaunch(library)
        #expect(environment.unfinishedFirstReads == [library.source.id])

        library.serveSeries(["a"])
        try await environment.refreshSource(library.source)
        #expect(environment.unfinishedFirstReads == [])
        #expect(relaunch(library).unfinishedFirstReads == [])
    }

    @Test("A source that has nothing stored gets the marker when it is read")
    func markerOfASourceWithoutSeries() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let server = CatalogServer()
        // An earlier version of the app stored sources without a marker.
        let source = Source(id: "earlier", kind: .opds, name: "Earlier", baseURL: server.url("/opds"))
        try environment.catalogStore.upsertSources([source])
        environment.reloadFromStore()
        #expect(environment.unfinishedFirstReads == [library.source.id])

        await environment.refreshSourceReportingError(source)
        #expect(environment.unfinishedFirstReads == [library.source.id, source.id])
    }

    @Test("A source that has series does not get the marker back, not even with EPUBs alone", arguments: [false, true])
    func markerOfASourceWithSeries(hasOnlyEPUBs: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        if hasOnlyEPUBs {
            library.server["/series/a"] = .feed(CatalogServer.feed(volumes: [CatalogServer.epub("a-1")]))
        }
        try await library.refresh()
        #expect(library.seriesTitles == ["a"])

        library.server["/opds"] = .status(500)
        await environment.refreshSourceReportingError(library.source)
        #expect(environment.unfinishedFirstReads == [])
    }

    @Test("An edit leaves the marker as it is, also while the source is read", arguments: [false, true], [false, true])
    func markerOfAnEditedSource(wasRead: Bool, isBeingRead: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        if wasRead { try await library.refresh() }
        let gate = library.server.hold("/series/a")
        let refresh = isBeingRead ? RefreshUnderWay { try await library.refresh() } : nil
        if isBeingRead { await gate.reached() }
        _ = try await NewServer(kind: .opds).save(in: environment, existingID: library.source.id)
        gate.open()
        _ = try await refresh?.end()
        #expect(environment.unfinishedFirstReads == (wasRead ? [] : [library.source.id]))
    }

    @Test("A Taiyaku read that saved its catalog before an edit leaves the marker to the read after it")
    func markerOfATaiyakuSourceThatIsEdited() async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuSeries("a")
        // The read asks for this once the catalog is saved.
        let gate = taiyaku.hold("/api/me")
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        #expect(try environment.catalogStore.hasSeries(sourceID: source.id))

        _ = try await new.save(in: environment, existingID: source.id)
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.unfinishedFirstReads == [library.source.id, source.id])

        new.list("b")
        try await environment.refreshSource(source)
        #expect(environment.unfinishedFirstReads == [library.source.id])
    }

    private func relaunch(_ library: OPDSLibrary) -> AppEnvironment {
        AppEnvironment(
            database: library.environment.database, userDefaults: library.defaults, urlSession: CatalogServer.session()
        )
    }
}

/// The stub server of a source that a test adds.
@MainActor
private struct NewServer {
    nonisolated static let kinds: [SourceKind] = [.opds, .taiyaku]

    let kind: SourceKind
    let server = CatalogServer()

    /// The path without which nothing of the catalog can be read.
    var catalog: String { kind == .opds ? "/opds" : "/api/library/series" }

    /// How often the catalog was asked for.
    var readCount: Int { server.requestCount(for: catalog) }

    /// How often one read asks for the catalog when it gets no answer.
    var requestsWithoutAnswer: Int { kind == .opds ? 3 : 1 }

    /// Answers with a catalog of one series.
    func list(_ title: String) {
        if kind == .opds {
            server.listOPDSSeries([title])
        } else {
            server.listTaiyakuSeries(title)
        }
    }

    func save(in environment: AppEnvironment, existingID: String? = nil) async throws -> Source {
        try await environment.saveSource(
            existingID: existingID, kind: kind, name: "New", baseURL: server.url(kind == .opds ? "/opds" : ""),
            sourceCredentials: nil
        )
    }
}
