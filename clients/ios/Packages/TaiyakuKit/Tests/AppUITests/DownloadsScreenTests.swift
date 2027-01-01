#if canImport(UIKit)
import CoreModels
import Foundation
import Testing
import TestSupport
@testable import AppUI

/// The screen of the downloads, worked by the words on it.
///
/// The swipe that deletes one row cannot be made here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct DownloadsScreenTests {
    @Test("Deleting two of three downloads asks first and leaves the third")
    func deletingSomeLeavesTheRest() async throws {
        let shelf = try DownloadShelf((1...3).map { .init(series: "Harbour", number: $0, onDevice: ["ja"]) })
        let screen = shelf.downloadsScreen()
        defer { screen.close() }

        try await askToDelete(["Harbour 1", "Harbour 3"], on: screen)
        #expect(screen.alert?.title == "Delete 2 Downloads?")
        #expect(shelf.files == ["Harbour 1 ja", "Harbour 2 ja", "Harbour 3 ja"])
        try await screen.answer("Delete")

        #expect(shelf.files == ["Harbour 2 ja"])
        #expect(try shelf.finished == ["Harbour 2 ja"])
        await screen.expectGone("Harbour 1", beside: "Harbour 2")
        #expect(!screen.labels().contains { $0.hasPrefix("Harbour 3") })
    }

    enum Question: CaseIterable, Sendable { case selected, wholeSeries }

    @Test("Cancel in the question deletes nothing", arguments: Question.allCases)
    func cancelDeletesNothing(question: Question) async throws {
        let shelf = try DownloadShelf((1...3).map { .init(series: "Harbour", number: $0, onDevice: ["ja"]) })
        let screen = shelf.downloadsScreen()
        defer { screen.close() }

        switch question {
        case .selected: try await askToDelete(["Harbour 1", "Harbour 3"], on: screen)
        case .wholeSeries:
            try await screen.press("Delete All")
            try await screen.waitForQuestion()
        }
        try await screen.answer("Cancel")

        await screen.expectToShow("Harbour 1")
        #expect(shelf.files == ["Harbour 1 ja", "Harbour 2 ja", "Harbour 3 ja"])
        #expect(try shelf.finished == ["Harbour 1 ja", "Harbour 2 ja", "Harbour 3 ja"])
    }

    @Test("Delete All on a series says what it deletes and leaves the other series")
    func deleteAllLeavesTheOtherSeries() async throws {
        let shelf = try DownloadShelf([
            .init(series: "Attic", number: 1, onDevice: ["ja"]), .init(series: "Attic", number: 2, onDevice: ["ja"]),
            .init(series: "Harbour", number: 1, onDevice: ["ja"]),
        ])
        let screen = shelf.downloadsScreen()
        defer { screen.close() }

        // The series are in alphabetical order, so the first of the two buttons is that of Attic.
        try await screen.waitFor("Harbour 1")
        try await screen.press("Delete All")
        try await screen.waitForQuestion()
        let files = "2 offline files (\(TaiyakuFormatters.byteCount(3_000)))"
        #expect(screen.alert?.message == "Remove \(files) for Attic? Your reading progress will be kept.")
        try await screen.answer("Delete All")

        #expect(shelf.files == ["Harbour 1 ja"])
        #expect(try shelf.finished == ["Harbour 1 ja"])
        await screen.expectGone("Attic", beside: "Harbour 1")
    }

    @Test("Pause, Resume, Retry and Cancel each do their own thing")
    func buttonsOfARunningDownload() async throws {
        let shelf = try DownloadShelf([
            .init(series: "Attic", number: 1), .init(series: "Harbour", number: 1, onDevice: ["ja"]),
        ])
        let store = shelf.environment.catalogStore
        let volume = try #require(try store.fetchVolume(id: "shelf:vol:Attic 1", includeEPUB: true))
        try shelf.environment.enqueueDownload(volume: volume, editions: volume.editions)
        let running = DownloadState.downloading(bytesReceived: 0, totalBytes: nil)
        #expect(shelf.state(of: "Attic 1 ja") == running)
        let screen = shelf.downloadsScreen()
        defer { screen.close() }

        try await screen.press("Pause Download")
        #expect(shelf.state(of: "Attic 1 ja") == .paused)
        #expect(shelf.transport.started.count == 1)

        try await screen.press("Resume Download")
        #expect(shelf.state(of: "Attic 1 ja") == running)
        #expect(shelf.transport.started.count == 2)
        // It goes on where it stopped.
        #expect(shelf.transport.started.last?.resumeData != nil)

        shelf.transport.fail(shelf.id(of: "Attic 1 ja"))
        await screen.expectToShow("No route to host")
        try await screen.press("Retry Download")
        #expect(shelf.state(of: "Attic 1 ja") == running)
        #expect(shelf.transport.started.count == 3)
        #expect(shelf.transport.started.last?.resumeData == nil)

        try await screen.press("Cancel Download")
        #expect(shelf.state(of: "Attic 1 ja") == .remote)
        await screen.expectGone("Cancel Download", beside: "Harbour 1")
        #expect(shelf.transport.started.count == 3)
        #expect(shelf.files == ["Harbour 1 ja"])
    }

    @Test("A downloaded row opens its edition")
    func rowOpensItsEdition() async throws {
        let shelf = try DownloadShelf([.init(series: "Harbour", number: 1, editions: ["ja", "en"], onDevice: ["en"])])
        let screen = shelf.downloadsScreen()
        defer { screen.close() }

        try await screen.press("Harbour 1")
        let session = shelf.environment.activeReaderSession
        #expect(session?.volume.title == "Harbour 1")
        #expect(session?.initialEditionKey == "en")
    }

    /// Ticks the volumes, and returns once the app asks whether to delete them.
    private func askToDelete(_ volumes: [String], on screen: HostedScreen) async throws {
        try await screen.pressBarButton("Select")
        for volume in volumes { try await screen.press(volume) }
        try await screen.press("Delete Selected (\(volumes.count))")
        try await screen.waitForQuestion()
    }
}
#endif
