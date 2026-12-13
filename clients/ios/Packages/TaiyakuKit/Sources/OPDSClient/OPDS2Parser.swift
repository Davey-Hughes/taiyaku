import Foundation

/// Pure-Swift parser for OPDS 2.0 (Readium Web Publication Manifest JSON) feeds.
public struct OPDS2Parser: Sendable {
    public init() {}

    /// Parses an OPDS 2.0 JSON feed and resolves all relative links against `baseURL`.
    public func parse(data: Data, baseURL: URL) throws -> OPDSFeed {
        let decoded: RawOPDS2Feed
        do {
            decoded = try JSONDecoder().decode(RawOPDS2Feed.self, from: data)
        } catch {
            throw OPDSError.invalidFeed("Failed to decode OPDS 2.0 JSON: \(error.localizedDescription)")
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
        let feedLinks = (decoded.links ?? []).compactMap { Self.mapLink($0, baseURL: baseURL) }
        let navigation = (decoded.navigation ?? []).compactMap { Self.mapLink($0, baseURL: baseURL) }
        let groups = (decoded.groups ?? []).map { group in
            OPDSGroup(
                title: group.metadata?.title?.preferredValue ?? "",
                links: (group.links ?? []).compactMap { Self.mapLink($0, baseURL: baseURL) },
                navigation: (group.navigation ?? []).compactMap { Self.mapLink($0, baseURL: baseURL) },
                publications: (group.publications ?? []).enumerated().map { idx, pub in
                    Self.mapPublication(pub, baseURL: baseURL, fallbackIndex: idx)
                },
                numberOfItems: group.metadata?.numberOfItems
            )
        }
        let publications = (decoded.publications ?? []).enumerated().map { idx, pub in
            Self.mapPublication(pub, baseURL: baseURL, fallbackIndex: idx)
        }

        return OPDSFeed(
            id: decoded.metadata?.identifier,
            title: title,
            updatedAt: OPDSURLResolver.parseISO8601Date(decoded.metadata?.modified ?? decoded.metadata?.published),
            baseURL: baseURL,
            links: feedLinks,
            navigation: navigation,
            groups: groups,
            publications: publications
        )
    }

    /// Parses a standalone Readium WebPub / Divina publication manifest JSON document.
    public func parsePublication(data: Data, baseURL: URL) throws -> OPDSPublication {
        let decoded: RawOPDS2Publication
        do {
            decoded = try JSONDecoder().decode(RawOPDS2Publication.self, from: data)
        } catch {
            throw OPDSError.invalidFeed("Failed to decode OPDS 2.0 publication manifest: \(error.localizedDescription)")
        }
        return Self.mapPublication(decoded, baseURL: baseURL, fallbackIndex: 0)
    }

    // MARK: - Mapping

    private static func mapPublication(
        _ raw: RawOPDS2Publication,
        baseURL: URL,
        fallbackIndex: Int
    ) -> OPDSPublication {
        let links = (raw.links ?? []).compactMap { mapLink($0, baseURL: baseURL) }
        let images = (raw.images ?? []).compactMap { mapLink($0, baseURL: baseURL) }
        let readingOrder = (raw.readingOrder ?? []).compactMap { mapLink($0, baseURL: baseURL) }

        let title = raw.metadata?.title?.preferredValue ?? "Untitled"
        let identifier = raw.metadata?.identifier
            ?? links.first(where: { $0.hasRel("self") })?.href.absoluteString
            ?? links.first(where: \.isAcquisition)?.href.absoluteString
            ?? "\(baseURL.absoluteString)#pub-\(fallbackIndex)"

        let seriesInfo = mapSeriesInfo(raw.metadata?.belongsTo, baseURL: baseURL)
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
        guard let resolved = OPDSURLResolver.resolve(
            rawHref: raw.href,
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

private struct RawOPDS2Feed: Decodable {
    let metadata: RawOPDS2Metadata?
    let links: [RawOPDS2Link]?
    let navigation: [RawOPDS2Link]?
    let groups: [RawOPDS2Group]?
    let publications: [RawOPDS2Publication]?
}

private struct RawOPDS2Group: Decodable {
    let metadata: RawOPDS2Metadata?
    let links: [RawOPDS2Link]?
    let navigation: [RawOPDS2Link]?
    let publications: [RawOPDS2Publication]?
}

private struct RawOPDS2Publication: Decodable {
    let metadata: RawOPDS2Metadata?
    let links: [RawOPDS2Link]?
    let images: [RawOPDS2Link]?
    let readingOrder: [RawOPDS2Link]?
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
    let href: String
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
}

private struct RawSeriesEntry: Decodable {
    let name: String
    let identifier: String?
    let position: Double?
    let links: [RawOPDS2Link]?

    enum CodingKeys: String, CodingKey {
        case name
        case identifier
        case position
        case links
    }

    init(name: String, identifier: String? = nil, position: Double? = nil, links: [RawOPDS2Link]? = nil) {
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
            position: try container.decodeIfPresent(RawFlexibleDouble.self, forKey: .position)?.value,
            links: try container.decodeIfPresent([RawOPDS2Link].self, forKey: .links)
        )
    }
}

private struct RawSeriesList: Decodable {
    let entries: [RawSeriesEntry]

    init(from decoder: Decoder) throws {
        if let array = try? decoder.singleValueContainer().decode([RawSeriesEntry].self) {
            self.entries = array
        } else if let single = try? decoder.singleValueContainer().decode(RawSeriesEntry.self) {
            self.entries = [single]
        } else {
            self.entries = []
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
        } else if let str = try? container.decode(String.self), let parsed = Double(str) {
            self.value = parsed
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid numeric value")
        }
    }
}
