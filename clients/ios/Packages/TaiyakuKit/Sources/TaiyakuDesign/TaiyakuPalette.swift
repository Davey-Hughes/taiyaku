import CoreGraphics
import Foundation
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

    /// Reads `#rrggbb`, and nothing shorter, longer or signed.
    public init?(hex: String) {
        let digits = hex.dropFirst()
        guard hex.first == "#",
              digits.utf8.count == 6,
              digits.allSatisfy(\.isHexDigit),
              let value = Int(digits, radix: 16)
        else {
            return nil
        }
        self.init(red: value >> 16, green: (value >> 8) & 0xff, blue: value & 0xff)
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
    public static let hudContentInset: CGFloat = 16
    public static let hudBottomPadding: CGFloat = 12
    public static let sidebarMinWidth: CGFloat = 200
    public static let sidebarIdealWidth: CGFloat = 268
    public static let sidebarMaxWidth: CGFloat = 292
    public static let maxQRViewfinderSide: CGFloat = 240

    public static func bottomFloatMargin(isRegularWidth: Bool) -> CGFloat {
        isRegularWidth ? regularBottomFloatMargin : compactBottomFloatMargin
    }

    /// Distinguishes full iPad-class regular layouts from large iPhones in landscape
    /// (`regular` width × `compact` height), which should retain compact phone chrome.
    public static func usesPadLayout(isRegularWidth: Bool, isRegularHeight: Bool) -> Bool {
        isRegularWidth && isRegularHeight
    }

    /// Computes a square QR scanner viewfinder side that caps at 240pt on roomy screens
    /// and scales down on short landscape phone viewports to stay clear of navigation chrome and hints.
    public static func qrViewfinderSide(for containerSize: CGSize) -> CGFloat {
        guard containerSize.width > 0, containerSize.height > 0 else {
            return 0
        }
        let widthBudget = containerSize.width * 0.65
        let heightBudget = containerSize.height * 0.46
        return min(maxQRViewfinderSide, widthBudget, heightBudget)
    }
}

/// Taiyaku Paper / Ink / Vermilion-Coral color tokens shared across the app and reader.
public enum TaiyakuPalette: Sendable {
    /// Deep warm Ink backdrop (`#15130f`).
    public static let inkRGB = TaiyakuRGB(red: 21, green: 19, blue: 15)
    /// Warm Ink primary text (`#ece4d4`).
    public static let textRGB = TaiyakuRGB(red: 236, green: 228, blue: 212)
    /// Warm muted Ink text (`#c1b6a2`).
    public static let mutedRGB = TaiyakuRGB(red: 193, green: 182, blue: 162)
    /// Subtle Ink hairline / progress rail track (`#3e3932`).
    public static let lineRGB = TaiyakuRGB(red: 62, green: 57, blue: 50)
    /// Ink vermilion-coral accent (`#ff9d88`).
    public static let readerAccentRGB = TaiyakuRGB(red: 255, green: 157, blue: 136)

    public static let ink = inkRGB.color
    public static let text = textRGB.color
    public static let muted = mutedRGB.color
    public static let line = lineRGB.color
    private static let tryColors = TryAppColors(infoDictionary: Bundle.main.infoDictionary)
    /// What views draw with. `readerAccentRGB` stays the contract's value in a try app too.
    public static let readerAccent = readerColor(for: tryColors)
    public static let appAccent = appColor(for: tryColors)

    public static func readerColor(for tryColors: TryAppColors?) -> Color {
        (tryColors?.readerAccent ?? readerAccentRGB).color
    }

    public static func appColor(for tryColors: TryAppColors?) -> Color {
        tryColors?.accent.color ?? Color(red: 0.85, green: 0.34, blue: 0.24)
    }
}

/// Shared editorial visual constants for the Taiyaku iOS interface.
public enum TaiyakuTheme: Sendable {
    public static let coverAspectRatio: CGFloat = 2.0 / 3.0
    public static let coverLongEdges: [Int] = [256, 512, 768]
    /// The reading line on a cover (`readLine` in `docs/contracts/cover-geometry.json`); `readLineTrackMix`
    /// is the percent of the page's colour in its track and edge.
    public static let readLineHeight: CGFloat = 2
    public static let readLineEdge: CGFloat = 1
    public static let readLineMinFill: CGFloat = 4
    public static let readLineTrackMix = 80
    public static let cardCornerRadius: CGFloat = 8
    public static let heroCornerRadius: CGFloat = 12
    public static let accent = TaiyakuPalette.appAccent
    public static let coverBorder = Color.primary.opacity(0.10)
}

public extension TaiyakuTheme {
    /// The smaller words on `offerSurface`, where the system's secondary colour is too pale to read.
    static let offerDetail = Color.primary.opacity(0.7)
}

#if canImport(UIKit)
public extension TaiyakuTheme {
    static let surfaceSecondary = Color(uiColor: .secondarySystemGroupedBackground)
    static let surfaceGrouped = Color(uiColor: .systemGroupedBackground)
    /// Under what tells of the trial and the unlock, so that it is one family and apart from the plain surfaces beside it.
    static let offerSurface = Color(uiColor: UIColor { traits in
        UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
            .mixed(with: UIColor(accent), share: traits.userInterfaceStyle == .dark ? 0.18 : 0.1)
    })
    /// The accent for text on `offerSurface`, on which the accent itself is too pale or too dark to read.
    static let offerLink = Color(uiColor: UIColor { traits in
        let isDark = traits.userInterfaceStyle == .dark
        return UIColor(accent).mixed(with: isDark ? .white : .black, share: isDark ? 0.4 : 0.2)
    })
}

private extension UIColor {
    func mixed(with other: UIColor, share: CGFloat) -> UIColor {
        func channels(_ color: UIColor) -> [CGFloat] {
            var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
            color.getRed(&red, green: &green, blue: &blue, alpha: nil)
            return [red, green, blue]
        }
        let mixed = zip(channels(self), channels(other)).map { $0 * (1 - share) + $1 * share }
        return UIColor(red: mixed[0], green: mixed[1], blue: mixed[2], alpha: 1)
    }
}
#else
public extension TaiyakuTheme {
    static let offerSurface = accent.opacity(0.1)
    static let offerLink = accent
}
#endif
