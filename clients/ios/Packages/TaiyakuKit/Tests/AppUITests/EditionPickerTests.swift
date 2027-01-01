#if canImport(UIKit)
import SwiftUI
import Testing
import TestSupport
@testable import AppUI

/// The sheet in which a volume's editions are ticked for a download, or one of them is chosen for reading.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct EditionPickerTests {
    @Test("The picker downloads the ticked editions in the order of its list, and closes")
    func downloadsTheTicked() async throws {
        let picked = Picked()
        let screen = HostedScreen(PageWithPicker(mode: .download, picked: picked))
        defer { screen.close() }

        // The default edition is ticked from the start. The order of the taps is not that of the list.
        try await screen.press("French")
        try await screen.press("German")
        try await screen.pressBarButton("Download (3)")

        #expect(picked.downloads == [["de", "ja", "fr"]])
        #expect(picked.forReading.isEmpty)
        await expectClosed(screen)
    }

    @Test("The edition that is chosen for reading is the one that opens, and the picker closes")
    func opensTheChosen() async throws {
        let picked = Picked()
        let screen = HostedScreen(PageWithPicker(mode: .openReader(activeEditionKey: "ja"), picked: picked))
        defer { screen.close() }

        try await screen.press("French")

        #expect(picked.forReading == ["fr"])
        #expect(picked.downloads.isEmpty)
        await expectClosed(screen)
    }

    private func expectClosed(_ screen: HostedScreen, sourceLocation: SourceLocation = #_sourceLocation) async {
        await screen.expectGone("Available Editions", beside: PageWithPicker.words, sourceLocation: sourceLocation)
    }
}

/// What the picker told the page that it stands on.
@MainActor
private final class Picked {
    var downloads: [[String]] = []
    var forReading: [String] = []
}

private struct PageWithPicker: View {
    static let words = "The page below"

    let mode: EditionPickerSheet.Mode
    let picked: Picked
    @State private var isPicking = true

    var body: some View {
        Text(Self.words).sheet(isPresented: $isPicking) {
            EditionPickerSheet(
                title: "Harbour 1",
                options: [
                    EditionPickerOption(key: "de", label: "German"),
                    EditionPickerOption(key: "en", label: "English"),
                    EditionPickerOption(key: "ja", label: "Japanese", isDefault: true),
                    EditionPickerOption(key: "fr", label: "French"),
                ],
                mode: mode,
                onConfirmDownload: { picked.downloads.append($0) },
                onSelectForReader: { picked.forReading.append($0) }
            )
        }
    }
}
#endif
