import Foundation
import Testing
@testable import AppUI
import CoreModels

/// When the screen stays on during a refresh of an OPDS source.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct ScreenAwakeTests {
    @Test("The screen is told only when the first reason comes and the last one goes")
    func changesAlone() {
        var calls: [Bool] = []
        let screenAwake = ScreenAwake { calls.append($0) }
        screenAwake.set(.refresh, holds: false)
        screenAwake.set(.refresh, holds: true)
        screenAwake.set(.refresh, holds: true)
        #expect(screenAwake.reasons == [.refresh])
        screenAwake.set(.refresh, holds: false)
        screenAwake.set(.refresh, holds: false)
        #expect(screenAwake.reasons == [])
        #expect(calls == [true, false])
    }

    @Test("A refresh that a person asked for keeps the screen on until it ends", arguments: [false, true])
    func askedFor(refreshesAll: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        var calls: [Bool] = []
        environment.screenAwake = ScreenAwake { calls.append($0) }
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay {
            if refreshesAll {
                await environment.refreshAllSources()
            } else {
                try await library.refresh()
            }
        }
        await gate.reached()
        #expect(environment.screenAwake.reasons == [.refresh])

        gate.open()
        try await refresh.end().get()
        #expect(environment.screenAwake.reasons == [])
        #expect(calls == [true, false])
    }

    @Test("An automatic refresh lets the screen go off, until a person asks for it too", arguments: [false, true])
    func automatic(refreshesAll: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let automatic = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded() }
        await gate.reached()
        #expect(environment.screenAwake.reasons == [])

        // A refresh of all joins the one under way without starting anything for the source.
        let asked = RefreshUnderWay {
            if refreshesAll {
                await environment.refreshAllSources()
            } else {
                try await library.refresh()
            }
        }
        try await eventually("The screen can go off") { environment.screenAwake.reasons == [.refresh] }
        gate.open()
        for refresh in [automatic, asked] { try await refresh.end().get() }
        #expect(environment.screenAwake.reasons == [])
    }

    @Test("A refresh that fails lets the screen go off")
    func failure() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.server["/opds"] = .status(500)
        let gate = library.server.hold("/opds")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()
        #expect(environment.screenAwake.reasons == [.refresh])

        gate.open()
        let result = try await refresh.end()
        #expect(throws: (any Error).self) { try result.get() }
        #expect(environment.screenAwake.reasons == [])
    }

    @Test("The refresh that follows an edit keeps the screen on until it ends")
    func edit() async throws {
        let library = try await OPDSLibrary()
        let (environment, newServer) = (library.environment, CatalogServer())
        library.serveSeries(["old"])
        newServer["/opds"] = .feed(CatalogServer.navigation(["new"]))
        newServer["/series/new"] = .feed(CatalogServer.volumes(["new-1"]))
        let gate = library.server.hold("/series/old")
        let old = RefreshUnderWay { try await library.refresh() }
        await gate.reached()

        let edited = try await environment.saveSource(
            existingID: library.source.id, kind: .opds, name: "Komga", baseURL: newServer.url("/opds"),
            sourceCredentials: .basic(username: "new", password: "new")
        )
        #expect(environment.screenAwake.reasons == [])
        #expect(environment.opdsRefreshesAskedFor == [])
        let newGate = newServer.hold("/series/new")
        let new = RefreshUnderWay { await environment.refreshSourceReportingError(edited) }
        await newGate.reached()
        #expect(environment.screenAwake.reasons == [.refresh])

        // The old refresh ends while the new one is under way, and takes nothing from it.
        gate.open()
        let result = try await old.end()
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(environment.screenAwake.reasons == [.refresh])
        newGate.open()
        try await new.end().get()
        #expect(environment.screenAwake.reasons == [])
    }

    @Test("A source that is deleted during its refresh lets the screen go off")
    func deletion() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()

        try environment.deleteSource(library.source)
        #expect(environment.screenAwake.reasons == [])
        #expect(environment.opdsRefreshesAskedFor == [])
        gate.open()
        _ = try await refresh.end()
    }

    @Test("A refresh that waits for the app lets the screen go off, and keeps it on again after the return")
    func background() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        var calls: [Bool] = []
        environment.screenAwake = ScreenAwake { calls.append($0) }
        library.serveSeries(["a"])
        library.server.dropRequests(for: "/series/a", count: 1)
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay { try await library.refresh() }
        await gate.reached()

        environment.didEnterBackground()
        #expect(environment.screenAwake.reasons == [])
        gate.open()
        try await library.waitsForTheApp()
        #expect(environment.screenAwake.reasons == [])

        let secondGate = library.server.hold("/series/a")
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation() }
        await secondGate.reached()
        #expect(environment.screenAwake.reasons == [.refresh])
        secondGate.open()
        for activation in [refresh, onReturn] { try await activation.end().get() }
        #expect(environment.screenAwake.reasons == [])
        #expect(calls == [true, false, true, false])
    }

    @Test("The screen stays on until the refresh of the last source ends")
    func twoSources() async throws {
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        var calls: [Bool] = []
        environment.screenAwake = ScreenAwake { calls.append($0) }
        library.serveSeries(["a"])
        other["/opds"] = .feed(CatalogServer.volumes(["other"]))
        let source = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let (gate, otherGate) = (library.server.hold("/series/a"), other.hold("/opds"))
        let refresh = RefreshUnderWay { await environment.refreshAllSources() }
        await gate.reached()
        await otherGate.reached()

        gate.open()
        try await eventually("The first source is not refreshed") {
            environment.opdsRefreshesAskedFor == [source.id]
        }
        #expect(environment.screenAwake.reasons == [.refresh])
        otherGate.open()
        try await refresh.end().get()
        #expect(environment.screenAwake.reasons == [])
        #expect(calls == [true, false])
    }

    @Test("A refresh of all asks for no source that the run under way does not read again")
    func finishedInTheRunUnderWay() async throws {
        let library = try await OPDSLibrary()
        let (environment, other) = (library.environment, CatalogServer())
        library.serveSeries(["a"])
        other["/opds"] = .feed(CatalogServer.volumes(["other"]))
        let source = try await environment.saveSource(
            kind: .opds, name: "Other", baseURL: other.url("/opds"), sourceCredentials: nil
        )
        let gate = other.hold("/opds")
        let automatic = RefreshUnderWay { await environment.refreshOnForegroundIfNeeded() }
        await gate.reached()
        try await eventually("The first source is not refreshed") { library.seriesTitles == ["a"] }

        let asked = RefreshUnderWay { await environment.refreshAllSources() }
        try await eventually("The refresh is not asked for") {
            environment.opdsRefreshesAskedFor.contains(source.id)
        }
        gate.open()
        for refresh in [automatic, asked] { try await refresh.end().get() }
        #expect(environment.opdsRefreshesAskedFor == [])

        let nextGate = library.server.hold("/series/a")
        let next = RefreshUnderWay {
            await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(86_400))
        }
        await nextGate.reached()
        #expect(environment.screenAwake.reasons == [])
        nextGate.open()
        try await next.end().get()
    }

    @Test(
        "A refresh whose save failed after the app left keeps the screen on while it is done again",
        arguments: [false, true]
    )
    func failedSaveInTheBackground(refreshesAll: Bool) async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        library.serveSeries(["a"])
        let gate = library.server.hold("/series/a")
        let refresh = RefreshUnderWay {
            if refreshesAll {
                await environment.refreshAllSources()
            } else {
                await environment.refreshSourceReportingError(library.source)
            }
        }
        await gate.reached()
        try await library.failSaves(true)
        environment.didEnterBackground()
        gate.open()
        try await refresh.end().get()
        #expect(environment.screenAwake.reasons == [])

        try await library.failSaves(false)
        let secondGate = library.server.hold("/series/a")
        let onReturn = RefreshUnderWay { await environment.handleForegroundActivation() }
        await secondGate.reached()
        #expect(environment.screenAwake.reasons == [.refresh])
        secondGate.open()
        try await onReturn.end().get()
        #expect(library.seriesTitles == ["a"])
        #expect(environment.screenAwake.reasons == [])
        #expect(environment.opdsRefreshesAskedFor == [])
    }
}
