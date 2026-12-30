import CoreText
import Foundation
import Testing
@testable import CoreModels

@Suite(.timeLimit(.minutes(1)))
struct BookReaderPreferencesEdgeTests {
    private func hex(_ color: (r: Double, g: Double, b: Double)) -> String {
        let parts = [color.r, color.g, color.b].map { Int(($0 * 255).rounded()) }
        return String(format: "#%02X%02X%02X", parts[0], parts[1], parts[2])
    }

    /// The app paints its own views with the numbers and the page with the hex strings.
    @Test(arguments: BookTheme.allCases)
    func theAppAndThePageShowAThemeInTheSameColors(theme: BookTheme) {
        #expect(hex(theme.backgroundRGB) == theme.backgroundHex)
        #expect(hex(theme.textRGB) == theme.textHex)
        #expect(hex(theme.mutedTextRGB) == theme.mutedTextHex)
    }

    /// A quoted name at the head of the CSS list is a font by name, the others are the system's own.
    @Test func theFontPickerPreviewsTheFontThatThePageUses() throws {
        let named = BookFontFamily.allCases.filter { $0.cssFontFamily?.hasPrefix("\"") == true }
        let others = Set(BookFontFamily.allCases).subtracting(named)
        #expect(others == [.publisher, .newYork, .sanFrancisco, .sfMono])
        for font in named {
            let first = try #require(font.cssFontFamily?.split(separator: "\"").first.map(String.init))
            let preview = try #require(font.previewFontName, "\(font)")
            // Core Text answers with another font when it has none of the name.
            let created = CTFontCreateWithName(preview as CFString, 17, nil)
            #expect(CTFontCopyPostScriptName(created) as String == preview, "\(preview) is not installed")
            #expect(CTFontCopyFamilyName(created) as String == first)
        }
    }

    private func expectDistinct<Option: CaseIterable & Identifiable>(_ label: (Option) -> String) {
        let options = Array(Option.allCases)
        #expect(Set(options.map(\.id)).count == options.count, "ids of \(Option.self)")
        #expect(Set(options.map(label)).count == options.count, "labels of \(Option.self)")
    }

    @Test func noTwoChoicesOfAReaderSettingLookTheSame() {
        expectDistinct { (option: BookTheme) in option.displayName }
        expectDistinct { (option: BookFontFamily) in option.displayName }
        expectDistinct { (option: BookMarginSize) in option.displayName }
        expectDistinct { (option: BookTextAlignment) in option.displayName }
        expectDistinct { (option: BookPageTransition) in option.displayName }
        expectDistinct { (option: BookLayoutMode) in option.displayName }
        expectDistinct { (option: BookWritingDirection) in option.displayName }
        expectDistinct { (option: BookEditionViewMode) in option.displayName }
    }
}
