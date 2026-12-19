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

/// User-configurable reader and download defaults.
public struct ReaderPreferences: Sendable, Hashable, Codable {
    public var readingDirection: ReadingDirection
    public var layoutMode: PageLayoutMode
    public var regroupPagesDefault: Bool
    public var multiEditionDownloadPolicy: MultiEditionDownloadPolicy
    public var imageCacheLimitMB: Int
    public var instantPageTurns: Bool
    public var bookPreferences: BookReaderPreferences

    public static let `default` = ReaderPreferences()

    private enum CodingKeys: String, CodingKey {
        case readingDirection
        case layoutMode
        case regroupPagesDefault
        case multiEditionDownloadPolicy
        case imageCacheLimitMB
        case instantPageTurns
        case bookPreferences
    }

    public init(
        readingDirection: ReadingDirection = .rtl,
        layoutMode: PageLayoutMode = .single,
        regroupPagesDefault: Bool = false,
        multiEditionDownloadPolicy: MultiEditionDownloadPolicy = .prompt,
        imageCacheLimitMB: Int = 512,
        instantPageTurns: Bool = false,
        bookPreferences: BookReaderPreferences = .default
    ) {
        self.readingDirection = readingDirection
        self.layoutMode = layoutMode
        self.regroupPagesDefault = regroupPagesDefault
        self.multiEditionDownloadPolicy = multiEditionDownloadPolicy
        self.imageCacheLimitMB = imageCacheLimitMB
        self.instantPageTurns = instantPageTurns
        self.bookPreferences = bookPreferences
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
        self.bookPreferences = try container.decodeIfPresent(BookReaderPreferences.self, forKey: .bookPreferences) ?? .default
    }
}
