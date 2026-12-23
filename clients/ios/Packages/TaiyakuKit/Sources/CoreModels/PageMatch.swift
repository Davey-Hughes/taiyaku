// Page matching across editions: docs/superpowers/specs/2026-12-21-page-matching-design.md.

/// One page of one member file, by the file's content rather than its place in a library.
public struct PageRef: Sendable, Hashable {
    public let sha256: String
    public let page: Int

    public init(sha256: String, page: Int) {
        self.sha256 = sha256
        self.page = page
    }
}

/// `a` is the read page, `b` the page drawn to line up with it.
public struct PageMatchPair: Sendable, Hashable {
    public let a: PageRef
    public let b: PageRef

    public init(a: PageRef, b: PageRef) {
        self.a = a
        self.b = b
    }

    /// Whether `a` is the side a measurement is kept from; a pair of one file is ordered by page.
    public var aIsLow: Bool {
        a.sha256 == b.sha256 ? a.page <= b.page : a.sha256 < b.sha256
    }

    /// The same two pages, read from the other side.
    public var inverted: PageMatchPair {
        PageMatchPair(a: b, b: a)
    }
}

/// Two member files whichever way round, low hash first.
public struct PageMatchFiles: Sendable, Hashable {
    public let low: String
    public let high: String

    public init(_ a: String, _ b: String) {
        low = min(a, b)
        high = max(a, b)
    }

    public init(_ pair: PageMatchPair) {
        self.init(pair.a.sha256, pair.b.sha256)
    }
}

/// What lays page B over page A, or why nothing does. An aspect is width over height.
public enum PageMeasurement: Sendable, Equatable {
    /// `s` is the scale B needs, drawn at A's height, to match A; `dx` and `dy` are B's offset in A's page heights.
    case matched(score: Double, s: Double, dx: Double, dy: Double, aspectA: Double, aspectB: Double)
    case weak(score: Double, aspectA: Double, aspectB: Double)
    case blank(aspectA: Double, aspectB: Double)
    case landscape(aspectA: Double, aspectB: Double)

    /// The same measurement seen from the other page: B as the read page.
    public var inverted: PageMeasurement {
        switch self {
        case let .matched(score, s, dx, dy, aspectA, aspectB):
            .matched(score: score, s: 1 / s, dx: -dx / s, dy: -dy / s, aspectA: aspectB, aspectB: aspectA)
        case let .weak(score, aspectA, aspectB):
            .weak(score: score, aspectA: aspectB, aspectB: aspectA)
        case let .blank(aspectA, aspectB):
            .blank(aspectA: aspectB, aspectB: aspectA)
        case let .landscape(aspectA, aspectB):
            .landscape(aspectA: aspectB, aspectB: aspectA)
        }
    }
}

/// A correction to draw, oriented as `PageMeasurement.matched` is.
public struct PageFit: Sendable, Equatable {
    public let s: Double, dx: Double, dy: Double
    /// Only where the correction is the pair's own measurement.
    public let aspectA: Double?

    public init(s: Double, dx: Double, dy: Double, aspectA: Double?) {
        self.s = s
        self.dx = dx
        self.dy = dy
        self.aspectA = aspectA
    }
}

/// Where measurements are kept between sessions.
public protocol PageMatchStoring: Sendable {
    /// Which pairs of these files have measurements, the last used first.
    func filePairs(among files: Set<String>) throws -> [PageMatchFiles]
    /// Oriented low to high. Marks nothing as used: a volume's pairs are read in the order they are needed in.
    func measurements(for files: PageMatchFiles) throws -> [PageMatchPair: PageMeasurement]
    /// One after another, so the last of these counts as the last used.
    func markUsed(_ files: [PageMatchFiles]) throws
    /// `pair` and its measurement may be either way round. Marks its files as used.
    func save(_ measurement: PageMeasurement, for pair: PageMatchPair) throws
}

/// The values both clients are held to by `docs/contracts/page-match.json`.
public enum PageMatch {
    /// Stored with every cached measurement: bump it when a change to the matcher changes what is measured, and every pair is measured again.
    public static let matcherVersion = 1
    /// At least this is a match.
    public static let matchScore = 0.45
    /// A page whose grey deviates less than this is nearly blank and has nothing to lock on to.
    public static let blankDeviation = 20.0
    /// A page at least this wide for its height is a joined spread or a wide page: no counterpart lines up with it.
    public static let landscapeAspect = 1.0
    /// Both pages are compared this many pixels high.
    public static let grayHeight = 480
    /// The cache keeps this many pairs of files, and this many pages of each.
    public static let filePairLimit = 32, pagesPerFilePair = 400
}
