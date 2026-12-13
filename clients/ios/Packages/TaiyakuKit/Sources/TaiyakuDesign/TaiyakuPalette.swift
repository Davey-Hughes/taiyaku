import CoreGraphics
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Integer sRGB channels (0...255) for unit-testing palette token fidelity.
public struct TaiyakuRGB: Sendable, Equatable {
    public let red: Int
    public let green: Int
    public let blue: Int

    public init(red: Int, green: Int, blue: Int) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// Converts these 8-bit sRGB channels into a `SwiftUI.Color`.
    public var color: Color {
        Color(
            red: Double(red) / 255.0,
            green: Double(green) / 255.0,
            blue: Double(blue) / 255.0
        )
    }
}

/// Shared floating chrome spacing and concentric corner geometry for iPad and iPhone layouts.
public enum TaiyakuChromeMetrics: Sendable {
    public static let horizontalFloatMargin: CGFloat = 14
    public static let regularBottomFloatMargin: CGFloat = 12
    public static let compactBottomFloatMargin: CGFloat = 20
    public static let hudCornerRadius: CGFloat = 24

    public static func bottomFloatMargin(isRegularWidth: Bool) -> CGFloat {
        isRegularWidth ? regularBottomFloatMargin : compactBottomFloatMargin
    }
}

/// Taiyaku Paper / Ink / Vermilion-Coral color tokens shared across the app and reader.
public enum TaiyakuPalette: Sendable {
    /// Deep warm Ink backdrop (`#15130f`).
    public static let inkRGB = TaiyakuRGB(red: 21, green: 19, blue: 15)
    /// Warm Ink primary text (`#ece4d4`).
    public static let textRGB = TaiyakuRGB(red: 236, green: 228, blue: 212)
    /// Warm muted reader caption text (`#a69b87`).
    public static let mutedRGB = TaiyakuRGB(red: 166, green: 155, blue: 135)
    /// Subtle hairline / progress rail track (`#35312a`).
    public static let lineRGB = TaiyakuRGB(red: 53, green: 49, blue: 42)
    /// Reader vermilion-coral accent (`#e8715a`).
    public static let readerAccentRGB = TaiyakuRGB(red: 232, green: 113, blue: 90)

    public static let ink = inkRGB.color
    public static let text = textRGB.color
    public static let muted = mutedRGB.color
    public static let line = lineRGB.color
    public static let readerAccent = readerAccentRGB.color
    public static let appAccent = Color(red: 0.85, green: 0.34, blue: 0.24)
}

#if canImport(UIKit)
/// Shared editorial visual constants for the Taiyaku iOS interface.
public enum TaiyakuTheme: Sendable {
    public static let coverAspectRatio: CGFloat = 2.0 / 3.0
    public static let cardCornerRadius: CGFloat = 8
    public static let heroCornerRadius: CGFloat = 12
    public static let accent = TaiyakuPalette.appAccent
    public static let surfaceSecondary = Color(uiColor: .secondarySystemGroupedBackground)
    public static let surfaceGrouped = Color(uiColor: .systemGroupedBackground)
    public static let coverBorder = Color.primary.opacity(0.10)
}
#endif
