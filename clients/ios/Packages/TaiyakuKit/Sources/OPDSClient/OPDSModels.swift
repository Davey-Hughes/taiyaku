import Foundation
import CoreModels

/// Supported OPDS catalog protocol versions.
public enum OPDSVersion: String, Sendable, Hashable, Codable {
    case v2
    case v1
}

/// Errors raised by OPDS parsing, fetching, normalization, and page streaming.
public enum OPDSError: Error, LocalizedError, Sendable, Equatable {
    case invalidURL(String)
    case invalidResponse
    case unauthorized
    case httpStatus(Int, String)
    case invalidFeed(String)
    case unsupportedFormat
    case pageOutOfBounds(index: Int, pageCount: Int)
    case missingStreamTemplate

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            // The address can hold a password.
            return "Invalid OPDS URL."
        case .invalidResponse:
            return "Received an invalid response from the OPDS server."
        case .unauthorized:
            return "Authentication failed. Please check your OPDS credentials."
        case .httpStatus(let code, let body):
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                return "OPDS server returned HTTP \(code)."
            }
            let snippet = trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
            return "OPDS server returned HTTP \(code): \(snippet)"
        case .invalidFeed(let message):
            return "Invalid OPDS feed: \(message)"
        case .unsupportedFormat:
            return "Unsupported OPDS feed format."
        case .pageOutOfBounds(let index, let pageCount):
            return "Page index \(index) is out of bounds for \(pageCount) pages."
        case .missingStreamTemplate:
            return "Publication does not provide a page streaming endpoint or reading order."
        }
    }
}

/// Normalized OPDS link shared between OPDS 2.0 JSON and OPDS 1.2 Atom XML feeds.
public struct OPDSLink: Sendable, Hashable, Codable {
    public let href: URL
    public let hrefTemplate: String?
    public let title: String?
    public let type: String?
    public let rels: [String]
    public let templated: Bool
    public let pageCount: Int?
    public let lastRead: Int?
    public let lastReadDate: Date?
    public let width: Int?
    public let height: Int?
    public let numberOfItems: Int?
    public let coverURL: URL?
    public let identifier: String?
    /// The date of a list's entry, as the server wrote it.
    public let updated: String?
    /// How many books a list's entry says that it has. It can be a wrong guess from the entry's text.
    public let listedCount: Int?

    public init(
        href: URL,
        hrefTemplate: String? = nil,
        title: String? = nil,
        type: String? = nil,
        rels: [String] = [],
        templated: Bool = false,
        pageCount: Int? = nil,
        lastRead: Int? = nil,
        lastReadDate: Date? = nil,
        width: Int? = nil,
        height: Int? = nil,
        numberOfItems: Int? = nil,
        coverURL: URL? = nil,
        identifier: String? = nil,
        updated: String? = nil,
        listedCount: Int? = nil
    ) {
        self.href = href
        self.hrefTemplate = hrefTemplate
        self.title = title
        self.type = type
        self.rels = rels
        self.templated = templated
        self.pageCount = pageCount
        self.lastRead = lastRead
        self.lastReadDate = lastReadDate
        self.width = width
        self.height = height
        self.numberOfItems = numberOfItems
        self.coverURL = coverURL
        self.identifier = identifier
        self.updated = updated
        self.listedCount = listedCount
    }

    /// Primary link relation, if any.
    public var rel: String? {
        rels.first
    }

    /// Base MIME type without `;parameter=...` suffixes, lowercased.
    public var normalizedMediaType: String? {
        guard let type else { return nil }
        let base = type.split(separator: ";", maxSplits: 1).first ?? Substring(type)
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The relations one by one and in lower case. A feed can write a registered one as an address too, and
    /// all of them in one string.
    var relations: [String] {
        rels.flatMap { $0.split(whereSeparator: \.isWhitespace) }.map { written in
            let relation = written.lowercased()
            let registry = ["http://", "https://"].map { "\($0)www.iana.org/assignments/relation/" }
                .first(where: relation.hasPrefix)
            return String(relation.dropFirst(registry?.count ?? 0))
        }
    }

    public func hasRel(_ relation: String) -> Bool {
        relations.contains(relation.lowercased())
    }

    /// `true` when this link represents an OPDS acquisition (download) link.
    public var isAcquisition: Bool {
        relations.contains { relation in
            relation == "http://opds-spec.org/acquisition" || relation.hasPrefix("http://opds-spec.org/acquisition/")
        }
    }

    /// `true` when this link is an OPDS Page Streaming Extension (`pse:stream`) template.
    public var isPSEStream: Bool {
        hasRel("http://vaemendis.net/opds-pse/stream") || hasRel("pse:stream")
    }

    /// `true` when this link points to a Readium WebPub / Divina publication manifest.
    public var isManifest: Bool {
        guard let mediaType = normalizedMediaType else { return false }
        return mediaType == "application/divina+json"
            || mediaType == "application/webpub+json"
            || mediaType.contains("webpub+json")
            || mediaType.contains("divina+json")
    }

    /// `true` when this link points to an image or cover thumbnail.
    public var isImage: Bool {
        if relations.contains(where: Self.isCoverRelation) {
            return true
        }
        return normalizedMediaType?.hasPrefix("image/") == true
    }

    static func isCoverRelation(_ rel: String) -> Bool {
        let lower = rel.lowercased()
        return lower == "http://opds-spec.org/image"
            || lower == "http://opds-spec.org/image/thumbnail"
            || lower == "cover"
    }

    /// `true` when this link leads to the list of the books of one series.
    public var leadsToOneSeries: Bool {
        CatalogList.isOneSeries(at: href)
    }

    /// `true` when this link likely points to another OPDS feed.
    public var isFeedLink: Bool {
        if let mediaType = normalizedMediaType {
            if mediaType.contains("opds+json")
                || mediaType.contains("atom+xml")
                || mediaType.contains("opds-catalog")
                || mediaType == "application/json"
            {
                return true
            }
            if mediaType.hasPrefix("image/")
                || mediaType == "text/html"
                || mediaType == "application/opensearchdescription+xml"
                || mediaType == "application/epub+zip"
                || mediaType == "application/vnd.comicbook+zip"
                || mediaType == "application/vnd.comicbook-rar"
                || mediaType == "application/pdf"
            {
                return false
            }
        }
        return hasRel("subsection") || hasRel("collection") || hasRel("next") || type == nil
    }
}

/// Series membership metadata from OPDS 2.0 `belongsTo.series` or OPDS 1.2 collection hints.
public struct OPDSSeriesInfo: Sendable, Hashable, Codable {
    public let name: String
    public let identifier: String?
    public let position: Double?
    public let href: URL?

    public init(
        name: String,
        identifier: String? = nil,
        position: Double? = nil,
        href: URL? = nil
    ) {
        self.name = name
        self.identifier = identifier
        self.position = position
        self.href = href
    }
}

/// Normalized OPDS publication entry (an individual book, volume, or issue).
public struct OPDSPublication: Sendable, Hashable, Codable {
    public let id: String
    public let title: String
    public let authors: [String]
    public let summary: String?
    public let updatedAt: Date?
    public let pageCount: Int?
    public let series: OPDSSeriesInfo?
    public let links: [OPDSLink]
    public let images: [OPDSLink]
    public let readingOrder: [OPDSLink]

    public init(
        id: String,
        title: String,
        authors: [String] = [],
        summary: String? = nil,
        updatedAt: Date? = nil,
        pageCount: Int? = nil,
        series: OPDSSeriesInfo? = nil,
        links: [OPDSLink] = [],
        images: [OPDSLink] = [],
        readingOrder: [OPDSLink] = []
    ) {
        self.id = id
        self.title = title
        self.authors = authors
        self.summary = summary
        self.updatedAt = updatedAt
        self.pageCount = pageCount
        self.series = series
        self.links = links
        self.images = images
        self.readingOrder = readingOrder
    }

    /// Primary display author with internal whitespace collapsed, skipping blank entries.
    public var primaryAuthor: String? {
        for raw in authors {
            let collapsed = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if !collapsed.isEmpty {
                return collapsed
            }
        }
        return nil
    }

    /// All OPDS acquisition links on this publication.
    public var acquisitionLinks: [OPDSLink] {
        links.filter(\.isAcquisition)
    }

    /// Best acquisition link for downloading the volume (preferring archive/EPUB/PDF over image fallbacks).
    public var primaryAcquisitionLink: OPDSLink? {
        let acquisitions = acquisitionLinks
        if let preferred = acquisitions.first(where: { link in
            guard let media = link.normalizedMediaType else { return false }
            return !media.hasPrefix("image/")
        }) {
            return preferred
        }
        return acquisitions.first
    }

    /// OPDS-PSE page-streaming template link, if advertised.
    public var pseStreamLink: OPDSLink? {
        links.first(where: \.isPSEStream)
    }

    /// Readium WebPub / Divina manifest link, if advertised.
    public var manifestLink: OPDSLink? {
        links.first(where: \.isManifest)
    }

    /// Cover or thumbnail URL for this publication.
    public var coverURL: URL? {
        if let image = images.first {
            return image.href
        }
        if let fullImage = links.first(where: { $0.hasRel("http://opds-spec.org/image") }) {
            return fullImage.href
        }
        if let thumb = links.first(where: { $0.hasRel("http://opds-spec.org/image/thumbnail") }) {
            return thumb.href
        }
        if let cover = links.first(where: { $0.hasRel("cover") }) {
            return cover.href
        }
        return nil
    }

    /// Effective page count derived from metadata, PSE stream attributes, or reading order.
    public var effectivePageCount: Int {
        if let pageCount, pageCount > 0 {
            return pageCount
        }
        if let pseCount = pseStreamLink?.pageCount, pseCount > 0 {
            return pseCount
        }
        if !readingOrder.isEmpty {
            return readingOrder.count
        }
        return 0
    }

    /// Extracts persistable OPDS streaming descriptors (`readingOrder`, `pse:stream`, or `manifest`).
    public var streamMetadata: OPDSStreamMetadata? {
        let pse = pseStreamLink
        let pseTemplate = pse?.hrefTemplate ?? pse?.href.absoluteString
        let pseCount = pse?.pageCount ?? pageCount
        let pseZeroBased = !(pseTemplate?.lowercased().contains("zero_based=false") ?? false)
        let orderLinks = readingOrder.map { link in
            OPDSReadingOrderLink(url: link.href, width: link.width, height: link.height)
        }
        let manifest = manifestLink?.href

        if pseTemplate == nil && orderLinks.isEmpty && manifest == nil {
            return nil
        }
        return OPDSStreamMetadata(
            pseStreamTemplate: pseTemplate,
            psePageCount: pseCount,
            pseZeroBased: pseZeroBased,
            readingOrder: orderLinks,
            manifestURL: manifest
        )
    }

    /// Classifies this publication as `.epub` or `.comic` based on its primary acquisition link.
    public var mediaKind: MediaKind {
        if let primary = primaryAcquisitionLink {
            return Self.isEPUBLink(primary) ? .epub : .comic
        }
        if links.contains(where: Self.isEPUBLink) {
            return .epub
        }
        return .comic
    }

    private static func isEPUBLink(_ link: OPDSLink) -> Bool {
        if let media = link.normalizedMediaType {
            if media == "application/epub+zip" || media == "application/epub" {
                return true
            }
            if media == "application/vnd.comicbook+zip"
                || media == "application/x-cbz"
                || media == "application/cbz"
                || media == "application/vnd.comicbook-rar"
                || media == "application/vnd.comicbook+rar"
                || media == "application/x-cbr"
                || media == "application/pdf"
                || media.hasPrefix("image/")
            {
                return false
            }
        }
        return link.href.pathExtension.lowercased() == "epub"
    }
}

/// OPDS 2.0 group containing curated navigation links and/or publications.
public struct OPDSGroup: Sendable, Hashable, Codable {
    public let title: String
    public let links: [OPDSLink]
    public let navigation: [OPDSLink]
    public let publications: [OPDSPublication]
    public let numberOfItems: Int?

    public init(
        title: String,
        links: [OPDSLink] = [],
        navigation: [OPDSLink] = [],
        publications: [OPDSPublication] = [],
        numberOfItems: Int? = nil
    ) {
        self.title = title
        self.links = links
        self.navigation = navigation
        self.publications = publications
        self.numberOfItems = numberOfItems
    }
}

/// Normalized representation of an OPDS 2.0 or OPDS 1.2 feed.
///
/// Raw `navigation`, `groups`, and `publications` are preserved so callers can
/// either normalize into `Series`/`Volume` or present a fallback "Browse Catalog" drill-down.
public struct OPDSFeed: Sendable, Hashable, Codable {
    public let id: String?
    public let title: String
    public let updatedAt: Date?
    public let baseURL: URL
    public let links: [OPDSLink]
    public let navigation: [OPDSLink]
    public let groups: [OPDSGroup]
    public let publications: [OPDSPublication]
    /// Entries that are malformed, and so missing above in whole or in part.
    public let unreadableItemCount: Int
    public let version: OPDSVersion?

    public init(
        id: String? = nil,
        title: String,
        updatedAt: Date? = nil,
        baseURL: URL,
        links: [OPDSLink] = [],
        navigation: [OPDSLink] = [],
        groups: [OPDSGroup] = [],
        publications: [OPDSPublication] = [],
        unreadableItemCount: Int = 0,
        version: OPDSVersion? = nil
    ) {
        self.id = id
        self.title = title
        self.updatedAt = updatedAt
        self.baseURL = baseURL
        self.links = links
        self.navigation = navigation
        self.groups = groups
        self.publications = publications
        self.unreadableItemCount = unreadableItemCount
        self.version = version
    }

    /// Resolved URL of the next page in a paginated feed (`rel="next"`), if present.
    public var nextURL: URL? {
        links.first(where: { $0.hasRel("next") })?.href
    }
}

// MARK: - Internal URL & Date Helpers

enum OPDSURLResolver {
    private static let lbraceToken = "__OPDS_LBRACE__"
    private static let rbraceToken = "__OPDS_RBRACE__"

    /// Resolves a potentially relative or URI-templated `href` against `baseURL`.
    static func resolve(
        rawHref: String,
        relativeTo baseURL: URL,
        isTemplatedHint: Bool = false
    ) -> (url: URL, template: String?, isTemplated: Bool)? {
        let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let containsBraces = trimmed.contains("{") || trimmed.contains("}")
        let isTemplated = isTemplatedHint || containsBraces

        let candidate = trimmed
            .replacingOccurrences(of: "{", with: lbraceToken)
            .replacingOccurrences(of: "}", with: rbraceToken)

        let resolvedRaw: URL?
        if let direct = URL(string: candidate, relativeTo: baseURL)?.absoluteURL {
            resolvedRaw = direct
        } else if let encoded = candidate.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
                  let fallback = URL(string: encoded, relativeTo: baseURL)?.absoluteURL
        {
            resolvedRaw = fallback
        } else {
            resolvedRaw = nil
        }

        guard let resolved = resolvedRaw else { return nil }

        if isTemplated {
            let absolute = resolved.absoluteString
            let restoredTemplate = absolute
                .replacingOccurrences(of: lbraceToken, with: "{")
                .replacingOccurrences(of: rbraceToken, with: "}")
            let encodedURLString = absolute
                .replacingOccurrences(of: lbraceToken, with: "%7B")
                .replacingOccurrences(of: rbraceToken, with: "%7D")
            guard let encodedURL = URL(string: encodedURLString) else { return nil }
            return (url: encodedURL, template: restoredTemplate, isTemplated: true)
        }

        return (url: resolved, template: nil, isTemplated: false)
    }

    static func parseISO8601Date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: trimmed) {
            return date
        }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: trimmed) {
            return date
        }
        iso.formatOptions = [.withFullDate]
        return iso.date(from: trimmed)
    }
}
