#if canImport(UIKit)
import Testing
import TestSupport
@testable import AppUI

/// Several volumes at once on the page of a series: downloading those of a server, and deleting imported ones.
///
/// The menu of one volume opens by a long press, which cannot be made here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SeriesDownloadTests {
    @Test("Download All queues every volume, and Unread only those that are not finished", arguments: [
        ("Download All", ["Harbour 1 ja", "Harbour 2 ja", "Harbour 3 ja"]),
        ("Unread", ["Harbour 1 ja", "Harbour 3 ja"]),
    ])
    func downloadsQueue(button: String, queued: [String]) async throws {
        let shelf = try DownloadShelf((1...3).map { .init(series: "Harbour", number: $0, isFinished: $0 == 2) })
        let screen = try shelf.screen(ofSeries: "Harbour")
        defer { screen.close() }

        await screen.expectToShow("2 unread")
        try await screen.press(button)
        #expect(shelf.active == queued)
    }

    @Test("Where volumes have several editions, Download All asks which, and takes the only one of the others")
    func downloadAllAsksWhichEditions() async throws {
        let shelf = try DownloadShelf([
            .init(series: "Harbour", number: 1, editions: ["ja", "en"]),
            .init(series: "Harbour", number: 2, editions: ["ja", "en"]),
            .init(series: "Harbour", number: 3, editions: ["fr"]),
        ])
        let screen = try shelf.screen(ofSeries: "Harbour")
        defer { screen.close() }

        try await screen.press("Download All")
        await screen.expectToShow("Japanese, Default, Available in 2 volumes")
        #expect(shelf.active.isEmpty)
        try await screen.press("English")
        try await screen.press("Japanese")
        try await screen.pressBarButton("Download")

        await screen.expectGone("Available Editions", beside: "Download All")
        #expect(shelf.active == ["Harbour 1 en", "Harbour 2 en", "Harbour 3 fr"])
    }

    @Test(
        "Deleting two of three imported volumes leaves the third, and Cancel leaves all three",
        arguments: ["Delete", "Cancel"]
    )
    func deletingImports(answer: String) async throws {
        let shelf = try await ImportShelf((1...3).map { .comic("Harbour", pages: $0) })
        let screen = try shelf.screen(ofSeries: "Harbour")
        defer { screen.close() }

        try await screen.pressBarButton("Select")
        for number in [1, 3] { try await screen.press("Vol. \(number)") }
        try await screen.press("Delete Selected (2)")
        try await screen.waitForQuestion()
        #expect(screen.alert?.title == "Delete 2 Local Imports?")
        try await screen.answer(answer)

        await screen.expectToShow(answer == "Delete" ? "1 volume" : "3 volumes")
        let left = answer == "Delete" ? [shelf.volumes[1]] : shelf.volumes
        #expect(try shelf.stored == left)
        #expect(shelf.withFiles == left)
        #expect(shelf.withDirectories == left)
    }
}
#endif
