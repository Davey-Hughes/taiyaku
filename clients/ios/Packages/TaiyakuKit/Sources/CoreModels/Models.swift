import Foundation

/// Upstream source adapter type for a library entry.
public enum SourceKind: String, Sendable, Hashable, Codable, CaseIterable {
    case taiyaku
    case opds
    case local
}

/// Broad media category used to keep v1 manga views isolated from Phase 2 EPUBs.
public enum MediaKind: String, Sendable, Hashable, Codable, CaseIterable {
    case comic
    case epub
}

/// Offline download lifecycle for an individual edition.
public enum DownloadState: Sendable, Hashable, Codable {
    case remote
    case queued
    case downloading(bytesReceived: Int64, totalBytes: Int64?)
    case paused
    case completed(localPath: String, byteSize: Int64)
    case failed(reason: String)

    /// Returns `true` when the edition is available locally on disk.
    public var isCompleted: Bool {
        if case .completed = self { return true }
        return false
    }

    /// Local file path when the download has completed.
    public var localPath: String? {
        if case let .completed(localPath, _) = self { return localPath }
        return nil
    }
}

/// Configured library source (Taiyaku server, OPDS catalog, or local imports).
public struct Source: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public var kind: SourceKind
    public var name: String
    public var baseURL: URL?
    public var authRef: String?
    /// Library shows the server's own lists, and the app never reads the catalog in full.
    public var browsesLive: Bool

    public init(
        id: String,
        kind: SourceKind,
        name: String,
        baseURL: URL? = nil,
        authRef: String? = nil,
        browsesLive: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.baseURL = baseURL
        self.authRef = authRef
        self.browsesLive = browsesLive
    }

    /// Whether a refresh reads this source.
    public var isReadByRefresh: Bool { kind != .local && !browsesLive }
}

/// Distinguishes multi-volume series entries from standalone single-book catalog items.
public enum CatalogItemKind: String, Sendable, Hashable, Codable, CaseIterable {
    case series
    case book
}

/// Normalized series entry displayed in the library grid.
public struct Series: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public var sourceID: String
    public var title: String
    public var coverURL: URL?
    public var volumeCount: Int
    public var unreadCount: Int
    public var updatedAt: Date
    public var itemKind: CatalogItemKind
    public var editionCount: Int
    public var standaloneVolumeID: String?
    public var author: String?
    public var addedOrder: Int?
    public var finishedCount: Int?

    public init(
        id: String,
        sourceID: String,
        title: String,
        coverURL: URL? = nil,
        volumeCount: Int = 0,
        unreadCount: Int = 0,
        updatedAt: Date = Date(),
        itemKind: CatalogItemKind = .series,
        editionCount: Int = 1,
        standaloneVolumeID: String? = nil,
        author: String? = nil,
        addedOrder: Int? = nil,
        finishedCount: Int? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.title = title
        self.coverURL = coverURL
        self.volumeCount = volumeCount
        self.unreadCount = unreadCount
        self.updatedAt = updatedAt
        self.itemKind = itemKind
        self.editionCount = editionCount
        self.standaloneVolumeID = standaloneVolumeID
        self.author = author
        self.addedOrder = addedOrder
        self.finishedCount = finishedCount
    }
}

/// Server-configured library collection synced from a Taiyaku source.
public struct TaiyakuLibrary: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public var sourceID: String
    public var remoteID: Int
    public var name: String
    public var scanned: Bool
    public var sortOrder: Int
    /// The `TaiyakuLibraryGroup` holding this library, if any.
    public var groupID: String?

    public init(
        id: String,
        sourceID: String,
        remoteID: Int,
        name: String,
        scanned: Bool = false,
        sortOrder: Int = 0,
        groupID: String? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.remoteID = remoteID
        self.name = name
        self.scanned = scanned
        self.sortOrder = sortOrder
        self.groupID = groupID
    }
}

/// Server-configured library collection discovered from an OPDS source.
public struct OPDSLibrary: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public var sourceID: String
    public var remoteKey: String
    public var name: String
    public var sortOrder: Int

    /// Builds a source-scoped `OPDSLibrary.id` from a host-independent `remoteKey`.
    public static func makeID(sourceID: String, remoteKey: String) -> String {
        "\(sourceID):opds-lib:\(remoteKey)"
    }

    public init(
        id: String? = nil,
        sourceID: String,
        remoteKey: String,
        name: String,
        sortOrder: Int = 0
    ) {
        self.id = id ?? Self.makeID(sourceID: sourceID, remoteKey: remoteKey)
        self.sourceID = sourceID
        self.remoteKey = remoteKey
        self.name = name
        self.sortOrder = sortOrder
    }
}

/// Universal library browse sort order applied across scopes.
public enum LibrarySortOrder: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case `default`
    case titleAscending
    case titleDescending
    case recentlyUpdated
    case mostUnread

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .default:
            return "Default (Server Order)"
        case .titleAscending:
            return "Title (A–Z)"
        case .titleDescending:
            return "Title (Z–A)"
        case .recentlyUpdated:
            return "Recently Added / Updated"
        case .mostUnread:
            return "Most Unread"
        }
    }
}

/// Universal library status filter applied across scopes.
public enum LibraryStatusFilter: String, CaseIterable, Sendable, Hashable, Codable, Identifiable {
    case all
    case unread
    case inProgress
    case downloaded

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .all:
            return "All"
        case .unread:
            return "Unread"
        case .inProgress:
            return "In Progress"
        case .downloaded:
            return "Downloaded"
        }
    }
}

/// Series-level membership and library-scoped counts for a Taiyaku library.
public struct TaiyakuLibrarySeriesMembership: Sendable, Hashable, Codable {
    public var libraryID: String
    public var seriesID: String
    public var sourceID: String
    public var coverURL: URL?
    public var volumeCount: Int
    public var editionCount: Int
    public var unreadCount: Int
    public var sortOrder: Int
    public var author: String?
    public var addedOrder: Int?
    public var finishedCount: Int?

    public init(
        libraryID: String,
        seriesID: String,
        sourceID: String,
        coverURL: URL? = nil,
        volumeCount: Int = 0,
        editionCount: Int = 1,
        unreadCount: Int = 0,
        sortOrder: Int = 0,
        author: String? = nil,
        addedOrder: Int? = nil,
        finishedCount: Int? = nil
    ) {
        self.libraryID = libraryID
        self.seriesID = seriesID
        self.sourceID = sourceID
        self.coverURL = coverURL
        self.volumeCount = volumeCount
        self.editionCount = editionCount
        self.unreadCount = unreadCount
        self.sortOrder = sortOrder
        self.author = author
        self.addedOrder = addedOrder
        self.finishedCount = finishedCount
    }
}

/// Series-level membership and group-scoped counts for a `TaiyakuLibraryGroup`.
public struct TaiyakuGroupSeriesMembership: Sendable, Equatable {
    public var groupID: String
    public var seriesID: String
    public var sourceID: String
    public var coverURL: URL?
    public var volumeCount: Int
    public var editionCount: Int
    public var unreadCount: Int
    public var sortOrder: Int
    public var author: String?
    public var addedOrder: Int?
    public var finishedCount: Int?

    public init(
        groupID: String,
        seriesID: String,
        sourceID: String,
        coverURL: URL? = nil,
        volumeCount: Int = 0,
        editionCount: Int = 1,
        unreadCount: Int = 0,
        sortOrder: Int = 0,
        author: String? = nil,
        addedOrder: Int? = nil,
        finishedCount: Int? = nil
    ) {
        self.groupID = groupID
        self.seriesID = seriesID
        self.sourceID = sourceID
        self.coverURL = coverURL
        self.volumeCount = volumeCount
        self.editionCount = editionCount
        self.unreadCount = unreadCount
        self.sortOrder = sortOrder
        self.author = author
        self.addedOrder = addedOrder
        self.finishedCount = finishedCount
    }
}

/// Volume membership for a Taiyaku library.
public struct TaiyakuLibraryVolumeMembership: Sendable, Hashable, Codable {
    public struct AuthorProjection: Sendable, Hashable, Codable {
        public let name: String?

        public init(_ name: String?) {
            self.name = name
        }
    }

    public var libraryID: String
    public var volumeID: String
    public var sourceID: String
    /// A missing projection falls back to the global author; a projection with no name is uncredited.
    public var authorProjection: AuthorProjection?

    public init(
        libraryID: String,
        volumeID: String,
        sourceID: String,
        authorProjection: AuthorProjection? = nil
    ) {
        self.libraryID = libraryID
        self.volumeID = volumeID
        self.sourceID = sourceID
        self.authorProjection = authorProjection
    }
}

/// Single page entry persisted inside `OPDSStreamMetadata` for OPDS 2.0 `readingOrder`.
public struct OPDSReadingOrderLink: Sendable, Hashable, Codable {
    public var url: URL
    public var width: Int?
    public var height: Int?

    public init(url: URL, width: Int? = nil, height: Int? = nil) {
        self.url = url
        self.width = width
        self.height = height
    }
}

/// Persisted streaming descriptors for online OPDS volumes (`readingOrder`, OPDS-PSE template, or manifest URL).
public struct OPDSStreamMetadata: Sendable, Hashable, Codable {
    public var pseStreamTemplate: String?
    public var psePageCount: Int?
    public var pseZeroBased: Bool
    public var readingOrder: [OPDSReadingOrderLink]
    public var manifestURL: URL?

    public init(
        pseStreamTemplate: String? = nil,
        psePageCount: Int? = nil,
        pseZeroBased: Bool = true,
        readingOrder: [OPDSReadingOrderLink] = [],
        manifestURL: URL? = nil
    ) {
        self.pseStreamTemplate = pseStreamTemplate
        self.psePageCount = psePageCount
        self.pseZeroBased = pseZeroBased
        self.readingOrder = readingOrder
        self.manifestURL = manifestURL
    }

    /// `true` when this edition can stream pages immediately without fetching a manifest first.
    public var hasDirectStream: Bool {
        if !readingOrder.isEmpty {
            return true
        }
        if let pseStreamTemplate, !pseStreamTemplate.isEmpty {
            return (psePageCount ?? 0) > 0 || manifestURL == nil
        }
        return false
    }

    /// `true` when online reading requires fetching `manifestURL` to discover `readingOrder` or PSE links.
    public var needsManifestFetch: Bool {
        !hasDirectStream && manifestURL != nil
    }
}

/// Specific edition of a volume (e.g. the Japanese original vs an English translation).
public struct Edition: Identifiable, Sendable, Hashable, Codable {
    public let id: String
    public var key: String
    public var label: String
    public var pageCount: Int
    public var isDefault: Bool
    public var mediaKind: MediaKind
    public var downloadState: DownloadState
    public var volumeID: String?
    public var remoteURL: URL?
    public var streamMetadata: OPDSStreamMetadata?

    public init(
        id: String,
        key: String,
        label: String,
        pageCount: Int,
        isDefault: Bool,
        mediaKind: MediaKind = .comic,
        downloadState: DownloadState = .remote,
        volumeID: String? = nil,
        remoteURL: URL? = nil,
        streamMetadata: OPDSStreamMetadata? = nil
    ) {
        self.id = id
        self.key = key
        self.label = label
        self.pageCount = pageCount
        self.isDefault = isDefault
        self.mediaKind = mediaKind
        self.downloadState = downloadState
        self.volumeID = volumeID
        self.remoteURL = remoteURL
        self.streamMetadata = streamMetadata
    }
}

/// Reading position persisted per volume and edition key.
public struct ReadingProgress: Sendable, Hashable, Codable {
    public var volumeID: String
    public var editionKey: String
    public var pageIndex: Int
    public var totalPages: Int
    public var isCompleted: Bool
    public var updatedAt: Date
    public var bookLocator: BookLocator?

    public init(
        volumeID: String,
        editionKey: String,
        pageIndex: Int,
        totalPages: Int,
        isCompleted: Bool = false,
        updatedAt: Date = Date(),
        bookLocator: BookLocator? = nil
    ) {
        self.volumeID = volumeID
        self.editionKey = editionKey
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.isCompleted = isCompleted
        self.updatedAt = updatedAt
        self.bookLocator = bookLocator
    }
}

/// Server-reported read state for a remote Taiyaku work.
public enum ServerReadState: String, Sendable, Hashable, Codable, CaseIterable {
    case unread
    case inProgress
    case finished
}

/// The place in a part-read work as the server's own reader has it (O132).
public struct ServerPlace: Codable, Hashable, Sendable {
    /// A comic's page as the reader shows it, from 1. For a book it is a block number, which no reader shows, so a
    /// book's words must use `percent`.
    public let page: Int
    /// Whole percent read, at most 100.
    public let percent: Int

    public init(page: Int, percent: Int) {
        self.page = page
        self.percent = percent
    }
}

/// A work to go on with as a Taiyaku server lists it: part-read, or the next of its series.
public struct ServerContinueCard: Sendable, Equatable {
    public let volumeID: String
    /// Nil for a standalone book.
    public let seriesID: String?
    /// What the server sorts its list by.
    public let date: Date
    public let isUpNext: Bool
    public let place: ServerPlace?

    public init(volumeID: String, seriesID: String?, date: Date, isUpNext: Bool, place: ServerPlace?) {
        self.volumeID = volumeID
        self.seriesID = seriesID
        self.date = date
        self.isUpNext = isUpNext
        self.place = place
    }
}

/// Wire action accepted by `POST /api/library/marks`.
public enum LibraryMarkAction: String, Sendable, Hashable, Codable, CaseIterable {
    case read
    case unread
}

/// Queued last-write-wins mark waiting to flush to `POST /api/library/marks`.
public struct PendingLibraryMark: Sendable, Hashable, Codable {
    public var volumeID: String
    public var sourceID: String
    public var remoteWorkID: Int64
    public var action: LibraryMarkAction
    public var updatedAt: Date

    public init(
        volumeID: String,
        sourceID: String,
        remoteWorkID: Int64,
        action: LibraryMarkAction,
        updatedAt: Date = Date()
    ) {
        self.volumeID = volumeID
        self.sourceID = sourceID
        self.remoteWorkID = remoteWorkID
        self.action = action
        self.updatedAt = updatedAt
    }
}

/// Normalized volume/work within a series.
public struct Volume: Identifiable, Sendable, Hashable, Codable {
    /// What a feed's book is called when the feed gives it no title.
    public static let untitled = "Untitled"

    public let id: String
    public var sourceID: String
    public var seriesID: String
    public var title: String
    public var volumeNumber: Double?
    /// Last volume a file covering several holds; `volumeNumber` is the first.
    public var volumeEnd: Double?
    public var coverURL: URL?
    public var mediaKind: MediaKind
    public var editions: [Edition]
    public var progress: ReadingProgress?
    public var author: String?
    public var remoteWorkID: Int64?
    public var serverReadState: ServerReadState?
    /// Belongs to `serverReadState`: the two come from one server answer and are stored and dropped together.
    public var serverPlace: ServerPlace?

    public init(
        id: String,
        sourceID: String,
        seriesID: String,
        title: String,
        volumeNumber: Double? = nil,
        volumeEnd: Double? = nil,
        coverURL: URL? = nil,
        mediaKind: MediaKind = .comic,
        editions: [Edition] = [],
        progress: ReadingProgress? = nil,
        author: String? = nil,
        remoteWorkID: Int64? = nil,
        serverReadState: ServerReadState? = nil,
        serverPlace: ServerPlace? = nil
    ) {
        self.id = id
        self.sourceID = sourceID
        self.seriesID = seriesID
        self.title = title
        self.volumeNumber = volumeNumber
        self.volumeEnd = volumeEnd
        self.coverURL = coverURL
        self.mediaKind = mediaKind
        self.editions = editions
        self.progress = progress
        self.author = author
        self.remoteWorkID = remoteWorkID
        self.serverReadState = serverReadState
        self.serverPlace = serverPlace
    }

    /// Canonical finished check: local progress overrides server card state when present.
    public var isFinished: Bool {
        progress?.isCompleted ?? (serverReadState == .finished)
    }

    /// Whether the volume has started reading and is not finished.
    public var isInProgress: Bool {
        progress.map { !$0.isCompleted } ?? (serverReadState == .inProgress)
    }

    /// Whether "Mark as Unread" is meaningful for this volume.
    public var canMarkUnread: Bool {
        isFinished || progress != nil || serverReadState == .inProgress
    }
}
