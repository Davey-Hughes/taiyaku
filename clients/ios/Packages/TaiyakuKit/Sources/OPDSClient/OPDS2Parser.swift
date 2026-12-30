import CoreModels
import Foundation

/// Pure-Swift parser for OPDS 2.0 (Readium Web Publication Manifest JSON) feeds.
public struct OPDS2Parser: Sendable {
    public init() {}

    /// Parses an OPDS 2.0 JSON feed and resolves all relative links against `baseURL`.
    public func parse(data: Data, baseURL: URL) throws -> OPDSFeed {
        let decoded: RawOPDS2Feed
        do {
            decoded = try JSONDecoder().decode(RawOPDS2Feed.self, from: OPDSFeedNumber.shorteningNumbers(in: data))
        } catch {
            throw OPDSError.invalidFeed("Failed to decode OPDS 2.0 JSON: \(error.localizedDescription)")
        }
        // A sign-in document also has a title and links.
        guard decoded.authentication == nil else {
            throw OPDSError.unauthorized
        }

        let hasAnyFeedField = decoded.metadata != nil
            || decoded.links != nil
            || decoded.navigation != nil
            || decoded.groups != nil
            || decoded.publications != nil
        guard hasAnyFeedField else {
            throw OPDSError.invalidFeed("JSON payload is missing OPDS 2.0 feed keys")
        }

        let title = decoded.metadata?.title?.preferredValue ?? ""
        var mapper = Mapper(baseURL: baseURL)
        let feedLinks = mapper.links(decoded.links)
        let navigation = mapper.links(decoded.navigation)
        let groups = mapper.readable(decoded.groups).map { _, group in
            OPDSGroup(
                title: group.metadata?.title?.preferredValue ?? "",
                links: mapper.links(group.links),
                navigation: mapper.links(group.navigation),
                publications: mapper.publications(group.publications),
                numberOfItems: group.metadata?.numberOfItems
            )
        }
        let publications = mapper.publications(decoded.publications)

        return OPDSFeed(
            id: decoded.metadata?.identifier,
            title: title,
            updatedAt: OPDSURLResolver.parseISO8601Date(decoded.metadata?.modified ?? decoded.metadata?.published),
            baseURL: baseURL,
            links: feedLinks,
            navigation: navigation,
            groups: groups,
            publications: publications,
            unreadableItemCount: mapper.unreadableItemCount,
            version: .v2
        )
    }

    /// Parses a standalone Readium WebPub / Divina publication manifest JSON document.
    public func parsePublication(data: Data, baseURL: URL) throws -> OPDSPublication {
        let decoded: RawOPDS2Publication
        do {
            decoded = try JSONDecoder().decode(RawOPDS2Publication.self, from: OPDSFeedNumber.shorteningNumbers(in: data))
        } catch {
            throw OPDSError.invalidFeed("Failed to decode OPDS 2.0 publication manifest: \(error.localizedDescription)")
        }
        var mapper = Mapper(baseURL: baseURL)
        return mapper.publication(decoded, fallbackIndex: 0)
    }
}

// MARK: - Mapping

/// Resolves what one document holds, and counts the entries that cannot be read.
private struct Mapper {
    let baseURL: URL
    private(set) var unreadableItemCount = 0

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    /// The readable elements with their places in the document, which some identifiers are made from.
    mutating func readable<Element>(_ elements: [Attempt<Element>]?) -> [(index: Int, value: Element)] {
        (elements ?? []).enumerated().compactMap { index, element in
            guard let value = element.value else {
                unreadableItemCount += 1
                return nil
            }
            return (index, value)
        }
    }

    mutating func links(_ raw: [Attempt<RawOPDS2Link>]?) -> [OPDSLink] {
        readable(raw).compactMap { _, link in
            let mapped = Self.mapLink(link, baseURL: baseURL)
            // Without its cover an entry is still whole.
            if mapped == nil, link.rel?.values.contains(where: OPDSLink.isCoverRelation) != true {
                unreadableItemCount += 1
            }
            return mapped
        }
    }

    mutating func publications(_ raw: [Attempt<RawOPDS2Publication>]?) -> [OPDSPublication] {
        readable(raw).map { index, raw in publication(raw, fallbackIndex: index) }
    }

    mutating func publication(_ raw: RawOPDS2Publication, fallbackIndex: Int) -> OPDSPublication {
        let links = links(raw.links)
        let images = (raw.images ?? []).compactMap(\.value).compactMap { Self.mapLink($0, baseURL: baseURL) }
        var readingOrder = (raw.readingOrder ?? []).compactMap(\.value).compactMap { Self.mapLink($0, baseURL: baseURL) }
        if readingOrder.count != raw.readingOrder?.count ?? 0 {
            // The pages after a missing one would have the wrong numbers.
            readingOrder = []
            unreadableItemCount += 1
        }
        if raw.metadata?.belongsTo?.isUnreadable == true {
            unreadableItemCount += 1
        }

        let title = raw.metadata?.title?.preferredValue ?? Volume.untitled
        // Not `hasRel`: the ID of every volume whose feed writes the relation in another way would change.
        let identifier = raw.metadata?.identifier
            ?? links.first(where: { $0.rels.contains { $0.lowercased() == "self" } })?.href.absoluteString
            ?? links.first(where: \.isAcquisition)?.href.absoluteString
            ?? "\(baseURL.absoluteString)#pub-\(fallbackIndex)"

        let seriesInfo = Self.mapSeriesInfo(raw.metadata?.belongsTo, baseURL: baseURL)
        let authors = raw.metadata?.author?.names ?? []
        let updatedAt = OPDSURLResolver.parseISO8601Date(raw.metadata?.modified ?? raw.metadata?.published)

        return OPDSPublication(
            id: identifier,
            title: title,
            authors: authors,
            summary: raw.metadata?.description,
            updatedAt: updatedAt,
            pageCount: raw.metadata?.numberOfPages,
            series: seriesInfo,
            links: links,
            images: images,
            readingOrder: readingOrder
        )
    }

    private static func mapSeriesInfo(
        _ belongsTo: RawBelongsTo?,
        baseURL: URL
    ) -> OPDSSeriesInfo? {
        guard let rawSeries = belongsTo?.series?.entries.first ?? belongsTo?.collection?.entries.first else {
            return nil
        }
        guard !rawSeries.name.isEmpty else { return nil }
        let href = rawSeries.links?
            .compactMap(\.value)
            .compactMap { mapLink($0, baseURL: baseURL) }
            .first?
            .href
        return OPDSSeriesInfo(
            name: rawSeries.name,
            identifier: rawSeries.identifier,
            position: rawSeries.position,
            href: href
        )
    }

    private static func mapLink(_ raw: RawOPDS2Link, baseURL: URL) -> OPDSLink? {
        guard let href = raw.href, let resolved = OPDSURLResolver.resolve(
            rawHref: href,
            relativeTo: baseURL,
            isTemplatedHint: raw.templated == true
        ) else {
            return nil
        }
        let rels = raw.rel?.values ?? []
        let numberOfItems = raw.properties?.numberOfItems
        let pseCount = raw.properties?.pageCount ?? numberOfItems

        return OPDSLink(
            href: resolved.url,
            hrefTemplate: resolved.template,
            title: raw.title,
            type: raw.type,
            rels: rels,
            templated: resolved.isTemplated,
            pageCount: pseCount,
            width: raw.width,
            height: raw.height,
            numberOfItems: numberOfItems
        )
    }
}

// MARK: - Raw RWPM / OPDS 2.0 JSON DTOs

/// An element that can fail to decode without taking the array it is in along.
private struct Attempt<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? Value(from: decoder)
    }
}

private struct RawOPDS2Feed: Decodable {
    /// Only in an OPDS authentication document, which a server can send in place of a feed.
    let authentication: Attempt<String>?
    let metadata: RawOPDS2Metadata?
    let links: [Attempt<RawOPDS2Link>]?
    let navigation: [Attempt<RawOPDS2Link>]?
    let groups: [Attempt<RawOPDS2Group>]?
    let publications: [Attempt<RawOPDS2Publication>]?
}

private struct RawOPDS2Group: Decodable {
    let metadata: RawOPDS2Metadata?
    let links: [Attempt<RawOPDS2Link>]?
    let navigation: [Attempt<RawOPDS2Link>]?
    let publications: [Attempt<RawOPDS2Publication>]?
}

private struct RawOPDS2Publication: Decodable {
    let metadata: RawOPDS2Metadata?
    let links: [Attempt<RawOPDS2Link>]?
    let images: [Attempt<RawOPDS2Link>]?
    let readingOrder: [Attempt<RawOPDS2Link>]?
}

private struct RawOPDS2Metadata: Decodable {
    let identifier: String?
    let title: RawLocalizedString?
    let modified: String?
    let published: String?
    let description: String?
    let numberOfPages: Int?
    let numberOfItems: Int?
    let author: RawContributorList?
    let belongsTo: RawBelongsTo?
}

private struct RawOPDS2Link: Decodable {
    let href: String?
    let title: String?
    let type: String?
    let rel: RawStringOrArray?
    let templated: Bool?
    let width: Int?
    let height: Int?
    let properties: RawLinkProperties?
}

private struct RawLinkProperties: Decodable {
    let numberOfItems: Int?
    let pageCount: Int?

    enum CodingKeys: String, CodingKey {
        case numberOfItems
        case pageCount = "count"
    }
}

private struct RawBelongsTo: Decodable {
    let series: RawSeriesList?
    let collection: RawSeriesList?

    /// Whether the publication names a series that cannot be read.
    var isUnreadable: Bool {
        series?.isUnreadable == true || collection?.isUnreadable == true
    }
}

private struct RawSeriesEntry: Decodable {
    let name: String
    let identifier: String?
    let position: Double?
    let links: [Attempt<RawOPDS2Link>]?

    enum CodingKeys: String, CodingKey {
        case name
        case identifier
        case position
        case links
    }

    init(
        name: String,
        identifier: String? = nil,
        position: Double? = nil,
        links: [Attempt<RawOPDS2Link>]? = nil
    ) {
        self.name = name
        self.identifier = identifier
        self.position = position
        self.links = links
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let plain = try? single.decode(String.self)
        {
            self.init(name: plain)
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let localizedName = try container.decodeIfPresent(RawLocalizedString.self, forKey: .name)
        self.init(
            name: localizedName?.preferredValue ?? "",
            identifier: try container.decodeIfPresent(String.self, forKey: .identifier),
            // The position only sorts, so a strange one does not cost the volume its series.
            position: (try? container.decodeIfPresent(RawFlexibleDouble.self, forKey: .position))?.value,
            links: try container.decodeIfPresent([Attempt<RawOPDS2Link>].self, forKey: .links)
        )
    }
}

private struct RawSeriesList: Decodable {
    let entries: [RawSeriesEntry]
    let isUnreadable: Bool

    init(from decoder: Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([RawSeriesEntry].self) {
            self.entries = array
            self.isUnreadable = false
        } else if let single = try? decoder.singleValueContainer().decode(RawSeriesEntry.self) {
            self.entries = [single]
            self.isUnreadable = false
        } else {
            self.entries = []
            self.isUnreadable = true
        }
    }
}

private struct RawLocalizedString: Decodable {
    let preferredValue: String

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let plain = try? container.decode(String.self) {
            self.preferredValue = plain
            return
        }
        if let map = try? container.decode([String: String].self) {
            if let en = map["en"], !en.isEmpty {
                self.preferredValue = en
            } else if let ja = map["ja"], !ja.isEmpty {
                self.preferredValue = ja
            } else if let firstKey = map.keys.sorted().first, let first = map[firstKey] {
                self.preferredValue = first
            } else {
                self.preferredValue = ""
            }
            return
        }
        self.preferredValue = ""
    }
}

private struct RawStringOrArray: Decodable {
    let values: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let single = try? container.decode(String.self) {
            self.values = single
                .split(whereSeparator: \.isWhitespace)
                .map(String.init)
        } else if let array = try? container.decode([String].self) {
            self.values = array
        } else {
            self.values = []
        }
    }
}

private struct RawContributor: Decodable {
    let name: String

    enum CodingKeys: String, CodingKey {
        case name
    }

    init(from decoder: Decoder) throws {
        if let single = try? decoder.singleValueContainer(),
           let plain = try? single.decode(String.self)
        {
            self.name = plain
            return
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(RawLocalizedString.self, forKey: .name)?.preferredValue ?? ""
    }
}

private struct RawContributorList: Decodable {
    let names: [String]

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let list = try? container.decode([RawContributor].self) {
            self.names = list.map(\.name).filter { !$0.isEmpty }
        } else if let single = try? container.decode(RawContributor.self), !single.name.isEmpty {
            self.names = [single.name]
        } else {
            self.names = []
        }
    }
}

private struct RawFlexibleDouble: Decodable {
    let value: Double

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let dbl = try? container.decode(Double.self) {
            self.value = dbl
        } else if let intVal = try? container.decode(Int.self) {
            self.value = Double(intVal)
        } else if let str = try? container.decode(String.self), let parsed = OPDSFeedNumber.value(of: str) {
            self.value = parsed
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid numeric value")
        }
    }
}
