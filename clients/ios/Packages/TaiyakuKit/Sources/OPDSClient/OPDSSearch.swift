import CoreModels
import Foundation

/// How a server is searched, as its first feed says.
public enum OPDSSearchSupport: Codable, Sendable, Hashable {
    case none
    /// An OpenSearch file that holds the address and is not read yet.
    case description(URL)
    /// The address to search at, with a place for the query.
    case template(String)

    private static let openSearchType = "application/opensearchdescription+xml"

    public init(rootFeed: OPDSFeed) {
        let links = rootFeed.links.filter { $0.hasRel("search") }
        // A search for a browser must not win over an OpenSearch file.
        let templates = links.filter { $0.normalizedMediaType != "text/html" }.compactMap(\.hrefTemplate)
        if let template = templates.first(where: OPDSSearchTemplate.takesQuery) {
            self = .template(template)
        } else if let file = links.first(where: { $0.normalizedMediaType == Self.openSearchType }) {
            self = .description(file.href)
        } else {
            self = .none
        }
    }

    public var canSearch: Bool {
        self != OPDSSearchSupport.none
    }
}

/// One thing that a server found.
public enum OPDSSearchHit: Sendable, Hashable {
    case series(OPDSLink)
    case book(OPDSPublication)
}

extension OPDSAdapter {
    /// A server can answer with far more than anyone looks through.
    private static let maxSearchHits = 50

    public func searchSupport(rootURL: URL, authHeader: SourceAuthorization?) async throws -> OPDSSearchSupport {
        let (_, feed) = try await detectAndFetchFeed(url: rootURL, authHeader: authHeader)
        return OPDSSearchSupport(rootFeed: feed)
    }

    /// Reads the OpenSearch file of a `.description`. Returns any other state as it is.
    public func resolved(
        _ support: OPDSSearchSupport,
        authHeader: SourceAuthorization?
    ) async throws -> OPDSSearchSupport {
        guard case .description(let url) = support else { return support }
        let (data, response) = try await requestFeed(url: url, authHeader: authHeader, allowCookies: true)
        try Self.validateSuccess(response, data: data)
        // A sign-in page must not pass for a server without a search.
        if let contentType = response.value(forHTTPHeaderField: "Content-Type") {
            let mediaType = Self.mediaType(of: contentType)
            if mediaType == "text/html" || Self.signInTypes.contains(mediaType) {
                throw OPDSError.unauthorized
            }
        }
        let template = try OpenSearchDescription.feedTemplate(in: data, baseURL: response.url ?? url)
        return template.map(OPDSSearchSupport.template) ?? OPDSSearchSupport.none
    }

    /// The series and books on the first page of the server's answer. Within one section the series come before the
    /// books, because `OPDSFeed` keeps them in two lists.
    public func search(
        _ query: String,
        template: String,
        authHeader: SourceAuthorization?
    ) async throws -> [OPDSSearchHit] {
        guard let url = Self.searchURL(template: template, query: query) else {
            throw OPDSError.invalidURL(template)
        }
        let (_, feed) = try await detectAndFetchFeed(url: url, authHeader: authHeader)
        let sections = [(feed.navigation, feed.publications)] + feed.groups.map { ($0.navigation, $0.publications) }
        let hits = sections.flatMap { navigation, publications in
            // Libraries, collections and read lists are not shown.
            navigation.filter { CatalogList.isOneSeries(at: $0.href) }.map(OPDSSearchHit.series)
                + publications.map(OPDSSearchHit.book)
        }
        return Array(hits.prefix(Self.maxSearchHits))
    }

    static func searchURL(template: String, query: String) -> URL? {
        URL(string: OPDSSearchTemplate.expand(template, query: query))
    }
}

/// The variables of a search address, as URI Templates (RFC 6570) and OpenSearch write them.
private enum OPDSSearchTemplate {
    private static let queryNames: Set<String> = ["query", "searchTerms", "q"]
    /// What RFC 3986 reserves nowhere. Anything else in a query could be read as part of the address.
    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    static func takesQuery(_ template: String) -> Bool {
        expressions(in: template).contains { !queryNames.isDisjoint(with: $0.names) }
    }

    /// Puts `query` in its places and leaves out every other variable.
    static func expand(_ template: String, query: String) -> String {
        let value = query.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
        var expanded = template
        for expression in expressions(in: template).reversed() {
            let named = expression.names.filter(queryNames.contains)
            let replacement: String
            if let mark = expression.mark, !named.isEmpty {
                replacement = String(mark) + named.map { "\($0)=\(value)" }.joined(separator: "&")
            } else {
                replacement = named.map { _ in value }.joined(separator: ",")
            }
            expanded.replaceSubrange(expression.range, with: replacement)
        }
        return expanded
    }

    private struct Expression {
        let range: Range<String.Index>
        /// `?` or `&`, which write each variable with its name.
        let mark: Character?
        let names: [String]
    }

    private static func expressions(in template: String) -> [Expression] {
        template.ranges(of: /\{[^{}]*\}/).map { range in
            var body = template[range].dropFirst().dropLast()
            let mark = body.first.flatMap { "?&".contains($0) ? $0 : nil }
            if mark != nil { body.removeFirst() }
            let names = body.split(separator: ",").map { name in
                // OpenSearch marks an optional variable with a "?" at its end.
                String(name.hasSuffix("?") ? name.dropLast() : name)
            }
            return Expression(range: range, mark: mark, names: names)
        }
    }
}

/// An OpenSearch description file, which lists the addresses a server can be searched at.
private final class OpenSearchDescription: NSObject, XMLParserDelegate {
    private var depth = 0
    private var root: String?
    private var template: String?

    /// The address that answers with a feed, or nil when the file names none.
    static func feedTemplate(in data: Data, baseURL: URL) throws -> String? {
        let description = OpenSearchDescription()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = description
        let isWellFormed = parser.parse()
        guard isWellFormed, description.root == "OpenSearchDescription" else {
            throw OPDSError.invalidFeed("Not an OpenSearch description")
        }
        return description.template.flatMap {
            OPDSURLResolver.resolve(rawHref: $0, relativeTo: baseURL, isTemplatedHint: true)?.template
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        depth += 1
        if depth == 1 {
            root = elementName
        } else if depth == 2, elementName == "Url", template == nil,
                  let type = attributeDict["type"],
                  ["application/atom+xml", "application/opds+json"].contains(OPDSAdapter.mediaType(of: type)),
                  let written = attributeDict["template"], OPDSSearchTemplate.takesQuery(written)
        {
            template = written
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        depth -= 1
    }
}
