import Foundation

/// Policy controlling which edition(s) get queued when downloading multi-edition works.
public enum MultiEditionDownloadPolicy: String, Sendable, Hashable, Codable, CaseIterable {
    case prompt
    case defaultOnly
    case allEditions
}

/// Horizontal page turn progression direction.
public enum ReadingDirection: String, Sendable, Hashable, Codable, CaseIterable {
    case rtl
    case ltr
}

/// Reader page layout mode.
public enum PageLayoutMode: String, Sendable, Hashable, Codable, CaseIterable {
    case single
    case doubleSpread
    case vertical
    case compare
}

/// What the library's Continue strip shows: nothing, covers alone, or covers with the reader's place.
public enum ContinueStripMode: String, Sendable, Hashable, Codable, CaseIterable {
    case off
    case covers
    case progress
}

/// User-configurable reader, library and download defaults.
public struct ReaderPreferences: Sendable, Hashable, Codable {
    public var readingDirection: ReadingDirection
    public var layoutMode: PageLayoutMode
    public var regroupPagesDefault: Bool
    public var multiEditionDownloadPolicy: MultiEditionDownloadPolicy
    public var imageCacheLimitMB: Int
    public var instantPageTurns: Bool
    public var pageMatching: Bool
    public var bookPreferences: BookReaderPreferences
    public var continueStrip: ContinueStripMode
    public var readingProgress: Bool

    public static let `default` = ReaderPreferences()

    private enum CodingKeys: String, CodingKey {
        case readingDirection
        case layoutMode
        case regroupPagesDefault
        case multiEditionDownloadPolicy
        case imageCacheLimitMB
        case instantPageTurns
        case pageMatching
        case bookPreferences
        case continueStrip
        case readingProgress
    }

    public init(
        readingDirection: ReadingDirection = .rtl,
        layoutMode: PageLayoutMode = .single,
        regroupPagesDefault: Bool = false,
        multiEditionDownloadPolicy: MultiEditionDownloadPolicy = .prompt,
        imageCacheLimitMB: Int = 512,
        instantPageTurns: Bool = false,
        pageMatching: Bool = true,
        bookPreferences: BookReaderPreferences = .default,
        continueStrip: ContinueStripMode = .progress,
        readingProgress: Bool = true
    ) {
        self.readingDirection = readingDirection
        self.layoutMode = layoutMode
        self.regroupPagesDefault = regroupPagesDefault
        self.multiEditionDownloadPolicy = multiEditionDownloadPolicy
        self.imageCacheLimitMB = imageCacheLimitMB
        self.instantPageTurns = instantPageTurns
        self.pageMatching = pageMatching
        self.bookPreferences = bookPreferences
        self.continueStrip = continueStrip
        self.readingProgress = readingProgress
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.readingDirection = try container.decode(ReadingDirection.self, forKey: .readingDirection)
        self.layoutMode = try container.decode(PageLayoutMode.self, forKey: .layoutMode)
        self.regroupPagesDefault = try container.decode(Bool.self, forKey: .regroupPagesDefault)
        self.multiEditionDownloadPolicy = try container.decode(
            MultiEditionDownloadPolicy.self,
            forKey: .multiEditionDownloadPolicy
        )
        self.imageCacheLimitMB = try container.decode(Int.self, forKey: .imageCacheLimitMB)
        self.instantPageTurns = try container.decodeIfPresent(Bool.self, forKey: .instantPageTurns) ?? false
        self.pageMatching = try container.decodeIfPresent(Bool.self, forKey: .pageMatching) ?? true
        self.bookPreferences = try container.decodeIfPresent(BookReaderPreferences.self, forKey: .bookPreferences) ?? .default
        self.continueStrip = try container.decodeIfPresent(ContinueStripMode.self, forKey: .continueStrip) ?? .progress
        self.readingProgress = try container.decodeIfPresent(Bool.self, forKey: .readingProgress) ?? true
    }
}
