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
}

/// User-configurable reader and download defaults.
public struct ReaderPreferences: Sendable, Hashable, Codable {
    public var readingDirection: ReadingDirection
    public var layoutMode: PageLayoutMode
    public var regroupPagesDefault: Bool
    public var multiEditionDownloadPolicy: MultiEditionDownloadPolicy
    public var imageCacheLimitMB: Int

    public static let `default` = ReaderPreferences()

    public init(
        readingDirection: ReadingDirection = .rtl,
        layoutMode: PageLayoutMode = .single,
        regroupPagesDefault: Bool = false,
        multiEditionDownloadPolicy: MultiEditionDownloadPolicy = .prompt,
        imageCacheLimitMB: Int = 512
    ) {
        self.readingDirection = readingDirection
        self.layoutMode = layoutMode
        self.regroupPagesDefault = regroupPagesDefault
        self.multiEditionDownloadPolicy = multiEditionDownloadPolicy
        self.imageCacheLimitMB = imageCacheLimitMB
    }
}
