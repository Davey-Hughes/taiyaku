import SwiftUI
import TaiyakuDesign
import Testing

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct SteadyTextFieldHeightTests {
    /// A search field's row: with text in it there is a clear button, which is higher than the text.
    private struct Row: View {
        let text: String

        var body: some View {
            HStack {
                TextField("Search", text: .constant(text))
                if !text.isEmpty {
                    Color.red.frame(width: 30, height: 30)
                }
            }
            .frame(width: 200)
        }
    }

    /// At the default text size, where a line of body text is 22 points high.
    private func height(of view: some View) throws -> Int {
        let renderer = ImageRenderer(content: view.environment(\.dynamicTypeSize, .large))
        renderer.scale = 1
        return try #require(renderer.cgImage).height
    }

    @Test func aRowWithATextFieldDoesNotJumpWhenTheFirstLetterBringsAClearButton() throws {
        try #require(try height(of: Row(text: "")) < height(of: Row(text: "a")))
        #expect(try height(of: Row(text: "").steadyTextFieldHeight()) == 22)
        #expect(try height(of: Row(text: "a").steadyTextFieldHeight()) == 22)
    }
}
