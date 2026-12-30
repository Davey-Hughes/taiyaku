import CoreModels
import Foundation

/// Pure-Swift parser for OPDS 1.2 + OPDS-PSE Atom XML feeds using `Foundation.XMLParser`.
public struct OPDS1Parser: Sendable {
    public init() {}

    /// Parses an OPDS 1.2 Atom XML feed and resolves all relative links against `baseURL`.
    ///
    /// `XMLParser` refuses a whole feed for one character that XML forbids, and Stump copies such characters
    /// from a book's metadata. A feed that fails is read once more without them, so that it keeps its books.
    public func parse(data: Data, baseURL: URL) throws -> OPDSFeed {
        do {
            return try parseStrictly(data: data, baseURL: baseURL)
        } catch {
            guard let allowed = Self.removingForbiddenCharacters(from: data) else { throw error }
            return try parseStrictly(data: allowed, baseURL: baseURL)
        }
    }

    /// The feed without the characters outside XML 1.0's `Char`, or nil when it has none or is not UTF-8.
    private static func removingForbiddenCharacters(from data: Data) -> Data? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        var allowed = String.UnicodeScalarView()
        allowed.append(contentsOf: text.unicodeScalars.filter { scalar in
            switch scalar.value {
            case 0x09, 0x0A, 0x0D: true
            case ..<0x20, 0xFFFE, 0xFFFF: false
            default: true
            }
        })
        return allowed.count < text.unicodeScalars.count ? Data(String(allowed).utf8) : nil
    }

    private func parseStrictly(data: Data, baseURL: URL) throws -> OPDSFeed {
        let delegate = AtomXMLDelegate(baseURL: baseURL)
        let xmlParser = XMLParser(data: data)
        xmlParser.shouldProcessNamespaces = true
        xmlParser.shouldReportNamespacePrefixes = true
        xmlParser.delegate = delegate

        guard xmlParser.parse() else {
            let reason = xmlParser.parserError?.localizedDescription ?? "Malformed XML"
            throw OPDSError.invalidFeed("Failed to parse OPDS 1.2 Atom XML: \(reason)")
        }

        guard delegate.sawFeedRoot else {
            throw OPDSError.invalidFeed("XML document does not contain an Atom <feed> root element")
        }

        return OPDSFeed(
            id: delegate.feedID,
            title: delegate.feedTitle,
            updatedAt: OPDSURLResolver.parseISO8601Date(delegate.feedUpdated),
            baseURL: baseURL,
            links: delegate.feedLinks,
            navigation: delegate.navigationLinks,
            groups: [],
            publications: delegate.publications,
            unreadableItemCount: delegate.unreadableItemCount,
            version: .v1
        )
    }
}

// MARK: - XMLParserDelegate Implementation

private final class AtomXMLDelegate: NSObject, XMLParserDelegate {
    private static let pseNamespaceURI = "http://vaemendis.net/opds-pse/ns"
    private static let threadNamespaceURI = "http://purl.org/syndication/thread/1.0"

    let baseURL: URL
    var sawFeedRoot = false
    var feedID: String?
    var feedTitle = ""
    var feedUpdated: String?
    var feedLinks: [OPDSLink] = []
    var navigationLinks: [OPDSLink] = []
    var publications: [OPDSPublication] = []
    var unreadableItemCount = 0

    private var elementStack: [String] = []
    private var currentText = ""
    private var psePrefixes: [String] = ["pse"]
    private var prefixStack: [(prefix: String, uri: String)] = []

    private var currentEntry: EntryBuilder?
    private var insideAuthor = false
    private var publicationIndex = 0

    /// Whether the parser is in the `content` of an entry, which can have elements of its own.
    private var isInContent: Bool {
        currentEntry != nil && elementStack.count >= 3 && elementStack[2] == "content"
    }

    init(baseURL: URL) {
        self.baseURL = baseURL
    }

    func parser(
        _ parser: XMLParser,
        didStartMappingPrefix prefix: String,
        toURI namespaceURI: String
    ) {
        prefixStack.append((prefix: prefix, uri: namespaceURI))
        if namespaceURI.lowercased() == Self.pseNamespaceURI, !prefix.isEmpty {
            psePrefixes.append(prefix)
        }
    }

    func parser(_ parser: XMLParser, didEndMappingPrefix prefix: String) {
        if let idx = prefixStack.lastIndex(where: { $0.prefix == prefix }) {
            let removed = prefixStack.remove(at: idx)
            if removed.uri.lowercased() == Self.pseNamespaceURI,
               let pseIdx = psePrefixes.lastIndex(of: prefix),
               pseIdx > 0
            {
                psePrefixes.remove(at: pseIdx)
            }
        }
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String]
    ) {
        let localName = elementName.lowercased()
        elementStack.append(localName)
        currentText = ""
        separateContent()

        if elementStack.count == 1 && localName == "feed" {
            sawFeedRoot = true
            return
        }

        if elementStack.count == 2 && localName == "entry" {
            currentEntry = EntryBuilder()
            return
        }

        if localName == "author" {
            insideAuthor = true
            return
        }

        if localName == "link" {
            currentEntry?.hasLink = true
            if let link = parseLink(attributes: attributeDict) {
                if currentEntry != nil {
                    currentEntry?.links.append(link)
                } else if elementStack.count == 2 {
                    feedLinks.append(link)
                }
            } else if !Self.rels(of: attributeDict).contains(where: OPDSLink.isCoverRelation) {
                // Without its cover an entry is still whole.
                if currentEntry != nil {
                    currentEntry?.isMalformed = true
                } else {
                    unreadableItemCount += 1
                }
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        append(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) {
            append(text)
        }
    }

    private func append(_ text: String) {
        currentText.append(text)
        if isInContent { currentEntry?.content.append(text) }
    }

    /// Keeps the text of two elements apart, or the numbers of two list items would read as one.
    private func separateContent() {
        if isInContent { currentEntry?.content.append(" ") }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let localName = elementName.lowercased()
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        separateContent()

        if var entry = currentEntry {
            if insideAuthor {
                if localName == "name" && !text.isEmpty {
                    entry.authors.append(text)
                } else if localName == "author" {
                    insideAuthor = false
                }
                currentEntry = entry
            } else if localName == "entry" && elementStack.count == 2 {
                finalizeEntry(entry)
                currentEntry = nil
            } else if elementStack.count == 3 {
                switch localName {
                case "id":
                    if !text.isEmpty { entry.id = text }
                case "title":
                    entry.title = text
                case "updated":
                    if !text.isEmpty { entry.updated = text }
                case "summary":
                    if !text.isEmpty { entry.summary = text }
                case "content":
                    if entry.summary == nil && !text.isEmpty {
                        entry.summary = text
                    }
                case "extent":
                    if let count = Int(text), count > 0 {
                        entry.pageCount = count
                    }
                default:
                    break
                }
                currentEntry = entry
            }
        } else if elementStack.count == 2 {
            switch localName {
            case "id":
                if !text.isEmpty { feedID = text }
            case "title":
                feedTitle = text
            case "updated":
                if !text.isEmpty { feedUpdated = text }
            case "author":
                insideAuthor = false
            default:
                break
            }
        } else if localName == "author" {
            insideAuthor = false
        }

        if !elementStack.isEmpty {
            elementStack.removeLast()
        }
        currentText = ""
    }

    // MARK: - Helpers

    private func parseLink(attributes: [String: String]) -> OPDSLink? {
        guard let rawHref = attributes["href"], !rawHref.isEmpty else { return nil }

        let rels = Self.rels(of: attributes)
        let isPSE = rels.contains { rel in
            let lower = rel.lowercased()
            return lower == "http://vaemendis.net/opds-pse/stream" || lower == "pse:stream"
        }

        guard let resolved = OPDSURLResolver.resolve(
            rawHref: rawHref,
            relativeTo: baseURL,
            isTemplatedHint: isPSE
        ) else {
            return nil
        }

        let pseCount = isPSE ? pseAttribute(named: "count", in: attributes).flatMap(Int.init) : nil
        let pseLastRead = isPSE ? pseAttribute(named: "lastRead", in: attributes).flatMap(Int.init) : nil
        let pseLastReadDate = isPSE
            ? OPDSURLResolver.parseISO8601Date(pseAttribute(named: "lastReadDate", in: attributes))
            : nil

        return OPDSLink(
            href: resolved.url,
            hrefTemplate: resolved.template,
            title: attributes["title"],
            type: attributes["type"],
            rels: rels,
            templated: resolved.isTemplated,
            pageCount: pseCount,
            lastRead: pseLastRead,
            lastReadDate: pseLastReadDate,
            listedCount: threadCount(in: attributes)
        )
    }

    private func threadCount(in attributes: [String: String]) -> Int? {
        let prefixes = prefixStack.filter { $0.uri == Self.threadNamespaceURI }.map(\.prefix)
        return prefixes.lazy.compactMap { attributes["\($0):count"].flatMap(Int.init) }.first
    }

    /// The text's whole number, or nil when it has none or several.
    private static func onlyNumber(in text: String) -> Int? {
        let numbers = text.split { !("0"..."9").contains($0) }
        return numbers.count == 1 ? Int(numbers[0]) : nil
    }

    private static func rels(of attributes: [String: String]) -> [String] {
        (attributes["rel"] ?? "")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    private func pseAttribute(named localName: String, in attributes: [String: String]) -> String? {
        for prefix in psePrefixes.reversed() {
            if let value = attributes["\(prefix):\(localName)"] {
                return value
            }
        }
        let suffix = ":\(localName)"
        for (key, value) in attributes where key.hasSuffix(suffix) || key == localName {
            return value
        }
        return nil
    }

    private func finalizeEntry(_ entry: EntryBuilder) {
        if entry.isMalformed || !entry.hasLink {
            unreadableItemCount += 1
        }
        let isPublication = entry.links.contains { link in
            link.isAcquisition
                || link.isPSEStream
                || Self.isDirectPublicationType(link.normalizedMediaType)
        }

        if isPublication {
            let images = entry.links.filter { link in
                link.hasRel("http://opds-spec.org/image")
                    || link.hasRel("http://opds-spec.org/image/thumbnail")
                    || link.hasRel("cover")
            }

            let collectionLink = entry.links.first { $0.hasRel("collection") }
            let seriesInfo: OPDSSeriesInfo? = collectionLink.flatMap { link in
                guard let name = link.title, !name.isEmpty else { return nil }
                return OPDSSeriesInfo(name: name, href: link.href)
            }

            let identifier = entry.id
                ?? entry.links.first(where: \.isAcquisition)?.href.absoluteString
                ?? "\(baseURL.absoluteString)#entry-\(publicationIndex)"
            publicationIndex += 1

            let publication = OPDSPublication(
                id: identifier,
                title: entry.title.isEmpty ? Volume.untitled : entry.title,
                authors: entry.authors,
                summary: entry.summary,
                updatedAt: OPDSURLResolver.parseISO8601Date(entry.updated),
                pageCount: entry.pageCount ?? entry.links.first(where: \.isPSEStream)?.pageCount,
                series: seriesInfo,
                links: entry.links,
                images: images,
                readingOrder: []
            )
            publications.append(publication)
            return
        }

        // Otherwise treat as a navigation entry (subsection / catalog drill-down).
        let primaryNav = entry.links.first(where: { $0.hasRel("subsection") })
            ?? entry.links.first(where: { !$0.isImage && $0.isFeedLink })
            ?? entry.links.first(where: { !$0.isImage })

        // Calibre lists a book that has no file with its cover alone.
        guard let navLink = primaryNav else { return }

        let coverURL = entry.links.first(where: { $0.hasRel("http://opds-spec.org/image") })?.href
            ?? entry.links.first(where: { $0.hasRel("http://opds-spec.org/image/thumbnail") })?.href

        let normalizedNav = OPDSLink(
            href: navLink.href,
            hrefTemplate: navLink.hrefTemplate,
            title: entry.title.isEmpty ? navLink.title : entry.title,
            type: navLink.type,
            rels: navLink.rels,
            templated: navLink.templated,
            pageCount: navLink.pageCount,
            lastRead: navLink.lastRead,
            lastReadDate: navLink.lastReadDate,
            width: navLink.width,
            height: navLink.height,
            numberOfItems: navLink.numberOfItems,
            coverURL: coverURL,
            identifier: entry.id,
            updated: entry.updated,
            listedCount: navLink.listedCount ?? Self.onlyNumber(in: entry.content)
        )
        navigationLinks.append(normalizedNav)
    }

    private static func isDirectPublicationType(_ mediaType: String?) -> Bool {
        guard let mediaType else { return false }
        return mediaType == "application/epub+zip"
            || mediaType == "application/vnd.comicbook+zip"
            || mediaType == "application/x-cbz"
            || mediaType == "application/vnd.comicbook-rar"
            || mediaType == "application/vnd.comicbook+rar"
            || mediaType == "application/x-cbr"
            || mediaType == "application/pdf"
    }
}

private struct EntryBuilder {
    var id: String?
    var title = ""
    var updated: String?
    var summary: String?
    var content = ""
    var authors: [String] = []
    var pageCount: Int?
    var links: [OPDSLink] = []
    /// Also counts links that are malformed.
    var hasLink = false
    var isMalformed = false
}
