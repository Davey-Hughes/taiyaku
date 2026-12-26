import Foundation

/// Curated color palettes for comfortable ebook reading across daylight, warm paper, and dark environments.
public enum BookTheme: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case paper
    case warmPaper
    case sepia
    case sage
    case slate
    case dusk
    case midnight
    case oledBlack

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .paper: return "Paper"
        case .warmPaper: return "Warm"
        case .sepia: return "Sepia"
        case .sage: return "Sage"
        case .slate: return "Slate"
        case .dusk: return "Dusk"
        case .midnight: return "Midnight"
        case .oledBlack: return "Black"
        }
    }

    /// Whether this theme uses dark chrome and light status bar content.
    public var isDark: Bool {
        switch self {
        case .paper, .warmPaper, .sepia, .sage, .slate:
            return false
        case .dusk, .midnight, .oledBlack:
            return true
        }
    }

    public var backgroundHex: String {
        switch self {
        case .paper: return "#FFFFFF"
        case .warmPaper: return "#FBF8F1"
        case .sepia: return "#F4ECD8"
        case .sage: return "#EBF2EA"
        case .slate: return "#E8EAED"
        case .dusk: return "#1E222A"
        case .midnight: return "#171614"
        case .oledBlack: return "#000000"
        }
    }

    public var textHex: String {
        switch self {
        case .paper: return "#1A1A1A"
        case .warmPaper: return "#26211C"
        case .sepia: return "#3B2E1E"
        case .sage: return "#1F2D22"
        case .slate: return "#1F2328"
        case .dusk: return "#D8DEE9"
        case .midnight: return "#D6CFC2"
        case .oledBlack: return "#CFCFCF"
        }
    }

    public var mutedTextHex: String {
        switch self {
        case .paper: return "#6B7280"
        case .warmPaper: return "#786E62"
        case .sepia: return "#7A654D"
        case .sage: return "#556B59"
        case .slate: return "#57606A"
        case .dusk: return "#8B95A7"
        case .midnight: return "#8E867A"
        case .oledBlack: return "#8A8A8A"
        }
    }

    public var linkHex: String {
        switch self {
        case .paper: return "#2563EB"
        case .warmPaper: return "#8C5319"
        case .sepia: return "#8A4F1D"
        case .sage: return "#2D6A4F"
        case .slate: return "#1D4ED8"
        case .dusk: return "#7AA2F7"
        case .midnight: return "#D4A373"
        case .oledBlack: return "#60A5FA"
        }
    }

    /// Subtle surface hex for blockquotes, code blocks, and dividers.
    public var subtleSurfaceHex: String {
        switch self {
        case .paper: return "#F3F4F6"
        case .warmPaper: return "#F2ECE0"
        case .sepia: return "#EADEC2"
        case .sage: return "#DDE8DC"
        case .slate: return "#DCE0E5"
        case .dusk: return "#282D37"
        case .midnight: return "#22201D"
        case .oledBlack: return "#141414"
        }
    }

    public var backgroundRGB: (r: Double, g: Double, b: Double) {
        Self.parseHex(backgroundHex)
    }

    public var textRGB: (r: Double, g: Double, b: Double) {
        Self.parseHex(textHex)
    }

    public var mutedTextRGB: (r: Double, g: Double, b: Double) {
        Self.parseHex(mutedTextHex)
    }

    private static func parseHex(_ hex: String) -> (r: Double, g: Double, b: Double) {
        let cleaned = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return (1, 1, 1)
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }
}

/// Curated iOS-native typography families for ebook reading.
public enum BookFontFamily: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case publisher
    case iowanOldStyle
    case palatino
    case baskerville
    case charter
    case georgia
    case newYork
    case sanFrancisco
    case avenirNext
    case verdana
    case hiraginoMincho
    case hiraginoSans
    case sfMono

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .publisher: return "Publisher Default"
        case .iowanOldStyle: return "Iowan Old Style"
        case .palatino: return "Palatino"
        case .baskerville: return "Baskerville"
        case .charter: return "Charter"
        case .georgia: return "Georgia"
        case .newYork: return "New York"
        case .sanFrancisco: return "San Francisco"
        case .avenirNext: return "Avenir Next"
        case .verdana: return "Verdana"
        case .hiraginoMincho: return "Hiragino Mincho"
        case .hiraginoSans: return "Hiragino Sans"
        case .sfMono: return "SF Mono"
        }
    }

    /// Short category label for grouping or subtitle display.
    public var categoryLabel: String {
        switch self {
        case .publisher: return "Book CSS"
        case .iowanOldStyle, .palatino, .baskerville, .charter, .georgia, .newYork:
            return "Serif"
        case .sanFrancisco, .avenirNext, .verdana:
            return "Sans-Serif"
        case .hiraginoMincho:
            return "Japanese Serif"
        case .hiraginoSans:
            return "Japanese Sans"
        case .sfMono:
            return "Monospace"
        }
    }

    /// CSS `font-family` stack, or `nil` for `.publisher` to respect the EPUB's own typography.
    public var cssFontFamily: String? {
        switch self {
        case .publisher:
            return nil
        case .iowanOldStyle:
            return "\"Iowan Old Style\", \"Palatino\", Georgia, serif"
        case .palatino:
            return "\"Palatino\", \"Palatino Linotype\", Georgia, serif"
        case .baskerville:
            return "\"Baskerville\", Georgia, serif"
        case .charter:
            return "\"Charter\", Georgia, serif"
        case .georgia:
            return "\"Georgia\", serif"
        case .newYork:
            return "ui-serif, \"New York\", Georgia, serif"
        case .sanFrancisco:
            return "-apple-system, ui-sans-serif, sans-serif"
        case .avenirNext:
            return "\"Avenir Next\", -apple-system, sans-serif"
        case .verdana:
            return "\"Verdana\", -apple-system, sans-serif"
        case .hiraginoMincho:
            return "\"Hiragino Mincho ProN\", \"YuMincho\", serif"
        case .hiraginoSans:
            return "\"Hiragino Sans\", \"Hiragino Kaku Gothic ProN\", sans-serif"
        case .sfMono:
            return "ui-monospace, \"SF Mono\", Menlo, monospace"
        }
    }

    /// UIFont/SwiftUI custom font postscript/family name for live picker previews.
    public var previewFontName: String? {
        switch self {
        case .publisher, .newYork, .sanFrancisco, .sfMono:
            return nil
        case .iowanOldStyle: return "IowanOldStyle-Roman"
        case .palatino: return "Palatino-Roman"
        case .baskerville: return "Baskerville"
        case .charter: return "Charter-Roman"
        case .georgia: return "Georgia"
        case .avenirNext: return "AvenirNext-Regular"
        case .verdana: return "Verdana"
        case .hiraginoMincho: return "HiraMinProN-W3"
        case .hiraginoSans: return "HiraginoSans-W3"
        }
    }
}

/// Horizontal margin preset for ebook text columns.
public enum BookMarginSize: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case compact
    case normal
    case wide
    case extraWide

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .compact: return "Compact"
        case .normal: return "Normal"
        case .wide: return "Wide"
        case .extraWide: return "Extra Wide"
        }
    }

    /// Horizontal padding in CSS pixels on each side of a page column.
    public var horizontalPaddingPX: Int {
        switch self {
        case .compact: return 14
        case .normal: return 24
        case .wide: return 38
        case .extraWide: return 54
        }
    }
}

/// Paragraph alignment override for ebook text.
public enum BookTextAlignment: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case publisher
    case leading
    case justified

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .publisher: return "Auto"
        case .leading: return "Left"
        case .justified: return "Justified"
        }
    }
}

/// Page turn transition style in paged ebook mode.
public enum BookPageTransition: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case slide
    case fade
    case instant

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .slide: return "Slide"
        case .fade: return "Fade"
        case .instant: return "Instant"
        }
    }
}

/// Reading layout mode for reflowable EPUBs.
public enum BookLayoutMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case paged
    case scroll

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .paged: return "Paged"
        case .scroll: return "Scroll"
        }
    }
}

/// Writing direction override for Japanese EPUB rendering.
public enum BookWritingDirection: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case auto
    case horizontal
    case vertical

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto"
        case .horizontal: return "Horizontal"
        case .vertical: return "Vertical"
        }
    }

    /// Resolves whether the book should render in vertical writing mode (`tategaki`).
    /// Vertical layout is only enabled for Japanese books.
    public func resolvesToVertical(isJapanese: Bool, prefersVertical: Bool) -> Bool {
        guard isJapanese else { return false }
        switch self {
        case .auto: return prefersVertical
        case .horizontal: return false
        case .vertical: return true
        }
    }
}

/// Edition presentation mode for the EPUB reader.
public enum BookEditionViewMode: String, Sendable, Hashable, Codable, CaseIterable, Identifiable {
    case oneEdition
    case compare
    case interlinear

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .oneEdition: return "One edition"
        case .compare: return "Compare editions"
        case .interlinear: return "Interlinear"
        }
    }
}

/// User typography, theme, layout, and transition preferences for the iOS EPUB reader.
public struct BookReaderPreferences: Sendable, Hashable, Codable {
    public static let fontSizeRange: ClosedRange<Double> = 12.0...34.0
    public static let lineSpacingRange: ClosedRange<Double> = 1.15...2.2

    public var theme: BookTheme
    public var fontFamily: BookFontFamily
    public var fontSize: Double
    public var lineSpacing: Double
    public var marginSize: BookMarginSize
    public var textAlignment: BookTextAlignment
    public var pageTransition: BookPageTransition
    public var layoutMode: BookLayoutMode
    public var twoColumnOnWideScreens: Bool
    public var overridePublisherColors: Bool
    public var writingDirection: BookWritingDirection
    public var showFurigana: Bool
    public var editionViewMode: BookEditionViewMode {
        didSet {
            if editionViewMode != .oneEdition { pairedViewMode = editionViewMode }
        }
    }
    public var hideInterlinearTranslation: Bool
    /// Whether chapter and progress stay on screen while reading.
    public var showsReadingLine: Bool
    /// The paired view used last, which picking a companion from a single edition opens.
    public var pairedViewMode: BookEditionViewMode {
        didSet {
            if pairedViewMode == .oneEdition { pairedViewMode = oldValue }
        }
    }

    public static let `default` = BookReaderPreferences()

    public init(
        theme: BookTheme = .warmPaper,
        fontFamily: BookFontFamily = .iowanOldStyle,
        fontSize: Double = 18.0,
        lineSpacing: Double = 1.5,
        marginSize: BookMarginSize = .normal,
        textAlignment: BookTextAlignment = .publisher,
        pageTransition: BookPageTransition = .slide,
        layoutMode: BookLayoutMode = .paged,
        twoColumnOnWideScreens: Bool = true,
        overridePublisherColors: Bool = true,
        writingDirection: BookWritingDirection = .auto,
        showFurigana: Bool = true,
        editionViewMode: BookEditionViewMode = .oneEdition,
        hideInterlinearTranslation: Bool = false,
        showsReadingLine: Bool = true
    ) {
        self.theme = theme
        self.fontFamily = fontFamily
        self.fontSize = Self.clamp(fontSize, to: Self.fontSizeRange, fallback: 18.0)
        self.lineSpacing = Self.clamp(lineSpacing, to: Self.lineSpacingRange, fallback: 1.5)
        self.marginSize = marginSize
        self.textAlignment = textAlignment
        self.pageTransition = pageTransition
        self.layoutMode = layoutMode
        self.twoColumnOnWideScreens = twoColumnOnWideScreens
        self.overridePublisherColors = overridePublisherColors
        self.writingDirection = writingDirection
        self.showFurigana = showFurigana
        self.editionViewMode = editionViewMode
        self.hideInterlinearTranslation = hideInterlinearTranslation
        self.showsReadingLine = showsReadingLine
        // Property observers do not run during initialisation.
        self.pairedViewMode = editionViewMode == .oneEdition ? .compare : editionViewMode
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.theme = try container.decodeIfPresent(BookTheme.self, forKey: .theme) ?? .warmPaper
        self.fontFamily = try container.decodeIfPresent(BookFontFamily.self, forKey: .fontFamily) ?? .iowanOldStyle
        let rawFontSize = try container.decodeIfPresent(Double.self, forKey: .fontSize) ?? 18.0
        let rawLineSpacing = try container.decodeIfPresent(Double.self, forKey: .lineSpacing) ?? 1.5
        self.fontSize = Self.clamp(rawFontSize, to: Self.fontSizeRange, fallback: 18.0)
        self.lineSpacing = Self.clamp(rawLineSpacing, to: Self.lineSpacingRange, fallback: 1.5)
        self.marginSize = try container.decodeIfPresent(BookMarginSize.self, forKey: .marginSize) ?? .normal
        self.textAlignment = try container.decodeIfPresent(BookTextAlignment.self, forKey: .textAlignment) ?? .publisher
        self.pageTransition = try container.decodeIfPresent(BookPageTransition.self, forKey: .pageTransition) ?? .slide
        self.layoutMode = try container.decodeIfPresent(BookLayoutMode.self, forKey: .layoutMode) ?? .paged
        self.twoColumnOnWideScreens = try container.decodeIfPresent(Bool.self, forKey: .twoColumnOnWideScreens) ?? true
        self.overridePublisherColors = try container.decodeIfPresent(Bool.self, forKey: .overridePublisherColors) ?? true
        self.writingDirection = try container.decodeIfPresent(BookWritingDirection.self, forKey: .writingDirection) ?? .auto
        self.showFurigana = try container.decodeIfPresent(Bool.self, forKey: .showFurigana) ?? true
        self.editionViewMode = try container.decodeIfPresent(BookEditionViewMode.self, forKey: .editionViewMode) ?? .oneEdition
        self.hideInterlinearTranslation = try container.decodeIfPresent(Bool.self, forKey: .hideInterlinearTranslation) ?? false
        self.showsReadingLine = try container.decodeIfPresent(Bool.self, forKey: .showsReadingLine) ?? true
        let storedPaired = try container.decodeIfPresent(BookEditionViewMode.self, forKey: .pairedViewMode) ?? .compare
        let paired = editionViewMode == .oneEdition ? storedPaired : editionViewMode
        self.pairedViewMode = paired == .oneEdition ? .compare : paired
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        value.isFinite ? min(max(value, range.lowerBound), range.upperBound) : fallback
    }
}

/// Reflow-resilient position inside an EPUB (spine chapter + normalized fraction within chapter & book,
/// plus optional exact block index and UTF-16 offset for `/book` rendering).
public struct BookLocator: Sendable, Hashable, Codable {
    public var chapterIndex: Int
    public var chapterProgress: Double
    public var bookProgress: Double
    public var blockIndex: Int?
    public var charOffsetInBlock: Int?

    public init(
        chapterIndex: Int,
        chapterProgress: Double,
        bookProgress: Double,
        blockIndex: Int? = nil,
        charOffsetInBlock: Int? = nil
    ) {
        self.chapterIndex = max(0, chapterIndex)
        self.chapterProgress = Self.finiteClamp(chapterProgress, min: 0.0, max: 1.0, fallback: 0.0)
        self.bookProgress = Self.finiteClamp(bookProgress, min: 0.0, max: 1.0, fallback: 0.0)
        self.blockIndex = blockIndex.map { max(0, $0) }
        self.charOffsetInBlock = charOffsetInBlock.map { max(0, $0) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let chapterIndex = try container.decode(Int.self, forKey: .chapterIndex)
        let chapterProgress = try container.decode(Double.self, forKey: .chapterProgress)
        let bookProgress = try container.decode(Double.self, forKey: .bookProgress)
        let blockIndex = try container.decodeIfPresent(Int.self, forKey: .blockIndex)
        let charOffsetInBlock = try container.decodeIfPresent(Int.self, forKey: .charOffsetInBlock)
        self.init(
            chapterIndex: chapterIndex,
            chapterProgress: chapterProgress,
            bookProgress: bookProgress,
            blockIndex: blockIndex,
            charOffsetInBlock: charOffsetInBlock
        )
    }

    private static func finiteClamp(_ value: Double, min lo: Double, max hi: Double, fallback: Double) -> Double {
        value.isFinite ? min(max(value, lo), hi) : fallback
    }
}
