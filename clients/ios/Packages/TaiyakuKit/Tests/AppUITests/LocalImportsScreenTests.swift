#if canImport(UIKit)
import Testing
import TestSupport
@testable import AppUI

/// The screen that lists what was imported from files.
///
/// Its long-press menu and its swipe action cannot be worked here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct LocalImportsScreenTests {
    @Test(
        "Deleting two selected imports of three asks about two and leaves the third, and Cancel leaves all three",
        arguments: ["Delete", "Cancel"]
    )
    func deletingSelected(answer: String) async throws {
        let shelf = try await Self.shelf()
        try shelf.savePlaces()
        let screen = try shelf.importsScreen()
        defer { screen.close() }

        try await screen.pressBarButton("Select")
        for title in ["Atlas", "Moon"] { try await screen.press(title) }
        try await screen.press("Delete Selected (2)")
        try await screen.waitForQuestion()
        #expect(screen.alert?.title == "Delete 2 Local Imports?")
        try await screen.answer(answer)

        await screen.expectToShow(answer == "Delete" ? "1 item" : "3 items")
        let left = answer == "Delete" ? [shelf.volumes[1]] : shelf.volumes
        #expect(try shelf.stored == left)
        #expect(try shelf.withPlaces == left)
        #expect(shelf.withFiles == left)
        #expect(shelf.withDirectories == left)
        #expect(Self.titles(on: screen) == (answer == "Delete" ? ["Harbour"] : ["Atlas", "Harbour", "Moon"]))
    }

    @Test("A tap opens an import, and while selecting it only ticks it")
    func tapping() async throws {
        let shelf = try await Self.shelf()
        let screen = try shelf.importsScreen()
        defer { screen.close() }

        try await screen.press("Harbour")
        #expect(shelf.environment.activeReaderSession?.volume.id == shelf.volumes[1])
        shelf.environment.activeReaderSession = nil

        try await screen.pressBarButton("Select")
        await screen.expectToShow("Delete Selected (0)")
        #expect(screen.element("Harbour")?.accessibilityValue == "Not selected")
        try await screen.press("Harbour")
        await screen.expectToShow("Delete Selected (1)")
        #expect(screen.element("Harbour")?.accessibilityValue == "Selected")
        #expect(screen.element("Atlas")?.accessibilityValue == "Not selected")
        #expect(shelf.environment.activeReaderSession == nil)
    }

    @Test("An import that is deleted elsewhere leaves the list and the selection")
    func deletedElsewhere() async throws {
        let shelf = try await Self.shelf()
        let screen = try shelf.importsScreen()
        defer { screen.close() }

        try await screen.pressBarButton("Select")
        for title in ["Atlas", "Moon"] { try await screen.press(title) }
        await screen.expectToShow("Delete Selected (2)")
        try shelf.environment.deleteLocalImports(volumeIDs: [shelf.volumes[0]])

        await screen.expectGone("Atlas", beside: "Delete Selected")
        #expect(Self.titles(on: screen) == ["Harbour", "Moon"])
        await screen.expectToShow("Delete Selected (1)")
        #expect(screen.element("Moon")?.accessibilityValue == "Selected")
    }

    @Test("Each import shows its format, and a comic its pages, a book its author")
    func formats() async throws {
        let shelf = try await Self.shelf()
        let screen = try shelf.importsScreen()
        defer { screen.close() }

        for (title, details) in [("Atlas", "CBZ, 1 page"), ("Harbour", "CBZ, 2 pages"), ("Moon", "EPUB, Mika Hart")] {
            await screen.expectToShow(title)
            let row = screen.element(title)?.accessibilityLabel ?? ""
            // More words may stand between: without a picture the cover has the title too.
            #expect(row.contains(", \(details), "))
        }
    }

    private static func shelf() async throws -> ImportShelf {
        try await ImportShelf([
            .comic("Atlas", pages: 1), .comic("Harbour", pages: 2), .book("Moon", author: "Mika Hart"),
        ])
    }

    /// Which of the three imports have a row.
    private static func titles(on screen: HostedScreen) -> [String] {
        ["Atlas", "Harbour", "Moon"].filter { screen.element($0) != nil }
    }
}
#endif
