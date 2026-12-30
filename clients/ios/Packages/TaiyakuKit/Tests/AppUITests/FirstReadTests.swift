import Foundation
import GRDB
import Testing
@testable import AppUI
import CoreModels
import OPDSClient
import Storage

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

    // MARK: - A source that was read before and is lost in an absence

    /// What a person refreshes by pulling.
    enum Pull: CaseIterable {
        case all, source
    }

    @Test(
        "A pull that loses a Taiyaku source in an absence is not told when the return reads the source",
        arguments: Pull.allCases, [false, true]
    )
    func pullLosesASourceThatTheReturnReads(pull: Pull, endsBeforeTheReturn: Bool) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(pull, from: start)
        let (environment, new) = (lost.library.environment, lost.new)
        if endsBeforeTheReturn {
            lost.gate.open()
            try await lost.refresh.end().get()
            #expect(environment.lastErrorMessage == nil)
        }
        new.list("c2")
        new.server.hold(new.catalog).open()
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        lost.gate.open()
        for refresh in [lost.refresh, onReturn] { try await refresh.end().get() }
        #expect(new.readCount == 3)
        #expect(lost.library.seriesTitles == ["a", "b", "c2"])
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A pull that loses a Taiyaku source in an absence is told once when the read of the return fails too",
        arguments: Pull.allCases
    )
    func pullLosesASourceThatTheReturnFailsToRead(pull: Pull) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(pull, from: start)
        let (library, environment, new) = (lost.library, lost.library.environment, lost.new)
        lost.gate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == nil)

        new.server.dropRequests(for: new.catalog, count: 100)
        let returnGate = new.server.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        await returnGate.reached()
        #expect(environment.lastErrorMessage == nil)
        returnGate.open()
        try await onReturn.end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)

        closeAlert(in: environment)
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(130))
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A pull that loses a Taiyaku source in a short absence is told once on the return, which does not read it",
        arguments: Pull.allCases, [false, true]
    )
    func pullLosesASourceWithinTheMinute(pull: Pull, endsBeforeTheReturn: Bool) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(pull, from: start)
        let (library, environment) = (lost.library, lost.library.environment)
        if endsBeforeTheReturn {
            lost.gate.open()
            try await lost.refresh.end().get()
        }
        #expect(environment.lastErrorMessage == nil)
        try await library.comeBack(now: start.addingTimeInterval(30))
        if !endsBeforeTheReturn {
            #expect(environment.lastErrorMessage == nil)
            lost.gate.open()
            try await lost.refresh.end().get()
        }
        #expect(lost.new.readCount == 2)
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)

        closeAlert(in: environment)
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(40))
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A lost read is not told when a later read of the source was saved first", arguments: Pull.allCases)
    func laterReadWasSavedFirst(pull: Pull) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(pull, from: start)
        let (library, environment, new) = (lost.library, lost.library.environment, lost.new)
        new.list("c2")
        new.server.hold(new.catalog).open()
        switch pull {
        case .all:
            // After the minute the return would wait for the lost read.
            try await library.comeBack(now: start.addingTimeInterval(30))
            await environment.refresh(scope: .source(sourceID: lost.source.id))
        case .source:
            try await library.comeBack(now: start.addingTimeInterval(120))
        }
        #expect(library.seriesTitles == ["a", "b", "c2"])
        #expect(lost.refresh.result == nil)

        lost.gate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == nil)
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(130))
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("Two refreshes that lose a source in one absence are told as one", arguments: Pull.allCases)
    func twoRefreshesLostInOneAbsence(firstToEnd: Pull) async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let environment = library.environment
        let new = NewServer(kind: .taiyaku)
        let source = try await new.saveAndRead(in: environment)
        new.server.dropRequests(for: new.catalog, count: 2)
        var refreshes: [(refresh: RefreshUnderWay, gate: CatalogServer.Gate)] = []
        for pull in [firstToEnd, firstToEnd == .all ? .source : .all] {
            let gate = new.server.hold(new.catalog)
            refreshes.append((begin(pull, of: source, in: environment), gate))
            await gate.reached()
        }
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(30))
        for (refresh, gate) in refreshes {
            #expect(environment.lastErrorMessage == nil)
            gate.open()
            try await refresh.end().get()
        }
        #expect(environment.lastErrorMessage?.components(separatedBy: "New: ").count == 2)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A source that a refresh of all lost is told while that goes on, and not again at its end")
    func lostSourceOfARefreshThatGoesOn() async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.all, from: start, end: .afterTheOtherSource)
        let (library, environment) = (lost.library, lost.library.environment)
        lost.gate.open()
        try await eventually("The read does not end") { !environment.isRefreshing(lost.source) }
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        #expect(lost.refresh.result == nil)

        closeAlert(in: environment)
        lost.otherGate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == nil)
    }

    /// What has become of the message of a lost source when the rest of its refresh ends.
    enum LostSourceMessage: CaseIterable {
        case heldBack, inTheAlert, closed
    }

    @Test(
        "A refresh of all tells what else failed beside a source that it lost, and each of them once",
        arguments: LostSourceMessage.allCases
    )
    func lostSourceBesideAnotherFailure(message: LostSourceMessage) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.all, from: start, end: .afterTheOtherSourceFails)
        let (library, environment) = (lost.library, lost.library.environment)
        lost.gate.open()
        try await eventually("The read does not end") { !environment.isRefreshing(lost.source) }
        if message != .heldBack {
            try await library.comeBack(now: start.addingTimeInterval(30))
            #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        }
        if message == .closed { closeAlert(in: environment) }
        let first = environment.lastErrorMessage
        lost.otherGate.open()
        try await lost.refresh.end().get()
        switch message {
        case .heldBack:
            #expect(environment.lastErrorMessage == nil)
            try await library.comeBack(now: start.addingTimeInterval(30))
        case .inTheAlert:
            #expect(environment.lastErrorMessage == first)
            closeAlert(in: environment)
        case .closed:
            break
        }
        let told = try #require(environment.lastErrorMessage)
        #expect(told.contains("Taiyaku: "))
        #expect(told.contains("New: ") == (message == .heldBack))
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A source that was edited or deleted after a refresh of all had failed to read it is not told",
        arguments: [false, true], [nil, CatalogServer.Answer.status(401)]
    )
    func lostSourceThatChangedDuringTheRefresh(isDeleted: Bool, answer: CatalogServer.Answer?) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.all, from: start, answer: answer, end: .afterTheOtherSource)
        let (library, environment) = (lost.library, lost.library.environment)
        lost.gate.open()
        try await eventually("The read does not end") { !environment.isRefreshing(lost.source) }
        if isDeleted {
            try environment.deleteSource(lost.source)
        } else {
            _ = try await NewServer(kind: .taiyaku).save(in: environment, existingID: lost.source.id)
        }
        try await library.comeBack(now: start.addingTimeInterval(30))
        lost.otherGate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == nil)
    }

    /// How the return reads a source that a refresh of all has failed to read.
    enum ReadOfTheReturn: CaseIterable {
        case goesWell, goesWellBesideAnotherFailure, fails
    }

    @Test(
        "A source that refused a refresh of all is told at its end, unless the return has read it",
        arguments: ReadOfTheReturn.allCases
    )
    func refusedSourceThatTheReturnReads(read: ReadOfTheReturn) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(
            .all, from: start, answer: .status(401),
            end: read == .goesWellBesideAnotherFailure ? .afterTheOtherSourceFails : .afterTheOtherSource
        )
        let (library, environment, new) = (lost.library, lost.library.environment, lost.new)
        lost.gate.open()
        try await eventually("The read does not end") { !environment.isRefreshing(lost.source) }
        if read != .fails { new.list("c2") }
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        try await eventually("The return does not read the source") {
            new.readCount == 3 && !environment.isRefreshing(lost.source)
        }
        #expect(library.seriesTitles == ["a", "b", read == .fails ? "c" : "c2"])
        #expect(lost.refresh.result == nil)
        #expect(environment.lastErrorMessage == nil)

        lost.otherGate.open()
        for refresh in [lost.refresh, onReturn] { try await refresh.end().get() }
        switch read {
        case .goesWell:
            #expect(environment.lastErrorMessage == nil)
        case .goesWellBesideAnotherFailure:
            #expect(environment.lastErrorMessage?.hasPrefix("Taiyaku: ") == true)
            #expect(environment.lastErrorMessage?.contains("New: ") == false)
        case .fails:
            #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        }
    }

    @Test("A read that is refused is not told when a later read of the source was saved first", arguments: Pull.allCases)
    func laterReadWasSavedBeforeARefusal(pull: Pull) async throws {
        let library = try await libraryThatWasRead(at: Date()).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        new.server[new.catalog] = .status(401)
        let gate = new.server.hold(new.catalog)
        let refused = begin(pull, of: source, in: environment)
        await gate.reached()

        new.list("c2")
        new.server.hold(new.catalog).open()
        try await environment.refreshSource(source)
        #expect(library.seriesTitles == ["a", "b", "c2"])
        #expect(refused.result == nil)
        gate.open()
        try await refused.end().get()
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A person who joins an automatic refresh of all that lost a source is told of it once")
    func pullThatJoinsARefreshThatLostASource() async throws {
        let start = Date()
        let lost = try await pullThatIsLost(nil, from: start, end: .afterTheOtherSource)
        let environment = lost.library.environment
        lost.gate.open()
        try await eventually("The read does not end") { !environment.isRefreshing(lost.source) }
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(130))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        await Task.yield()
        // Nobody had asked for the refresh.
        #expect(environment.lastErrorMessage == nil)

        let pull = begin(.all, of: lost.source, in: environment)
        await Task.yield()
        lost.otherGate.open()
        for refresh in [lost.refresh, onReturn, pull] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage?.contains("New: ") == true)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A lost source that fails again on the return, in a refresh that a person joins, is told only for a new reason",
        arguments: [
            (second: CatalogServer.Answer.failure(.timedOut), otherFails: false, toldAtTheEnd: String?.none),
            (.failure(.timedOut), true, "Taiyaku: "),
            (.status(401), false, "New: "),
        ]
    )
    func lostSourceThatFailsAgain(
        second: CatalogServer.Answer, otherFails: Bool, toldAtTheEnd: String?
    ) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.source, from: start)
        let (library, environment, new) = (lost.library, lost.library.environment, lost.new)
        lost.gate.open()
        try await lost.refresh.end().get()

        new.server[new.catalog] = second
        if otherFails { lost.other[new.catalog] = .status(500) }
        let returnGate = new.server.hold(new.catalog)
        let otherGate = lost.other.hold(new.catalog)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        await returnGate.reached()
        await otherGate.reached()
        // The end of its read would take away the sign that the pull has joined.
        try await eventually("The OPDS source is not read") { !environment.isRefreshing(library.source) }
        let pull = begin(.all, of: lost.source, in: environment)
        try await eventually("The pull does not join the refresh") {
            environment.opdsRefreshesAskedFor.contains(library.source.id)
        }
        returnGate.open()
        try await eventually("The failure is not told") { environment.lastErrorMessage != nil }
        let first = try #require(environment.lastErrorMessage)
        #expect(first.hasPrefix("New: "))
        #expect(pull.result == nil)

        closeAlert(in: environment)
        otherGate.open()
        for refresh in [onReturn, pull] { try await refresh.end().get() }
        #expect(new.readCount == 3)
        #expect(environment.lastErrorMessage != first)
        if let toldAtTheEnd {
            #expect(environment.lastErrorMessage?.hasPrefix(toldAtTheEnd) == true)
            #expect(environment.lastErrorMessage?.contains("\n") == false)
        } else {
            #expect(environment.lastErrorMessage == nil)
        }
    }

    @Test("A refresh of all that fails for the same reason as the one before is told as well")
    func sameFailureOfALaterRefresh() async throws {
        let library = try await libraryThatWasRead(at: Date()).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        new.server[new.catalog] = .failure(.timedOut)
        for _ in 1...2 {
            try await begin(.all, of: source, in: environment).end().get()
            #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
            closeAlert(in: environment)
        }
    }

    @Test("A lost source that was read while its alert was open is not told again beside another failure")
    func lostSourceReadBehindItsAlert() async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.source, from: start)
        let (library, environment) = (lost.library, lost.library.environment)
        lost.gate.open()
        try await lost.refresh.end().get()
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)

        lost.new.list("c2")
        environment.didEnterBackground()
        try await library.comeBack(now: start.addingTimeInterval(120))
        #expect(library.seriesTitles == ["a", "b", "c2"])
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)

        lost.other["/api/library/series"] = .status(500)
        let other = try #require(environment.sources.first { $0.name == "Taiyaku" })
        try await begin(.source, of: other, in: environment).end().get()
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage?.hasPrefix("Taiyaku: ") == true)
        #expect(environment.lastErrorMessage?.contains("New: ") == false)
    }

    // MARK: - A failure while an alert is open

    /// What happens to a source while its failure waits for an alert to close.
    enum ChangeOfAFailedSource: CaseIterable {
        case none, read, edit, deletion
    }

    @Test(
        "A failure waits until an open alert is closed, and is then told once, unless its source was read or changed",
        arguments: ChangeOfAFailedSource.allCases
    )
    func failureBehindAnAlert(change: ChangeOfAFailedSource) async throws {
        let library = try await libraryThatWasRead(at: Date()).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        environment.rootAlertDismissDelay = .zero
        let source = try await new.saveAndRead(in: environment)
        environment.presentRootAlert(title: "Some Files Were Not Imported", message: "Not imported:")
        new.server[new.catalog] = .status(401)
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage == "Not imported:")
        #expect(environment.rootAlertTitle == "Some Files Were Not Imported")

        switch change {
        case .none:
            break
        case .read:
            new.list("c2")
            try await environment.refreshSource(source)
        case .edit:
            _ = try await NewServer(kind: .taiyaku).save(in: environment, existingID: source.id)
        case .deletion:
            try environment.deleteSource(source)
        }
        #expect(environment.lastErrorMessage == "Not imported:")
        if change == .none {
            // The button of the alert and its binding both do this, one after the other.
            for _ in 1...2 { environment.lastErrorMessage = nil }
            #expect(environment.lastErrorMessage == nil)
            try await eventually("The failure is not told") { environment.lastErrorMessage != nil }
            #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
            #expect(environment.rootAlertTitle == "Something Went Wrong")
        }
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("The failures that wait for an alert to close share the next one, each source with its last")
    func failuresThatShareAnAlert() async throws {
        let (library, taiyaku) = try await libraryThatWasRead(at: Date())
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        let other = try #require(environment.sources.first { $0.name == "Taiyaku" })
        environment.lastErrorMessage = "The server is offline."
        for status in [401, 500] {
            new.server[new.catalog] = .status(status)
            try await begin(.source, of: source, in: environment).end().get()
        }
        taiyaku["/api/library/series"] = .status(500)
        try await begin(.source, of: other, in: environment).end().get()
        #expect(environment.lastErrorMessage == "The server is offline.")

        closeAlert(in: environment)
        let lines = try #require(environment.lastErrorMessage).components(separatedBy: "\n")
        #expect(lines.count == 2)
        #expect(lines.first?.hasPrefix("New: ") == true)
        #expect(lines.first?.contains("500") == true)
        #expect(lines.last?.hasPrefix("Taiyaku: ") == true)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A failure that waits is not replaced by the lost connection of an earlier read")
    func earlierLostReadBesideAFailureThatWaits() async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.source, from: start)
        let (library, environment, new) = (lost.library, lost.library.environment, lost.new)
        try await library.comeBack(now: start.addingTimeInterval(30))
        environment.lastErrorMessage = "The server is offline."
        new.server[new.catalog] = .status(500)
        new.server.hold(new.catalog).open()
        try await begin(.source, of: lost.source, in: environment).end().get()
        lost.gate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == "The server is offline.")
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage?.contains("500") == true)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A failure waits while a sheet is open, also when an alert is closed meanwhile", arguments: [false, true])
    func failureUnderASheet(hasAlert: Bool) async throws {
        let library = try await libraryThatWasRead(at: Date()).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        if hasAlert { environment.lastErrorMessage = "The server is offline." }
        let sheetID = UUID()
        environment.registerChildModal(sheetID)
        new.server[new.catalog] = .status(401)
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage == (hasAlert ? "The server is offline." : nil))
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
        environment.unregisterChildModal(sheetID)
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test(
        "A failure in an absence that began under an alert is told after both, whichever ends first",
        arguments: [false, true]
    )
    func failureInAnAbsenceUnderAnAlert(isClosedBeforeTheReturn: Bool) async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.source, from: start, answer: .status(401))
        let (library, environment) = (lost.library, lost.library.environment)
        environment.lastErrorMessage = "The server is offline."
        lost.gate.open()
        try await lost.refresh.end().get()
        #expect(environment.lastErrorMessage == "The server is offline.")
        if isClosedBeforeTheReturn {
            closeAlert(in: environment)
            #expect(environment.lastErrorMessage == nil)
        }
        try await library.comeBack(now: start.addingTimeInterval(30))
        if !isClosedBeforeTheReturn {
            #expect(environment.lastErrorMessage == "The server is offline.")
            closeAlert(in: environment)
        }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("A failure that was on the screen does not come again when another message takes its place")
    func failureWhoseAlertIsReplaced() async throws {
        let start = Date()
        let lost = try await pullThatIsLost(.source, from: start)
        let (library, environment) = (lost.library, lost.library.environment)
        lost.gate.open()
        try await lost.refresh.end().get()
        try await library.comeBack(now: start.addingTimeInterval(30))
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        environment.lastErrorMessage = "The server is offline."
        closeAlert(in: environment)
        #expect(environment.lastErrorMessage == nil)
    }

    // MARK: - A failure after a return

    @Test("The first source is told when it fails, also after a return that had nothing to read", arguments: [false, true])
    func firstSourceAfterAReturn(hadASource: Bool) async throws {
        let environment = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            userDefaults: InMemoryUserDefaults(suiteName: "taiyaku.test.\(UUID().uuidString)"),
            urlSession: CatalogServer.session()
        )
        if hadASource {
            let earlier = try await NewServer(kind: .taiyaku).saveAndRead(in: environment)
            try environment.deleteSource(earlier)
        }
        #expect(environment.sources.isEmpty)
        environment.didEnterBackground()
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation() }
        try await onReturn.end().get()

        let new = NewServer(kind: .taiyaku)
        new.server[new.catalog] = .status(401)
        let source = try await environment.saveAndRefresh { try await new.save(in: environment) }
        try await eventually("The read does not end") { new.readCount == 1 && !environment.isRefreshing(source) }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        closeAlert(in: environment)
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
    }

    /// What the app does with a return.
    enum KindOfReturn: CaseIterable {
        case withinTheMinute, afterTheMinute
        /// The activation before it is still under way.
        case besideAnActivation, besideAnActivationWithinTheMinute
        case besideARefreshOfAll
        /// The activation before it is still sending progress, and left out its refresh because the app had left again.
        case besideAnActivationWithoutRefresh
    }

    @Test("A refusal after a return is told at once, whatever the return does", arguments: KindOfReturn.allCases)
    func refusalAfterAReturn(kind: KindOfReturn) async throws {
        let start = Date()
        let (library, taiyaku) = try await libraryThatWasRead(at: start)
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        var underWay: [RefreshUnderWay] = []
        var otherGate: CatalogServer.Gate?
        var seconds = 30.0
        switch kind {
        case .withinTheMinute, .besideAnActivationWithoutRefresh:
            break
        case .afterTheMinute:
            seconds = 120
        case .besideAnActivation, .besideAnActivationWithinTheMinute:
            let (activation, gate) = await activationThatGoesOn(in: library, from: start.addingTimeInterval(120))
            (underWay, otherGate) = ([activation], gate)
            seconds = kind == .besideAnActivation ? 240 : 130
        case .besideARefreshOfAll:
            let gate = library.server.hold("/opds")
            underWay = [begin(.all, of: source, in: environment)]
            await gate.reached()
            otherGate = gate
            seconds = 120
        }
        // A read that ends well during the pull below would leave out its refusal.
        func readsEnd(count: Int) async throws {
            try await eventually("The source is not read") {
                new.readCount == count && !environment.isRefreshing(source)
            }
        }
        if otherGate != nil { try await readsEnd(count: 2) }
        environment.didEnterBackground()
        if kind == .besideAnActivationWithoutRefresh {
            // Not of the source that is pulled below, because its read would wait for this.
            let other = try #require(environment.sources.first { $0.name == "Taiyaku" })
            try environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "\(other.id):work:w1", editionKey: "raw", pageIndex: 1, totalPages: 10),
                needsSync: true
            )
            let progressGate = taiyaku.hold("/api/works/w1")
            otherGate = progressGate
            underWay = [RefreshUnderWay {
                await environment.handleForegroundActivation(now: start.addingTimeInterval(20))
            }]
            // Its turn on the main actor is after the call above, and before what that call leaves to other tasks.
            await Task { environment.didEnterBackground() }.value
            await progressGate.reached()
            try await eventually("The refresh is not left out") {
                environment.activeForegroundActivation?.skippedRefresh == true
            }
        }
        underWay.append(RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(seconds))
        })
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        let readCount = switch kind {
        case .withinTheMinute, .besideAnActivationWithoutRefresh: 1
        case .afterTheMinute, .besideAnActivationWithinTheMinute: 2
        case .besideAnActivation, .besideARefreshOfAll: 3
        }
        try await readsEnd(count: readCount)

        new.server[new.catalog] = .status(401)
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        if otherGate != nil { #expect(underWay.last?.result == nil) }
        otherGate?.open()
        for refresh in underWay { try await refresh.end().get() }
    }

    @Test("A refusal is told after a return that joins a refresh of the interrupted sources alone")
    func refusalAfterAReturnThatJoinsAnInterruptedRefresh() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        library.serveSeries(["a", "a2"])
        let firstGate = library.server.hold("/opds")
        let earlierReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(120))
        }
        await firstGate.reached()
        // The save below holds up every other one.
        try await eventually("The Taiyaku sources are not read") {
            environment.readsUnderWay.map(\.source) == [library.source]
        }
        let saveGate = CatalogServer.Gate()
        try await library.failSaves(true, after: saveGate)
        firstGate.open()
        await saveGate.reached()
        environment.didEnterBackground()

        // A return does this first, and all else in a task of its own. Before that has its turn, the earlier return finds
        // that the save has failed, and reads the source again.
        environment.foregroundGate.open()
        let secondGate = library.server.hold("/opds")
        saveGate.open()
        await secondGate.reached()
        try await library.failSaves(false)
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(240))
        }
        new.server[new.catalog] = .status(401)
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
        // Those of the add, of the earlier return and of the pull. The return itself reads none.
        #expect(new.readCount == 3)
        #expect(onReturn.result == nil)
        secondGate.open()
        for refresh in [earlierReturn, onReturn] { try await refresh.end().get() }
        #expect(library.seriesTitles == ["a", "a2", "b", "c"])
        #expect(new.readCount == 3)
    }

    @Test("A lost source that a return reads is not told, though a refresh of the interrupted sources is under way")
    func lostSourceBesideAnInterruptedRefreshOfAnEarlierReturn() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        let saveGate = CatalogServer.Gate()
        try await library.failSaves(true, after: saveGate)
        let interrupted = RefreshUnderWay { try await library.refresh() }
        await saveGate.reached()
        environment.didEnterBackground()
        saveGate.open()
        _ = try await interrupted.end()
        try await library.failSaves(false)

        // Within the minute, so that this reads the interrupted source alone.
        environment.foregroundGate.open()
        let gate = library.server.hold("/opds")
        let earlierReturn = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: start.addingTimeInterval(30))
        }
        await gate.reached()
        new.server.dropRequests(for: new.catalog, count: 1)
        let lostGate = new.server.hold(new.catalog)
        let pull = begin(.source, of: source, in: environment)
        await lostGate.reached()
        environment.didEnterBackground()
        lostGate.open()
        try await pull.end().get()
        #expect(environment.lastErrorMessage == nil)
        #expect(new.readCount == 2)

        new.list("c2")
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(240))
        }
        try await eventually("The source is not read") { new.readCount == 3 && !environment.isRefreshing(source) }
        #expect(environment.lastErrorMessage == nil)
        #expect(earlierReturn.result == nil)
        gate.open()
        for refresh in [earlierReturn, onReturn] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage == nil)
        #expect(library.seriesTitles.contains("c2"))
    }

    // MARK: - More about a source that is lost

    @Test("Two reads of a source that fail alike are told once, and a later one again")
    func twoReadsThatFailAlike() async throws {
        let library = try await libraryThatWasRead(at: Date()).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        new.server[new.catalog] = .status(401)
        var reads: [(refresh: RefreshUnderWay, gate: CatalogServer.Gate)] = []
        for _ in 1...2 {
            let gate = new.server.hold(new.catalog)
            reads.append((begin(.source, of: source, in: environment), gate))
            await gate.reached()
        }
        for (index, read) in reads.enumerated() {
            read.gate.open()
            try await read.refresh.end().get()
            #expect((environment.lastErrorMessage?.hasPrefix("New: ") == true) == (index == 0))
            closeAlert(in: environment)
            #expect(environment.lastErrorMessage == nil)
        }
        try await begin(.source, of: source, in: environment).end().get()
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
    }

    @Test("A source that is lost in a refresh of all that began while the app was away is told after the return")
    func lostSourceOfARefreshThatBeganWhileAway() async throws {
        let start = Date()
        let library = try await libraryThatWasRead(at: start).library
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        environment.didEnterBackground()
        new.server.dropRequests(for: new.catalog, count: 100)
        let gate = new.server.hold(new.catalog)
        let refresh = begin(.all, of: source, in: environment)
        await gate.reached()
        let onReturn = RefreshUnderWay {
            await environment.handleForegroundActivation(now: start.addingTimeInterval(120))
        }
        try await eventually("The return is not noted") { environment.foregroundGate.isOpen }
        gate.open()
        for refresh in [refresh, onReturn] { try await refresh.end().get() }
        #expect(environment.lastErrorMessage?.hasPrefix("New: ") == true)
    }

    /// What a refresh of all still waits for when it has lost the source.
    private enum EndOfLostPull {
        case atOnce, afterTheOtherSource, afterTheOtherSourceFails
    }

    private struct LostPull {
        let library: OPDSLibrary
        let new: NewServer
        let source: Source
        let refresh: RefreshUnderWay
        /// Holds back the end of the lost read.
        let gate: CatalogServer.Gate
        /// Holds back the answer of the other Taiyaku source, if the refresh waits for that.
        let otherGate: CatalogServer.Gate
        /// The server of that source.
        let other: CatalogServer
    }

    /// Refreshes a Taiyaku source that was read before, and leaves the app while the server holds its answer back. The
    /// request gets none, or the answer given here. Without a pull it is the refresh of all that an activation begins two
    /// minutes after the date.
    private func pullThatIsLost(
        _ pull: Pull?, from date: Date, answer: CatalogServer.Answer? = nil, end: EndOfLostPull = .atOnce
    ) async throws -> LostPull {
        let (library, taiyaku) = try await libraryThatWasRead(at: date)
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        if let answer {
            new.server[new.catalog] = answer
        } else {
            new.server.dropRequests(for: new.catalog, count: 1)
        }
        let gate = new.server.hold(new.catalog)
        let otherGate = taiyaku.hold("/api/library/series")
        if end == .atOnce { otherGate.open() }
        if end == .afterTheOtherSourceFails { taiyaku["/api/library/series"] = .status(500) }
        let refresh = if let pull {
            begin(pull, of: source, in: environment)
        } else {
            RefreshUnderWay { await environment.refreshOnForegroundIfNeeded(now: date.addingTimeInterval(120)) }
        }
        await gate.reached()
        if end != .atOnce { await otherGate.reached() }
        // The read of an OPDS source would wait for the return, and with it the end of a refresh of all.
        try await eventually("The OPDS source is not read") { !environment.isRefreshing(library.source) }
        environment.didEnterBackground()
        return LostPull(
            library: library, new: new, source: source, refresh: refresh, gate: gate, otherGate: otherGate,
            other: taiyaku
        )
    }

    private func begin(_ pull: Pull, of source: Source, in environment: AppEnvironment) -> RefreshUnderWay {
        RefreshUnderWay {
            await environment.refresh(scope: pull == .all ? .all : .source(sourceID: source.id))
        }
    }

    private func closeAlert(in environment: AppEnvironment) {
        environment.lastErrorMessage = nil
        environment.didDismissRootAlert()
    }

    @Test("A Taiyaku read that fails is told at once, or after an absence when the return has not read it either", arguments: [
        (hasLeft: false, wasReadBefore: false, answer: CatalogServer.Answer.failure(.networkConnectionLost)),
        (hasLeft: true, wasReadBefore: false, answer: .status(401)),
        (hasLeft: true, wasReadBefore: true, answer: .status(401)),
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
        if hasLeft {
            #expect(environment.lastErrorMessage == nil)
            try await library.comeBack(now: Date().addingTimeInterval(30))
            #expect(new.readCount == 2)
        }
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
        taiyaku.listTaiyakuBook("a")
        try await environment.refreshSource(source)
        let volumeID = try #require(environment.series.first?.standaloneVolumeID)
        let volume = try #require(try environment.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))
        let synced = try #require(syncDate(of: source, in: environment))

        taiyaku["/api/library/marks"] = .status(400)
        let gate = taiyaku.hold("/api/library/series")
        environment.markVolume(volume, completed: true)
        try await eventually("The catalog is not read") { taiyaku.requestCount(for: "/api/library/series") == 2 }
        #expect(environment.isRefreshing(source))
        gate.open()
        try await eventually("The source is still being read") { !environment.isRefreshing(source) }
        #expect(try #require(syncDate(of: source, in: environment)) > synced)
    }

    @Test("A read that is refused is not told when the catalog was read well for a mark first", arguments: [false, true])
    func markBeforeARefusal(readOfTheMarkFails: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuBook("a")
        try await environment.refreshSource(source)
        let volumeID = try #require(environment.series.first?.standaloneVolumeID)
        let volume = try #require(try environment.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))

        taiyaku["/api/library/series"] = .status(401)
        let gate = taiyaku.hold("/api/library/series")
        let refused = begin(.source, of: source, in: environment)
        await gate.reached()
        if !readOfTheMarkFails { taiyaku.listTaiyakuBook("b") }
        let gateOfTheMark = taiyaku.hold("/api/library/series")
        taiyaku["/api/library/marks"] = .status(400)
        environment.markVolume(volume, completed: true)
        await gateOfTheMark.reached()
        // That of the mark.
        environment.lastErrorMessage = nil
        let version = environment.dataVersion
        gateOfTheMark.open()
        try await eventually("The read for the mark does not end") { environment.dataVersion != version }
        #expect(library.seriesTitles == [readOfTheMarkFails ? "a" : "b"])
        gate.open()
        try await refused.end().get()
        #expect((environment.lastErrorMessage?.hasPrefix("Taiyaku: ") == true) == readOfTheMarkFails)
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

    @Test("The row of a source says that its refresh failed, but not after a later read was saved", arguments: [
        (answer: CatalogServer.Answer.status(401), laterReadIsSaved: false),
        (.status(401), true),
        (.failure(.timedOut), true),
    ])
    func refreshOfARowThatFails(answer: CatalogServer.Answer, laterReadIsSaved: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        let source = try await new.saveAndRead(in: environment)
        new.server[new.catalog] = answer
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { await environment.refreshForRow(of: source) }
        await gate.reached()
        if laterReadIsSaved {
            new.list("c2")
            new.server.hold(new.catalog).open()
            try await environment.refreshSource(source)
            #expect(library.seriesTitles == ["c2"])
        }
        gate.open()
        try await refresh.end().get()
        let result = environment.sourceResults[source.id]
        if laterReadIsSaved {
            #expect(result == nil)
        } else {
            guard case .message(let message) = result else {
                Issue.record("The row does not say that the refresh failed")
                return
            }
            #expect(message.hasPrefix("Sync failed: "))
        }
        #expect(environment.lastErrorMessage == nil)
    }

    @Test("The row of a source says when its refresh went well, and leaves a failure to the notice", arguments: [false, true])
    func refreshOfARow(fails: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .opds))
        new.list("a")
        if fails { new.server[new.catalog] = .status(500) }
        let source = try await new.save(in: environment)
        await environment.refreshForRow(of: source)
        #expect((environment.sourceResults[source.id] == nil) == fails)
        #expect((environment.refreshProblem(of: source) == nil) == !fails)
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

    @Test("The row of a source says when it was last refreshed well, whoever began that", arguments: NewServer.kinds)
    func timeOfTheLastSync(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        library.serveSeries(["a"])
        new.list("b")
        let source = try await new.save(in: environment)
        #expect(environment.rowResult(of: source) == nil)

        let start = Date.now
        try await library.comeBack()
        let first = try #require(syncDate(of: source, in: environment))
        #expect(first >= start && first <= .now)

        await environment.refreshForRow(of: source)
        let second = try #require(syncDate(of: source, in: environment))
        #expect(second > first)

        try await library.comeBack(now: .now + 3600)
        let third = try #require(syncDate(of: source, in: environment))
        #expect(third > second)
        // The refresh began an hour from now by its own clock, so this is the time at which it ended.
        #expect(third <= .now)
    }

    @Test("The row of a source says the same time of the last refresh after a new launch", arguments: NewServer.kinds)
    func timeOfTheLastSyncAfterALaunch(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        let source = try await new.save(in: environment)
        await environment.refreshForRow(of: source)
        let shown = try #require(environment.sourceResults[source.id])
        #expect(relaunch(library).rowResult(of: source) == shown)
    }

    @Test("A failed refresh leaves the time of the last good one in the row", arguments: NewServer.kinds)
    func timeOfTheLastSyncAfterAFailure(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        library.serveSeries(["a"])
        new.list("b")
        let source = try await new.save(in: environment)
        try await library.comeBack()
        let synced = try #require(environment.rowResult(of: source))
        let readCount = new.readCount
        new.server[new.catalog] = .status(500)
        try await library.comeBack(now: .now + 3600)
        #expect(new.readCount > readCount)
        #expect(environment.rowResult(of: source) == synced)
    }

    @Test("An edited or deleted source loses the time of its last sync", arguments: NewServer.kinds, [false, true])
    func timeOfTheLastSyncOfAChangedSource(kind: SourceKind, isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        let source = try await new.saveAndRead(in: environment)
        #expect(environment.rowResult(of: source) != nil)
        if isDeleted {
            try environment.deleteSource(source)
        } else {
            _ = try await new.save(in: environment, existingID: source.id)
        }
        #expect(environment.rowResult(of: source) == nil)
        #expect(relaunch(library).rowResult(of: source) == nil)
    }

    @Test("A Taiyaku read that saved its catalog before an edit or a deletion leaves no time", arguments: [false, true])
    func timeOfAnOvertakenRead(isDeleted: Bool) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .taiyaku))
        new.list("a")
        let source = try await new.save(in: environment)
        // The read asks for this once the catalog is saved.
        let gate = new.server.hold("/api/me")
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        #expect(try environment.catalogStore.hasSeries(sourceID: source.id))

        if isDeleted {
            try environment.deleteSource(source)
        } else {
            _ = try await new.save(in: environment, existingID: source.id)
        }
        gate.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.rowResult(of: source) == nil)
        #expect(relaunch(library).rowResult(of: source) == nil)
    }

    @Test("A read for a mark that the server refused leaves no time when the source is edited meanwhile")
    func timeOfAnOvertakenReadForAMark() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        taiyaku.listTaiyakuBook("a")
        try await environment.refreshSource(source)
        let volumeID = try #require(environment.series.first?.standaloneVolumeID)
        let volume = try #require(try environment.catalogStore.fetchVolume(id: volumeID, includeEPUB: true))

        taiyaku["/api/library/marks"] = .status(400)
        let gate = taiyaku.hold("/api/me")
        environment.markVolume(volume, completed: true)
        await gate.reached()
        // Only the name, because with another address or account it would also be another session.
        _ = try await environment.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Renamed", baseURL: taiyaku.url(""), sourceCredentials: nil
        )
        gate.open()
        await environment.directionCoordinator.waitForInFlightSync(sourceID: source.id)
        // Nothing tells of the end of a read that was overtaken. It needs a few turns of the main actor after the sync.
        for _ in 0..<100 { await Task.yield() }
        #expect(environment.rowResult(of: source) == nil)
        #expect(relaunch(library).rowResult(of: source) == nil)
    }

    @Test("Stored times of the last sync that cannot be read are none")
    func unreadableTimesOfTheLastSync() async throws {
        let library = try await OPDSLibrary()
        let new = NewServer(kind: .taiyaku)
        let source = try await new.saveAndRead(in: library.environment)
        for unreadable in ["today", [source.id: "today"]] as [Any] {
            library.defaults.set(unreadable, forKey: AppEnvironment.taiyakuSyncDatesDefaultsKey)
            let environment = relaunch(library)
            #expect(environment.rowResult(of: source) == nil)
            try await environment.refreshSource(source)
            #expect(syncDate(of: source, in: environment) != nil)
        }
    }

    @Test("A stored time of the last sync that cannot be read leaves those of the other sources")
    func unreadableTimeOfAnotherSource() async throws {
        let library = try await OPDSLibrary()
        let source = try await NewServer(kind: .taiyaku).saveAndRead(in: library.environment)
        let synced = try #require(syncDate(of: source, in: library.environment))
        library.defaults.set([source.id: synced, "other": "today"], forKey: AppEnvironment.taiyakuSyncDatesDefaultsKey)
        #expect(syncDate(of: source, in: relaunch(library)) == synced)
    }

    private func syncDate(of source: Source, in environment: AppEnvironment) -> Date? {
        if case .synced(let date, _) = environment.rowResult(of: source) { date } else { nil }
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
            (.taiyakuGroup(sourceID: sources[0].id, groupID: "1"), [sources[0]]),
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

    // MARK: - The line of a source that is being read

    @Test("A source has a line for as long as it is read", arguments: NewServer.kinds)
    func aReadHasALine(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.list("a")
        if kind == .opds { new.server.countOPDSSeries(["a", "b"]) }
        let source = try await new.save(in: environment)
        #expect(environment.readsUnderWay.isEmpty)
        let gate = new.server.hold(new.catalog)
        let seriesGates = ["/series/a", "/series/b"].map(new.server.hold)
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        #expect(environment.readsUnderWay.map(\.source) == [source])
        let progress = try #require(environment.readsUnderWay.first?.progress)
        #expect(progress === environment.readProgress(of: source))
        #expect(progress.id == source.id)
        #expect(progress.text(sourceName: "New") == (kind == .opds ? "New: reading the catalog" : "New: reading the library"))

        gate.open()
        if kind == .opds {
            try await eventually("The count is not shown") { progress.text(sourceName: "New") == "New: 0 of 2 series" }
        }
        for gate in seriesGates { gate.open() }
        try await refresh.end().get()
        #expect(environment.readsUnderWay.isEmpty)
        #expect(environment.readProgress(of: source) == nil)
    }

    @Test("The line says that the catalog is saved")
    func savingIsShown() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = CatalogServer.Gate()
        try await library.failSaves(true, after: gate)
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let progress = try #require(environment.readProgress(of: library.source))
        try await eventually("Saving is not shown") { progress.stage == .saving }
        gate.open()
        _ = try await refresh.end()
        #expect(environment.readsUnderWay.isEmpty)
    }

    @Test("The line tells of a crawl that begins before everyone who waited for the one before has gone on")
    func secondCrawlOfALine() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let saveGate = CatalogServer.Gate()
        try await library.failSaves(true, after: saveGate)
        // Both wait for the first crawl. Whoever goes on first begins the second one at once, while the other still
        // counts as reading.
        let reads = (1...2).map { _ in
            RefreshUnderWay {
                try? await library.refresh()
                try? await library.refresh()
            }
        }
        await saveGate.reached()
        let progress = try #require(environment.readProgress(of: library.source))
        try await eventually("Saving is not shown") { progress.stage == .saving }

        let secondCrawl = library.server.hold("/opds")
        saveGate.open()
        await secondCrawl.reached()
        #expect(environment.readProgress(of: library.source) === progress)
        try await eventually("The second crawl is not shown") {
            progress.text(sourceName: "Komga") == "Komga: reading the catalog"
        }
        secondCrawl.open()
        for read in reads { try await read.end().get() }
        #expect(library.server.requestCount(for: "/opds") == 2)
        #expect(environment.readsUnderWay.isEmpty)
    }

    @Test("A line keeps its count and its time when one of two callers that share a crawl is cancelled")
    func sharedCrawl() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server.countOPDSSeries(["a", "b"])
        let gates = ["/series/a", "/series/b"].map(library.server.hold)
        let first = Task { try await library.refresh() }
        await gates[0].reached()
        let progress = try #require(environment.readProgress(of: library.source))
        let startedAt = progress.startedAt
        try await eventually("The count is not shown") { progress.text(sourceName: "Komga") == "Komga: 0 of 2 series" }

        let begun = environment.connectionTestMark(of: library.source)
        let second = RefreshUnderWay { try await library.refresh() }
        try await eventually("The second read does not begin") {
            environment.connectionTestMark(of: library.source) == begun + 1
        }
        first.cancel()
        gates[0].open()
        try await eventually("The count does not go on") { progress.text(sourceName: "Komga") == "Komga: 1 of 2 series" }
        #expect(environment.readsUnderWay.count == 1)
        #expect(environment.readProgress(of: library.source) === progress)
        #expect(progress.startedAt == startedAt)

        gates[1].open()
        try await second.end().get()
        _ = await first.result
        #expect(environment.readsUnderWay.isEmpty)
        #expect(library.server.requestCount(for: "/opds") == 1)
    }

    @Test("A line stays when the first of two reads of its source ends")
    func firstOfTwoReadsEnds() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (source, taiyaku) = try await library.addTaiyakuSource()
        let catalog = "/api/library/series"
        taiyaku.listTaiyakuSeries("a")
        func read(_ count: Int) async throws -> (gate: CatalogServer.Gate, refresh: RefreshUnderWay) {
            let gate = taiyaku.hold(catalog)
            let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
            try await eventually("The source is not asked for") { taiyaku.requestCount(for: catalog) == count }
            return (gate, refresh)
        }

        let first = try await read(1)
        let progress = try #require(environment.readProgress(of: source))
        let second = try await read(2)
        #expect(environment.readProgress(of: source) === progress)
        first.gate.open()
        _ = try await first.refresh.end()
        #expect(environment.readProgress(of: source) === progress)
        second.gate.open()
        _ = try await second.refresh.end()
        #expect(environment.readsUnderWay.isEmpty)
    }

    @Test("The read after an edit has a line of its own, without the count of the read before it")
    func editDuringARead() async throws {
        let library = try await OPDSLibrary()
        let (environment, old, new) = (library.environment, NewServer(kind: .opds), NewServer(kind: .opds))
        old.server.countOPDSSeries(["a", "b"])
        new.list("c")
        let source = try await old.save(in: environment)
        let (oldGate, otherGate) = (old.server.hold("/series/a"), old.server.hold("/series/b"))
        defer { otherGate.open() }
        let oldRead = RefreshUnderWay { try await environment.refreshSource(source) }
        await oldGate.reached()
        let oldProgress = try #require(environment.readProgress(of: source))
        try await eventually("The count is not shown") { oldProgress.text(sourceName: "New") == "New: 0 of 2 series" }

        let newGate = new.server.hold("/opds")
        try await environment.saveAndRefresh { try await new.save(in: environment, existingID: source.id) }
        await newGate.reached()
        let progress = try #require(environment.readProgress(of: source))
        #expect(progress !== oldProgress)
        oldGate.open()
        _ = try await oldRead.end()
        // By hand, because the edit cancels the crawl, and nothing here can hold back the last thing it reports.
        let late = OPDSCrawlProgress(stage: .series(read: 2, listed: 2, library: nil), isWaitingForServer: false)
        oldProgress.report(late)
        try await eventually("The old line does not hear of it") { oldProgress.stage == .opds(late) }
        #expect(environment.readProgress(of: source) === progress)
        #expect(progress.text(sourceName: "New") == "New: reading the catalog")

        newGate.open()
        try await eventually("The source is still being read") { environment.readsUnderWay.isEmpty }
        #expect(library.seriesTitles == ["c"])
    }

    @Test("The lines are those of every source being read, whatever is on screen, the one that has run longest first")
    func longestFirst() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        for name in ["Stump", "Calibre"] {
            try await environment.saveSource(
                kind: .opds, name: name, baseURL: library.server.url("/opds"), sourceCredentials: nil
            )
        }
        environment.selectedLibraryScope = .source(sourceID: library.source.id)
        let gate = library.server.hold("/opds")
        var reads: [RefreshUnderWay] = []
        for name in ["Komga", "Stump", "Calibre"] {
            let source = try #require(environment.sources.first { $0.name == name })
            reads.append(RefreshUnderWay { try await environment.refreshSource(source) })
            try await eventually("The source is not being read") { environment.isRefreshing(source) }
        }
        #expect(environment.readsUnderWay.map(\.source.name) == ["Komga", "Stump", "Calibre"])
        gate.open()
        for read in reads { _ = try await read.end() }
        #expect(environment.readsUnderWay.isEmpty)
    }

    @Test("A new count does not tell the screens that the sources being read changed")
    func aCountDoesNotRedrawTheRows() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        let progress = try #require(environment.readProgress(of: library.source))
        let changes = AppUITestBox(0)
        withObservationTracking {
            _ = environment.readsUnderWay
            _ = environment.readProgress(of: library.source)
            _ = environment.isRefreshing(library.source)
        } onChange: {
            changes.set(changes.get() + 1)
        }
        let report = OPDSCrawlProgress(stage: .findingSeries(found: 3), isWaitingForServer: false)
        progress.report(report)
        try await eventually("The count is not shown") { progress.stage == .opds(report) }
        #expect(changes.get() == 0)
        gate.open()
        _ = try await refresh.end()
        #expect(changes.get() == 1)
    }

    @Test("The notices do not tell the screens of a read of a source that has none", arguments: NewServer.kinds)
    func readOfASourceWithoutANotice(kind: SourceKind) async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: kind))
        new.server[new.catalog] = .status(500)
        let source = try await new.save(in: environment)
        let changes = changesOfNotices(in: environment)
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        #expect(environment.isRefreshing(source))
        #expect(changes.get() == 0)
        gate.open()
        _ = try await refresh.end()
        #expect(!environment.isRefreshing(source))
        // What came of the refresh of an OPDS source can be a notice.
        #expect(changes.get() == (kind == .opds ? 1 : 0))
    }

    @Test("The notices tell the screens of a read of a source that has one")
    func readOfASourceWithANotice() async throws {
        let library = try await OPDSLibrary()
        let (environment, new) = (library.environment, NewServer(kind: .opds))
        new.server[new.catalog] = .status(500)
        let source = try await new.save(in: environment)
        await environment.refreshSourceReportingError(source)
        #expect(environment.refreshNotices(for: .all).map(\.id) == [source.id])
        let changes = changesOfNotices(in: environment)
        let gate = new.server.hold(new.catalog)
        let refresh = RefreshUnderWay { try await environment.refreshSource(source) }
        await gate.reached()
        #expect(changes.get() == 1)
        #expect(environment.refreshNotices(for: .all).isEmpty)
        gate.open()
        _ = try await refresh.end()
        #expect(environment.refreshNotices(for: .all).map(\.id) == [source.id])
    }

    /// Counts the first change that a screen with the notices of all sources would hear of.
    private func changesOfNotices(in environment: AppEnvironment) -> AppUITestBox<Int> {
        let changes = AppUITestBox(0)
        withObservationTracking {
            _ = environment.refreshNotices(for: .all)
        } onChange: {
            changes.set(changes.get() + 1)
        }
        return changes
    }

    // MARK: - Batches

    /// Has the batches of first reads go as soon as a series is there.
    private func dropWaits(of environment: AppEnvironment) {
        environment.firstReadBatchSleep = { _ in try Task.checkCancellation() }
    }

    /// The addresses noted for each source, as they are saved.
    private func notedAddresses(in defaults: UserDefaults) -> [String: [String]] {
        defaults.dictionary(forKey: "dev.taiyaku.opdsFormerAddresses.v1") as? [String: [String]] ?? [:]
    }

    @Test("Each series is in the library while the last list of a first read is held back")
    func seriesOfABatch() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "b", "last"])
        let gate = library.server.hold("/series/last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series are not shown") { library.seriesTitles == ["a", "b"] }
        #expect(refresh.result == nil)
        #expect(environment.unfinishedFirstReads == [library.source.id])
        #expect(environment.opdsRefreshRecords[library.source.id] == nil)
        #expect(try library.volumeIDs(inSeries: "a") == ["a-1"])

        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b", "last"])
        #expect(environment.firstReadBatches.isEmpty)
        #expect(environment.unfinishedFirstReads == [])
    }

    @Test("The first batch of a source waits for one second")
    func waitOfTheFirstBatch() async throws {
        let library = try await OPDSLibrary()
        let waits = HeldWaits()
        library.environment.firstReadBatchSleep = waits.sleep
        library.server.countOPDSSeries(["a", "last"])
        let gate = library.server.hold("/series/last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("No batch waits") { !waits.asked.isEmpty }
        #expect(waits.asked == [.seconds(1)])
        #expect(library.seriesTitles == [])
        waits.end()
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        gate.open()
        try await refresh.end().get()
    }

    @Test("A later refresh shows a new series only at its end, also when the first read got only a part", arguments: [
        false, true,
    ])
    func laterRefresh(firstWasPartial: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "last"])
        if firstWasPartial { library.server["/series/last"] = .status(500) }
        try await library.refresh()
        #expect(environment.opdsRefreshRecords[library.source.id]?.isOnFirstRead == firstWasPartial)
        let titles = library.seriesTitles

        library.server.countOPDSSeries(["a", "b", "last"])
        let gate = library.server.hold("/series/last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        #expect(environment.firstReadBatches.isEmpty)
        #expect(library.seriesTitles == titles)
        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b", "last"])
    }

    @Test("A first read with batches whose last list fails is still the first read")
    func partialReadWithBatches() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "last"])
        library.server["/series/last"] = .status(500)
        let gate = library.server.hold("/series/last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        gate.open()
        try await refresh.end().get()
        #expect(environment.opdsRefreshRecords[library.source.id]?.isOnFirstRead == true)
        #expect(environment.refreshNotices(for: .all).map(\.title) == ["“Komga” is not complete yet"])
    }

    /// Where a source goes after its first read was cut off.
    enum EditOfTheAddress: CaseIterable {
        /// Only the address noted before tells.
        case anotherPath
        /// Only the pending server move tells.
        case anotherServerAndBack
        case anotherServer
    }

    @Test("A source that moved during its first read gets no batches", arguments: EditOfTheAddress.allCases)
    func noBatchesAfterAMove(edit: EditOfTheAddress) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "last"])
        let cutOff = library.server.hold("/series/last")
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }

        let other = CatalogServer()
        func move(to address: URL) async throws {
            _ = try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: address, sourceCredentials: nil
            )
        }
        let server = edit == .anotherServer ? other : library.server
        let root = edit == .anotherPath ? "/komga/opds" : "/opds"
        if edit != .anotherPath { try await move(to: other.url("/opds")) }
        if edit != .anotherServer { try await move(to: library.server.url(root)) }
        cutOff.open()
        _ = try await first.end()
        #expect(environment.unfinishedFirstReads == [library.source.id])

        server.countOPDSSeries(["a", "b", "last"])
        server[root] = .feed(CatalogServer.navigation([], links: [("Series", "/series")]))
        let gate = server.hold("/series/last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        #expect(environment.firstReadBatches.isEmpty)
        #expect(library.seriesTitles == ["a"])
        gate.open()
        try await refresh.end().get()
        #expect(library.seriesTitles == ["a", "b", "last"])
    }

    /// What a person has done at the mistyped server of a new source when they correct it. No book is stored by then.
    enum MistypedServer: CaseIterable {
        case notReadYet, readFailed, readFoundNothing, correctedTwice, beingRead, batchBeingSaved
    }

    @Test("A new source whose server is corrected before it has a book gets batches", arguments: MistypedServer.allCases)
    func batchesAfterACorrection(mistyped: MistypedServer) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        func correct(to server: CatalogServer) async throws {
            _ = try await environment.saveSource(
                existingID: library.source.id, kind: .opds, name: "Komga", baseURL: server.url("/opds"),
                sourceCredentials: nil
            )
        }
        func storedVolumes() async throws -> Int? {
            try await environment.database.dbQueue.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM volumes") }
        }
        let server = CatalogServer()
        switch mistyped {
        case .notReadYet:
            try await correct(to: server)
        case .readFailed, .correctedTwice:
            library.server["/opds"] = .failure(.cannotFindHost)
            await #expect(throws: (any Error).self) { try await library.refresh() }
            if mistyped == .correctedTwice { try await correct(to: CatalogServer()) }
            try await correct(to: server)
        case .readFoundNothing:
            library.server["/opds"] = .feed(CatalogServer.navigation([]))
            try await library.refresh()
            try await correct(to: server)
        case .beingRead:
            let gate = library.server.hold("/opds")
            let first = RefreshUnderWay { try await library.refresh() }
            await gate.reached()
            try await correct(to: server)
            gate.open()
            _ = try await first.end()
        case .batchBeingSaved:
            library.server.countOPDSSeries(["a", "last"])
            let last = library.server.hold("/series/last")
            let save = try await environment.holdSaves(ofSeries: "a")
            let first = RefreshUnderWay { try await library.refresh() }
            await save.reached()
            try await correct(to: server)
            save.open()
            last.open()
            _ = try await first.end()
        }
        #expect(try await storedVolumes() == 0)

        server.countOPDSSeries(["a", "b", "last"])
        let cutOff = server.hold("/series/last")
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series are not shown") { library.seriesTitles == ["a", "b"] }
        // An edit that leaves the address as it is cuts the read off, and the next one finds the books of its batches.
        try await correct(to: server)
        cutOff.open()
        _ = try await first.end()

        server.countOPDSSeries(["a", "b", "c", "last"])
        let gate = server.hold("/series/last")
        let second = RefreshUnderWay { try await library.refresh() }
        try await eventually("The new series is not shown") { library.seriesTitles == ["a", "b", "c"] }
        #expect(second.result == nil)
        gate.open()
        try await second.end().get()
        for _ in 1...2 {
            #expect(library.seriesTitles == ["a", "b", "c", "last"])
            #expect(try await storedVolumes() == 4)
            try await library.refresh()
        }
    }

    @Test("An edit after a part of a batch was stored keeps the old address, and no book stays twice", arguments: [
        false, true,
    ])
    func editAfterAPartOfABatch(serverMoves: Bool) async throws {
        // The path becomes "/komga" either way.
        let library = try await MovingLibrary(.toALowerPath)
        let environment = library.environment
        environment.opdsCrawlPatience = .withoutPauses
        let waits = HeldWaits()
        environment.firstReadBatchSleep = waits.sleep
        // A save goes in steps of about 200 volumes, so the first series is stored before the second is written.
        let books = (1...201).map { Book($0, "Volume \($0)", series: "Alpha") }
            + [Book(202, "Volume 1", series: "Beta"), Book(203, "Volume 1", series: "Last")]
        library.server.listSeries(of: books)
        let server = serverMoves ? library.newServer : library.server
        server.listSeries(of: books, below: "/komga")
        // The crawl comes to this list only after it has handed over the first two series.
        library.server["/series/Last"] = .feed(CatalogServer.navigation([], links: [("More", "/more")]))
        let more = library.server.hold("/more")
        let save = try await environment.holdSaves(ofSeries: "Beta")
        let first = RefreshUnderWay { try await library.refresh() }
        await more.reached()
        try await eventually("No batch waits") { !waits.asked.isEmpty }
        waits.end()
        await save.reached()
        // Both are in one batch, because another one would have waited first.
        #expect(waits.asked == [.seconds(1)])

        let address = try #require(library.source.baseURL?.absoluteString)
        if serverMoves {
            try await library.moveServer()
        } else {
            try await library.edit(baseURL: URL(string: "http://\(server.host):25600/komga/opds"))
        }
        save.open()
        more.open()
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(library.environment.series.map(\.title) == ["Alpha"])
        #expect(try library.allVolumes().count == 201)
        #expect(notedAddresses(in: library.defaults) == [library.source.id: [address]])
        if serverMoves { try library.read("Alpha/Volume 7", page: 5) }

        dropWaits(of: environment)
        let gate = server.hold("/komga/series/Last")
        let second = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        #expect(environment.firstReadBatches.isEmpty)
        gate.open()
        try await second.end().get()
        // When the path alone changes, the books under the old one stay until two complete refreshes have missed them.
        if !serverMoves { try await library.refresh() }
        var expected = Dictionary(uniqueKeysWithValues: books.map { ($0.name, Content()) })
        if serverMoves { expected["Alpha/Volume 7"] = Content(page: 5) }
        #expect(try library.contents() == expected)
    }

    @Test("The batches end when a second try finds a book on a new server, and the book is there once")
    func bookOnANewServer() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        let (alpha, last) = (Book(1, "Volume 1", series: "Alpha"), Book(2, "Volume 1", series: "Last"))
        let (linked, newLinked) = (CatalogServer(), CatalogServer())
        func serve(alphaOn server: CatalogServer) {
            server.listSeries(of: [alpha])
            library.server.listSeries(of: [last])
            library.server["/series"] = .feed(CatalogServer.navigation([], links: [
                ("Alpha", "http://\(server.host):25600/series/Alpha"), ("Last", "/series/Last"),
            ]))
        }
        serve(alphaOn: linked)
        let cutOff = library.server.hold("/series/Last")
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.environment.series.map(\.title) == ["Alpha"] }
        try library.read("Alpha/Volume 1", page: 5)
        // An edit that leaves the address as it is cuts the read off.
        try await library.edit(baseURL: library.source.baseURL)
        cutOff.open()
        _ = try await first.end()

        serve(alphaOn: newLinked)
        let gate = library.server.hold("/series/Last")
        let second = RefreshUnderWay { try await library.refresh() }
        try await eventually("The batches do not end") {
            library.environment.firstReadBatches[library.source.id]?.hasEnded == true
        }
        #expect(second.result == nil)
        #expect(try library.allVolumes().count == 1)
        gate.open()
        try await second.end().get()
        #expect(try library.contents() == ["Alpha/Volume 1": Content(page: 5), "Last/Volume 1": Content()])
    }

    @Test("A second try has no batches when a stored book was last listed on another server than its ID names")
    func storedBookOnTwoServers() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        let books = ["Alpha", "Beta", "Last"].enumerated().map { Book($0.offset + 1, "Volume 1", series: $0.element) }
        library.server.listSeries(of: [books[0], books[2]])
        let cutOff = library.server.hold("/series/Last")
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.environment.series.map(\.title) == ["Alpha"] }
        try await library.edit(baseURL: library.source.baseURL)
        cutOff.open()
        _ = try await first.end()
        try await library.environment.database.dbQueue.write { [host = library.server.host] db in
            try db.execute(sql: "UPDATE editions SET id = replace(id, ?, 'elsewhere.local')", arguments: [host])
        }

        library.server.listSeries(of: books)
        let gate = library.server.hold("/series/Last")
        let second = RefreshUnderWay { try await library.refresh() }
        try await eventually("The batches do not end") {
            library.environment.firstReadBatches[library.source.id]?.hasEnded == true
        }
        #expect(second.result == nil)
        #expect(library.environment.series.map(\.title) == ["Alpha"])
        gate.open()
        try await second.end().get()
        #expect(library.environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Last"])
    }

    @Test("An edit during the save of a batch cuts it off, and the read after it has batches of its own")
    func editDuringABatch() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "last"])
        let cutOff = library.server.hold("/series/last")
        let save = try await environment.holdSaves(ofSeries: "a")
        let first = RefreshUnderWay { try await library.refresh() }
        await save.reached()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        let source = try await environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Renamed", baseURL: library.server.url("/opds"),
            sourceCredentials: nil
        )
        #expect(batches.hasEnded)
        cutOff.open()
        let result = try await first.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(try environment.catalogStore.fetchSeries(sourceID: source.id).isEmpty)
        #expect(library.seriesTitles == [])
        #expect(environment.sources.map(\.name) == ["Renamed"])
        #expect(environment.unfinishedFirstReads == [source.id])

        library.server.countOPDSSeries(["b", "last"])
        let gate = library.server.hold("/series/last")
        let second = RefreshUnderWay { try await environment.refreshSource(source) }
        try await eventually("The series is not shown") { library.seriesTitles.contains("b") }
        #expect(environment.firstReadBatches[source.id] !== batches)
        #expect(!library.seriesTitles.contains("last"))
        gate.open()
        try await second.end().get()
        #expect(environment.unfinishedFirstReads == [])
    }

    /// What a batch does when its source is deleted.
    enum StepOfABatch: CaseIterable {
        case looksUpServers, hasLookedUpServers, writes
    }

    @Test("A source that is deleted during the save of a batch leaves nothing behind", arguments: StepOfABatch.allCases)
    func deletionDuringABatch(step: StepOfABatch) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "last"])
        let cutOff = library.server.hold("/series/last")
        let save = switch step {
        case .looksUpServers, .hasLookedUpServers: try await library.holdLookupOfServers()
        case .writes: try await environment.holdSaves(ofSeries: "a")
        }
        let refresh = RefreshUnderWay { try await library.refresh() }
        await save.reached()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        if step == .hasLookedUpServers {
            save.open()
            // The lookup ends in the background, and what comes after it has to wait for the main actor.
            Self.keepMainActorBusy(for: 0.1)
        }
        try environment.deleteSource(library.source)
        #expect(batches.hasEnded)
        await batches.end()
        cutOff.open()
        let result = try await refresh.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.series.isEmpty)
        for table in ["sources", "series", "volumes", "editions", "opds_libraries", "opds_library_series"] {
            let count = try await environment.database.dbQueue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)")
            }
            #expect(count == 0, "\(table)")
        }
        #expect(notedAddresses(in: library.defaults).isEmpty)
        #expect(environment.unfinishedFirstReads == [])
        #expect(relaunch(library).unfinishedFirstReads == [])
        #expect(environment.lastErrorMessage == nil)
    }

    private static func keepMainActorBusy(for seconds: TimeInterval) {
        Thread.sleep(forTimeInterval: seconds)
    }

    @Test("After the address changes the next refresh finds the books of the batches again")
    func moveAfterTwoBatches() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        let books = ["Alpha", "Beta", "Last"].enumerated().map { Book($0.offset + 1, "Volume 1", series: $0.element) }
        library.server.listSeries(of: books)
        let (second, cutOff) = (library.server.hold("/series/Beta"), library.server.hold("/series/Last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The first batch is not shown") { library.environment.series.map(\.title) == ["Alpha"] }
        let address = try #require(library.source.baseURL?.absoluteString)
        #expect(notedAddresses(in: library.defaults) == [library.source.id: [address]])
        second.open()
        try await eventually("The second batch is not shown") { library.environment.series.count == 2 }
        try library.read("Alpha/Volume 1", page: 5)
        try library.read("Beta/Volume 1", page: 3)

        let server = try await library.moveServer()
        cutOff.open()
        _ = try await refresh.end()
        server.listSeries(of: books)
        for _ in 1...2 {
            try await library.refresh()
            #expect(try library.contents() == [
                "Alpha/Volume 1": Content(page: 5), "Beta/Volume 1": Content(page: 3), "Last/Volume 1": Content(),
            ])
        }
    }

    @Test("What a person has in a book of a batch is there after the final save")
    func bookOfABatchInUse() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        let books = [
            Book(1, "Volume 1", series: "Alpha"), Book(2, "Volume 2", series: "Alpha"), Book(3, "Volume 1", series: "Last"),
        ]
        library.server.listSeries(of: books)
        let gate = library.server.hold("/series/Last")
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.environment.series.map(\.title) == ["Alpha"] }
        try library.read("Alpha/Volume 1", page: 5)
        try await library.download("Alpha/Volume 2")
        #expect(refresh.result == nil)
        gate.open()
        try await refresh.end().get()
        #expect(try library.contents() == [
            "Alpha/Volume 1": Content(page: 5), "Alpha/Volume 2": Content(hasFile: true), "Last/Volume 1": Content(),
        ])
    }

    @Test("After a complete first read the library has the same rows with batches and without")
    func rowsWithAndWithoutBatches() async throws {
        let (batched, plain) = (try await MovingLibrary(), try await MovingLibrary())
        let server = batched.server
        server.listTwoLibraries()
        for library in [batched, plain] {
            library.environment.opdsCrawlPatience = .withoutPauses
            #expect(library.environment.unfinishedFirstReads == [library.source.id])
        }
        func use(_ library: MovingLibrary) async throws {
            try library.read("Alpha/Volume 1", page: 5)
            try library.read("Shared/Volume 1", page: 9, isCompleted: true)
            try await library.download("Alpha/Volume 2")
        }

        // The first batch of this one waits until the end, which leaves it to the final save.
        let waits = HeldWaits()
        plain.environment.firstReadBatchSleep = waits.sleep
        try await plain.edit(baseURL: batched.source.baseURL)
        try await plain.refresh()
        #expect(waits.asked == [.seconds(1)])
        try await use(plain)

        dropWaits(of: batched.environment)
        let (second, last) = (server.hold("/series/Beta"), server.hold("/series/Last"))
        let refresh = RefreshUnderWay { try await batched.refresh() }
        func titles() -> [String] { batched.environment.series.map(\.title).sorted() }
        try await eventually("The first batch is not shown") { titles() == ["Alpha", "Shared"] }
        try await use(batched)
        second.open()
        try await eventually("The second batch is not shown") { titles() == ["Alpha", "Beta", "Shared"] }
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()

        #expect(titles() == ["Alpha", "Beta", "Last", "Shared", "Single"])
        #expect(try batched.contents() == plain.contents())
        #expect(try batched.contents()["Alpha/Volume 2"]?.hasFile == true)
        let (rows, expected) = (try await rowsOfTheCrawl(in: batched), try await rowsOfTheCrawl(in: plain))
        for (table, rowsAlone) in expected {
            #expect(!rowsAlone.isEmpty, "\(table)")
            #expect(rows[table] == rowsAlone, "\(table)")
        }
    }

    /// Every column of every row that a save of a crawl writes, by table, without the times and the ID of the source.
    func rowsOfTheCrawl(in library: MovingLibrary) async throws -> [String: [String]] {
        try await library.environment.database.dbQueue.read { [sourceID = library.source.id] db in
            var rows: [String: [String]] = [:]
            for table in ["series", "volumes", "editions", "opds_libraries", "opds_library_series"] {
                rows[table] = try Row.fetchAll(db, sql: "SELECT * FROM \(table)").map { row in
                    row.filter { !$0.0.hasSuffix("At") }.map { "\($0.0)=\($0.1)" }.joined(separator: " ")
                        .replacingOccurrences(of: sourceID, with: "source")
                }.sorted()
            }
            return rows
        }
    }

    @Test("After a launch a read that was cut off has batches again, and removes nothing at its first end")
    func launchAfterABatch() async throws {
        let library = try await MovingLibrary()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        let books = ["Alpha", "Beta", "Last"].enumerated().map { Book($0.offset + 1, "Volume 1", series: $0.element) }
        library.server.listSeries(of: books)
        // Held to the end of the test, because an app that has ended reads no answer.
        let cutOff = library.server.hold("/series/Last")
        defer { cutOff.open() }
        let first = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series are not shown") { library.environment.series.count == 2 }
        #expect(first.result == nil)

        try library.relaunch()
        library.environment.opdsCrawlPatience = .withoutPauses
        dropWaits(of: library.environment)
        #expect(library.environment.unfinishedFirstReads == [library.source.id])
        // The server has dropped "Beta", and has a new series whose book names no server in its ID.
        let gamma = Book(4, "Volume 1", series: "Gamma", identifier: "urn:gamma")
        library.server.listSeries(of: [books[0], gamma, books[2]])
        let gate = library.server.hold("/series/Last")
        let second = RefreshUnderWay { try await library.refresh() }
        try await eventually("The new series is not shown") {
            library.environment.series.map(\.title).sorted() == ["Alpha", "Beta", "Gamma"]
        }
        #expect(second.result == nil)
        gate.open()
        try await second.end().get()
        #expect(try library.contents().keys.sorted() == [
            "Alpha/Volume 1", "Beta/Volume 1", "Gamma/Volume 1", "Last/Volume 1",
        ])
        try await library.refresh()
        #expect(try library.contents().keys.sorted() == ["Alpha/Volume 1", "Gamma/Volume 1", "Last/Volume 1"])
    }

    @Test("While a book is open a batch is saved, and shown when the reader closes", arguments: [false, true])
    func batchBehindTheReader(readFails: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "b", "last"])
        let (second, last) = (library.server.hold("/series/b"), library.server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        let series = try #require(library.series("a"))
        let volume = try #require(try environment.catalogStore.fetchVolumes(seriesID: series.id).first)
        environment.openReader(volume: volume)
        second.open()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        try await eventually("The batch is not saved") { batches.hasUnshownSeries && !batches.isRunning }
        #expect(library.seriesTitles == ["a"])
        #expect(try environment.catalogStore.fetchSeries(sourceID: library.source.id).count == 2)

        if readFails {
            try await library.failSaves(true, ofSeries: "last")
        } else {
            environment.activeReaderSession = nil
            try await eventually("The batch is not shown") { library.seriesTitles == ["a", "b"] }
        }
        last.open()
        let result = try await refresh.end()
        if readFails {
            #expect(throws: (any Error).self) { try result.get() }
            #expect(library.seriesTitles == ["a", "b"])
        } else {
            try result.get()
        }
    }

    /// How the reader goes away.
    enum EndOfTheReader: CaseIterable {
        /// Its button is tapped.
        case closed
        /// Something else takes the book away, and no cover was shown.
        case sessionTakenAway
        /// Something else takes the book away, and the cover reloads Library as it goes.
        case coverTakenAway
        /// Something else takes the book away, and the cover goes without a reload.
        case coverGoneWithoutAReload
    }

    @Test("Closing the reader shows the batches of two sources with one reload", arguments: EndOfTheReader.allCases)
    func oneReloadForTwoSources(end: EndOfTheReader) async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, CatalogServer())
        dropWaits(of: environment)
        let other = try await environment.saveSource(
            kind: .opds, name: "Stump", baseURL: server.url("/opds"), sourceCredentials: nil
        )
        library.server.countOPDSSeries(["a", "b", "last"])
        server.countOPDSSeries(["c", "end"])
        let (second, last) = (library.server.hold("/series/b"), library.server.hold("/series/last"))
        let (first, otherLast) = (server.hold("/series/c"), server.hold("/series/end"))
        let refreshes = [
            RefreshUnderWay { try await library.refresh() },
            RefreshUnderWay { try await environment.refreshSource(other) },
        ]
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        let series = try #require(library.series("a"))
        environment.openReader(
            volume: try #require(try environment.catalogStore.fetchVolumes(seriesID: series.id).first)
        )
        let hasCover = end == .coverTakenAway || end == .coverGoneWithoutAReload
        if hasCover { environment.didPresentReaderSession() }
        second.open()
        first.open()
        let batches = try [library.source.id, other.id].map { try #require(environment.firstReadBatches[$0]) }
        try await eventually("The batches are not saved") {
            batches.allSatisfy { $0.hasUnshownSeries && !$0.isRunning }
        }
        #expect(library.seriesTitles == ["a"])
        let version = environment.dataVersion

        if end != .closed { environment.activeReaderSession = nil }
        if hasCover {
            for _ in 0..<100 { await Task.yield() }
            #expect(environment.dataVersion == version)
        }
        if end == .closed || end == .coverTakenAway { environment.finishReaderSession(seriesID: series.id) }
        if hasCover { environment.didDismissReaderSession() }
        try await eventually("The batches are not shown") { library.seriesTitles == ["a", "b", "c"] }
        for _ in 0..<100 { await Task.yield() }
        #expect(environment.dataVersion == version + 1)
        #expect(batches.allSatisfy { !$0.hasUnshownSeries })

        last.open()
        otherLast.open()
        for refresh in refreshes { try await refresh.end().get() }
        #expect(library.seriesTitles == ["a", "b", "c", "end", "last"])
    }

    /// What keeps a batch from being shown, in the order in which it ends.
    enum HoldOnABatch: CaseIterable {
        case scrolledDown, scrolledDownThenBookOpen
        /// Something else than its button takes the book away, which does not reload Library.
        case bookOpenThenScrolledDown
        /// The book is closed by its button, over a Library that stays scrolled down.
        case bookOpen
    }

    @Test(
        "While Library is scrolled down a batch is saved, and shown at the top or when a book is closed",
        arguments: HoldOnABatch.allCases
    )
    func batchWhileScrolledDown(hold: HoldOnABatch) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "b", "last"])
        let (second, last) = (library.server.hold("/series/b"), library.server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        let series = try #require(library.series("a"))
        environment.isLibraryScrolledDown = true
        if hold != .scrolledDown {
            environment.openReader(
                volume: try #require(try environment.catalogStore.fetchVolumes(seriesID: series.id).first)
            )
        }
        second.open()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        try await eventually("The batch is not saved") { batches.hasUnshownSeries && !batches.isRunning }
        #expect(try environment.catalogStore.fetchSeries(sourceID: library.source.id).count == 2)

        func returnToTheTop() {
            environment.isLibraryScrolledDown = false
            environment.showSavedBatches()
        }
        /// Batches that nothing else holds are shown a little later.
        func takeTheBookAway() async {
            environment.activeReaderSession = nil
            for _ in 0..<100 { await Task.yield() }
        }
        #expect(environment.showSavedBatches() == nil)
        #expect(library.seriesTitles == ["a"])
        switch hold {
        case .scrolledDown:
            returnToTheTop()
        case .scrolledDownThenBookOpen:
            returnToTheTop()
            #expect(library.seriesTitles == ["a"])
            await takeTheBookAway()
        case .bookOpenThenScrolledDown:
            await takeTheBookAway()
            #expect(library.seriesTitles == ["a"])
            returnToTheTop()
        case .bookOpen:
            // It reloads all of Library, for the place in the book.
            environment.finishReaderSession(seriesID: series.id)
            #expect(environment.isLibraryScrolledDown)
        }
        #expect(!batches.hasUnshownSeries)
        #expect(library.seriesTitles == ["a", "b"])
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()
    }

    @Test("A batch that Library could not be reloaded for still counts as not shown")
    func failedReloadOfABatch() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "b", "last"])
        let (second, last) = (library.server.hold("/series/b"), library.server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["a"] }
        // Library reads these, and the save of a batch does not need them.
        try await environment.database.dbQueue.write {
            try $0.execute(sql: "ALTER TABLE taiyaku_library_groups RENAME TO away")
        }
        second.open()
        let batches = try #require(environment.firstReadBatches[library.source.id])
        try await eventually("The batch is not saved, or counts as shown") {
            batches.hasUnshownSeries && !batches.isRunning
        }
        #expect(library.seriesTitles == ["a"])
        #expect(environment.lastErrorMessage != nil)
        #expect(environment.showSavedBatches() == nil)

        try await environment.database.dbQueue.write {
            try $0.execute(sql: "ALTER TABLE away RENAME TO taiyaku_library_groups")
        }
        #expect(environment.showSavedBatches() != nil)
        #expect(library.seriesTitles == ["a", "b"])
        #expect(!batches.hasUnshownSeries)
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()
    }

    @Test("A first read that ends while Library is scrolled down shows everything", arguments: [false, true])
    func endWhileScrolledDown(readFails: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        dropWaits(of: environment)
        library.server.countOPDSSeries(["a", "b", "last"])
        let last = library.server.hold("/series/last")
        environment.isLibraryScrolledDown = true
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("No batch is made") { environment.firstReadBatches[library.source.id] != nil }
        let batches = try #require(environment.firstReadBatches[library.source.id])
        try await eventually("The series are not saved") {
            try environment.catalogStore.fetchSeries(sourceID: library.source.id).count == 2
                && batches.hasUnshownSeries && !batches.isRunning
        }
        #expect(library.seriesTitles == [])

        if readFails { try await library.failSaves(true, ofSeries: "last") }
        last.open()
        let result = try await refresh.end()
        if readFails {
            #expect(throws: (any Error).self) { try result.get() }
        } else {
            try result.get()
        }
        #expect(library.seriesTitles == (readFails ? ["a", "b"] : ["a", "b", "last"]))
    }

    @Test("With one library of the source chosen, a batch adds its new series to those shown")
    func batchOfTheChosenLibrary() async throws {
        let library = try await OPDSLibrary()
        let (environment, server) = (library.environment, library.server)
        dropWaits(of: environment)
        server["/opds"] = .feed(CatalogServer.navigation([], links: [("Libraries", "/libraries")]))
        server["/libraries"] = .feed(CatalogServer.navigation(
            [], links: [("Manga", "/libraries/manga"), ("Comics", "/libraries/comics")]
        ))
        for (name, titles) in [("manga", ["m", "n"]), ("comics", ["a", "b", "last"])] {
            server["/libraries/\(name)"] = .feed(CatalogServer.navigation([], links: [("Series", "/libraries/\(name)/series")]))
            server["/libraries/\(name)/series"] = .feed(CatalogServer.navigation(titles))
            for title in titles { server["/series/\(title)"] = .feed(CatalogServer.volumes(["\(title)-1"])) }
        }
        let (second, last) = (server.hold("/series/n"), server.hold("/series/last"))
        let refresh = RefreshUnderWay { try await library.refresh() }
        try await eventually("The series is not shown") { library.seriesTitles == ["m"] }
        let manga = try #require(environment.opdsLibraries.first { $0.name == "Manga" })
        environment.selectedLibraryScope = .opdsLibrary(sourceID: library.source.id, libraryID: manga.id)
        func shownTitles() -> [String] {
            LibraryBrowseSnapshot.build(
                environment: environment, scope: environment.displayedLibraryScope, statusFilter: .all, mediaFilter: .all,
                canRefreshScope: true
            ).filteredSeries.map(\.title).sorted()
        }
        // Library has asked for its list by the time the batch comes.
        #expect(shownTitles() == ["m"])

        second.open()
        try await eventually("The batch is not shown") { library.seriesTitles == ["a", "b", "m", "n"] }
        #expect(shownTitles() == ["m", "n"])
        #expect(refresh.result == nil)
        last.open()
        try await refresh.end().get()
        #expect(shownTitles() == ["m", "n"])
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

extension CatalogServer {
    /// Answers with a catalog of one volume that is in no series. For a mark on it that is refused the whole catalog is
    /// read again; of a volume in a series, only that series is.
    fileprivate func listTaiyakuBook(_ title: String) {
        self["/api/library/series"] = .feed(#"""
        {"series":[],"unfiled":[{"id":1,"slug":"a","title":"\#(title)","aligned":false,"pages":1,"opens":"raw",
         "unread":true,"editions":[{"key":"raw","label":"Raw","pages":1,"members":1,"missing":0}]}]}
        """#)
    }

    /// Answers with a catalog whose series a crawl counts, because they are in a list of its own that says so.
    func countOPDSSeries(_ names: [String]) {
        listOPDSSeries(names)
        self["/opds"] = .feed(Self.navigation([], links: [("Series", "/series")]))
        self["/series"] = .feed(Self.navigation(names))
    }
}

private extension CatalogServer {
    /// Answers with a catalog of the series of these books, each in a list of its own.
    func listSeries(of books: [Book], below path: String = "") {
        var names: [String] = []
        for name in books.compactMap(\.series) where !names.contains(name) { names.append(name) }
        self["\(path)/opds"] = .feed(Self.navigation([], links: [("Series", "\(path)/series")]))
        self["\(path)/series"] = .feed(Self.navigation([], links: names.map { ($0, "\(path)/series/\($0)") }))
        for name in names {
            let entries = books.filter { $0.series == name }.map { $0.entry(below: path) }
            self["\(path)/series/\(name)"] = .feed(Self.feed(volumes: entries))
        }
    }
}

extension CatalogServer {
    /// Answers with a catalog of two libraries that share a series, and of a book in no series. The first series has two
    /// pages, and a book that only the list of the last one has.
    func listTwoLibraries() {
        self["/opds"] = .feed(Self.feed(volumes: [Book(1, "Single").entry(below: "")], links: [("Libraries", "/libraries")]))
        self["/libraries"] = .feed(Self.navigation([], links: [("Manga", "/libraries/manga"), ("Comics", "/libraries/comics")]))
        for (name, series) in [("manga", ["Alpha", "Shared"]), ("comics", ["Shared", "Beta", "Last"])] {
            self["/libraries/\(name)"] = .feed(Self.navigation([], links: [("Series", "/libraries/\(name)/series")]))
            self["/libraries/\(name)/series"] = .feed(Self.navigation(series))
        }
        func list(_ books: [Book], next: String? = nil) -> Answer {
            .feed(Self.feed(volumes: books.map { $0.entry(below: "") }, next: next))
        }
        self["/series/Alpha"] = list([Book(2, "Volume 1", series: "Alpha")], next: "/series/Alpha?page=2")
        self["/series/Alpha?page=2"] = list([Book(3, "Volume 2", series: "Alpha")])
        self["/series/Shared"] = list([Book(4, "Volume 1", series: "Shared"), Book(5, "Volume 2", series: "Shared")])
        self["/series/Beta"] = list([Book(6, "Volume 1", series: "Beta")])
        self["/series/Last"] = list([Book(7, "Volume 1", series: "Last"), Book(8, "Volume 3", series: "Alpha")])
    }
}

private extension OPDSLibrary {
    /// Holds a batch back while it asks which servers the stored books are on, before it writes anything, until the gate
    /// opens or the batch is cancelled.
    func holdLookupOfServers() async throws -> CatalogServer.Gate {
        let gate = CatalogServer.Gate()
        try await environment.database.dbQueue.write { db in
            db.trace { event in
                let sql = "\(event)".split(whereSeparator: \.isWhitespace).joined(separator: " ")
                if sql.hasPrefix("SELECT v.id, e.id AS editionID FROM") { gate.passUnlessCancelled() }
            }
        }
        return gate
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

    /// Adds a source with the series "c", and reads it.
    func saveAndRead(in environment: AppEnvironment) async throws -> Source {
        list("c")
        let source = try await save(in: environment)
        try await environment.refreshSource(source)
        return source
    }

    func save(in environment: AppEnvironment, existingID: String? = nil) async throws -> Source {
        try await environment.saveSource(
            existingID: existingID, kind: kind, name: "New", baseURL: server.url(kind == .opds ? "/opds" : ""),
            sourceCredentials: nil
        )
    }
}
