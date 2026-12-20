import Foundation

/// Wire document returned by `GET /api/works/{work}/book`.
public struct TaiyakuBookDocument: Sendable, Equatable, Codable {
    public let title: String
    public let hub: String?
    public let editions: [String: TaiyakuBookEdition]
    public let alignments: [TaiyakuBookAlignment]

    public init(
        title: String,
        hub: String?,
        editions: [String: TaiyakuBookEdition],
        alignments: [TaiyakuBookAlignment]
    ) {
        self.title = title
        self.hub = hub
        self.editions = editions
        self.alignments = alignments
    }
}

/// One book edition entry inside `TaiyakuBookDocument`.
public struct TaiyakuBookEdition: Sendable, Equatable, Codable {
    public let label: String
    public let language: String?
    public let pageProgressionDirection: String?
    public let blocks: [TaiyakuBookBlock]
    public let documentStarts: [Int]
    public let figures: [TaiyakuBookFigure]
    public let imageVersion: String?
    public let progressRevision: String?
    public let hasCharacters: Bool

    private enum CodingKeys: String, CodingKey {
        case label
        case language
        case pageProgressionDirection = "page_progression_direction"
        case blocks
        case documentStarts = "document_starts"
        case figures
        case imageVersion = "image_version"
        case progressRevision = "progress_revision"
        case hasCharacters = "characters"
    }

    public init(
        label: String,
        language: String? = nil,
        pageProgressionDirection: String? = nil,
        blocks: [TaiyakuBookBlock],
        documentStarts: [Int],
        figures: [TaiyakuBookFigure] = [],
        imageVersion: String? = nil,
        progressRevision: String? = nil,
        hasCharacters: Bool = false
    ) {
        self.label = label
        self.language = language
        self.pageProgressionDirection = pageProgressionDirection
        self.blocks = blocks
        self.documentStarts = documentStarts
        self.figures = figures
        self.imageVersion = imageVersion
        self.progressRevision = progressRevision
        self.hasCharacters = hasCharacters
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decode(String.self, forKey: .label)
        self.language = try container.decodeIfPresent(String.self, forKey: .language)
        self.pageProgressionDirection = try container.decodeIfPresent(String.self, forKey: .pageProgressionDirection)
        self.blocks = try container.decode([TaiyakuBookBlock].self, forKey: .blocks)
        self.documentStarts = try container.decode([Int].self, forKey: .documentStarts)
        self.figures = try container.decodeIfPresent([TaiyakuBookFigure].self, forKey: .figures) ?? []
        self.imageVersion = try container.decodeIfPresent(String.self, forKey: .imageVersion)
        self.progressRevision = try container.decodeIfPresent(String.self, forKey: .progressRevision)
        self.hasCharacters = try container.decodeIfPresent(Bool.self, forKey: .hasCharacters) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(label, forKey: .label)
        try container.encodeIfPresent(language, forKey: .language)
        try container.encodeIfPresent(pageProgressionDirection, forKey: .pageProgressionDirection)
        try container.encode(blocks, forKey: .blocks)
        try container.encode(documentStarts, forKey: .documentStarts)
        if !figures.isEmpty {
            try container.encode(figures, forKey: .figures)
        }
        try container.encodeIfPresent(imageVersion, forKey: .imageVersion)
        try container.encodeIfPresent(progressRevision, forKey: .progressRevision)
        if hasCharacters {
            try container.encode(true, forKey: .hasCharacters)
        }
    }
}

/// One paragraph or heading block inside a `TaiyakuBookEdition`.
public struct TaiyakuBookBlock: Sendable, Equatable, Codable {
    public let text: String
    public let heading: Bool
    public let line: Int?
    public let sentences: [[Int]]
    public let marks: [TaiyakuBookMark]

    private enum CodingKeys: String, CodingKey {
        case text
        case heading
        case line
        case sentences
        case marks
    }

    public init(
        text: String,
        heading: Bool,
        line: Int? = nil,
        sentences: [[Int]] = [],
        marks: [TaiyakuBookMark] = []
    ) {
        self.text = text
        self.heading = heading
        self.line = line
        self.sentences = sentences
        self.marks = marks
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.text = try container.decode(String.self, forKey: .text)
        self.heading = try container.decode(Bool.self, forKey: .heading)
        self.line = try container.decodeIfPresent(Int.self, forKey: .line)
        self.sentences = try container.decode([[Int]].self, forKey: .sentences)
        self.marks = try container.decodeIfPresent([TaiyakuBookMark].self, forKey: .marks) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(text, forKey: .text)
        try container.encode(heading, forKey: .heading)
        try container.encodeIfPresent(line, forKey: .line)
        try container.encode(sentences, forKey: .sentences)
        if !marks.isEmpty {
            try container.encode(marks, forKey: .marks)
        }
    }
}

/// Destination for a book link mark, inline image link, or figure link.
public struct TaiyakuBookLinkTarget: Sendable, Equatable, Codable {
    public let note: Bool
    public let block: Int?
    public let url: String?

    public init(note: Bool, block: Int? = nil, url: String? = nil) {
        self.note = note
        self.block = block
        self.url = url
    }
}

/// Inline span mark over UTF-16 offsets inside a `TaiyakuBookBlock`'s `text`.
public enum TaiyakuBookMark: Sendable, Equatable, Codable {
    case italic(start: Int, end: Int)
    case bold(start: Int, end: Int)
    case sup(start: Int, end: Int)
    case sub(start: Int, end: Int)
    case ruby(start: Int, end: Int, reading: String)
    case link(start: Int, end: Int, target: TaiyakuBookLinkTarget)
    case image(start: Int, end: Int, image: Int, alt: String, link: TaiyakuBookLinkTarget?)

    public var start: Int {
        switch self {
        case .italic(let start, _),
             .bold(let start, _),
             .sup(let start, _),
             .sub(let start, _),
             .ruby(let start, _, _),
             .link(let start, _, _),
             .image(let start, _, _, _, _):
            return start
        }
    }

    public var end: Int {
        switch self {
        case .italic(_, let end),
             .bold(_, let end),
             .sup(_, let end),
             .sub(_, let end),
             .ruby(_, let end, _),
             .link(_, let end, _),
             .image(_, let end, _, _, _):
            return end
        }
    }

    private enum CodingKeys: String, CodingKey {
        case start
        case end
        case kind
        case reading
        case note
        case block
        case url
        case image
        case alt
        case link
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let start = try container.decode(Int.self, forKey: .start)
        let end = try container.decode(Int.self, forKey: .end)
        let kind = try container.decode(String.self, forKey: .kind)

        switch kind {
        case "italic":
            self = .italic(start: start, end: end)
        case "bold":
            self = .bold(start: start, end: end)
        case "sup":
            self = .sup(start: start, end: end)
        case "sub":
            self = .sub(start: start, end: end)
        case "ruby":
            let reading = try container.decode(String.self, forKey: .reading)
            self = .ruby(start: start, end: end, reading: reading)
        case "link":
            // Server flattens `note`/`block`/`url` onto link marks rather than nesting under `link`.
            let target = try TaiyakuBookLinkTarget(from: decoder)
            self = .link(start: start, end: end, target: target)
        case "image":
            let image = try container.decode(Int.self, forKey: .image)
            let alt = try container.decode(String.self, forKey: .alt)
            let link = try container.decodeIfPresent(TaiyakuBookLinkTarget.self, forKey: .link)
            self = .image(start: start, end: end, image: image, alt: alt, link: link)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown book mark kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(start, forKey: .start)
        try container.encode(end, forKey: .end)
        switch self {
        case .italic:
            try container.encode("italic", forKey: .kind)
        case .bold:
            try container.encode("bold", forKey: .kind)
        case .sup:
            try container.encode("sup", forKey: .kind)
        case .sub:
            try container.encode("sub", forKey: .kind)
        case .ruby(_, _, let reading):
            try container.encode("ruby", forKey: .kind)
            try container.encode(reading, forKey: .reading)
        case .link(_, _, let target):
            try container.encode("link", forKey: .kind)
            try container.encode(target.note, forKey: .note)
            try container.encodeIfPresent(target.block, forKey: .block)
            try container.encodeIfPresent(target.url, forKey: .url)
        case .image(_, _, let image, let alt, let link):
            try container.encode("image", forKey: .kind)
            try container.encode(image, forKey: .image)
            try container.encode(alt, forKey: .alt)
            try container.encodeIfPresent(link, forKey: .link)
        }
    }
}

/// Between-block figure entry inside a `TaiyakuBookEdition`.
public struct TaiyakuBookFigure: Sendable, Equatable, Codable {
    public let before: Int
    public let image: Int
    public let alt: String
    public let document: Int?
    public let link: TaiyakuBookLinkTarget?
    public let isFullPage: Bool
    public let width: Int?
    public let height: Int?

    private enum CodingKeys: String, CodingKey {
        case before
        case image
        case alt
        case document
        case link
        case isFullPage = "page"
        case width
        case height
    }

    public init(
        before: Int,
        image: Int,
        alt: String,
        document: Int? = nil,
        link: TaiyakuBookLinkTarget? = nil,
        isFullPage: Bool = false,
        width: Int? = nil,
        height: Int? = nil
    ) {
        self.before = before
        self.image = image
        self.alt = alt
        self.document = document
        self.link = link
        self.isFullPage = isFullPage
        self.width = width
        self.height = height
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.before = try container.decode(Int.self, forKey: .before)
        self.image = try container.decode(Int.self, forKey: .image)
        self.alt = try container.decode(String.self, forKey: .alt)
        self.document = try container.decodeIfPresent(Int.self, forKey: .document)
        self.link = try container.decodeIfPresent(TaiyakuBookLinkTarget.self, forKey: .link)
        self.isFullPage = try container.decodeIfPresent(Bool.self, forKey: .isFullPage) ?? false
        self.width = try container.decodeIfPresent(Int.self, forKey: .width)
        self.height = try container.decodeIfPresent(Int.self, forKey: .height)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(before, forKey: .before)
        try container.encode(image, forKey: .image)
        try container.encode(alt, forKey: .alt)
        try container.encodeIfPresent(document, forKey: .document)
        try container.encodeIfPresent(link, forKey: .link)
        if isFullPage {
            try container.encode(true, forKey: .isFullPage)
        }
        try container.encodeIfPresent(width, forKey: .width)
        try container.encodeIfPresent(height, forKey: .height)
    }
}

/// Alignment between the hub edition and another edition inside `TaiyakuBookDocument`.
public struct TaiyakuBookAlignment: Sendable, Equatable, Codable {
    public let to: String
    public let links: [[Int]]
    public let sentences: [[Int]]
    public let pins: [[Int]]

    private enum CodingKeys: String, CodingKey {
        case to
        case links
        case sentences
        case pins
    }

    public init(
        to: String,
        links: [[Int]],
        sentences: [[Int]],
        pins: [[Int]] = []
    ) {
        self.to = to
        self.links = links
        self.sentences = sentences
        self.pins = pins
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.to = try container.decode(String.self, forKey: .to)
        self.links = try container.decode([[Int]].self, forKey: .links)
        self.sentences = try container.decode([[Int]].self, forKey: .sentences)
        self.pins = try container.decodeIfPresent([[Int]].self, forKey: .pins) ?? []
    }
}

/// Reason a server refused to serve `/api/works/{work}/book` without failing transport or auth.
public enum TaiyakuBookUnavailableReason: String, Sendable, Equatable, Codable {
    case streamingNotAllowed
    case endpointUnsupported
}

/// Result of `GET /api/works/{work}/book`.
public enum TaiyakuBookFetchResult: Sendable, Equatable {
    case document(TaiyakuBookDocument, rawJSON: Data, etag: String?)
    case notModified(etag: String?)
    case unavailable(TaiyakuBookUnavailableReason)
}

/// Result of `GET /api/works/{work}/{edition}/book/images/{index}`.
public enum TaiyakuBookImageFetchResult: Sendable, Equatable {
    case image(data: Data, mimeType: String?, etag: String?)
    case notModified(etag: String?)
}
