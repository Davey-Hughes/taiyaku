import CoreModels

/// A series whose own list was read to its end without a gap, as a first read can show it already.
public struct OPDSFinishedSeries: Sendable {
    public let series: Series
    public let volumes: [Volume]
    /// The libraries it was found in so far.
    public let libraries: [OPDSLibrary]
    /// All libraries of the source, in the order of the server, also those that are still to be read.
    public let sourceLibraries: [OPDSLibrary]

    public init(
        series: Series, volumes: [Volume], libraries: [OPDSLibrary], sourceLibraries: [OPDSLibrary] = []
    ) {
        self.series = series
        self.volumes = volumes
        self.libraries = libraries
        self.sourceLibraries = sourceLibraries
    }
}

/// Gathers the books of one series at a time, for the `seriesFinished` of `OPDSAdapter.buildLibraryIndex`.
///
/// The series is the outermost list that is one, from when its first page is recorded until the lists below it are.
/// All recording in between is of that series, because the crawl records one list at a time.
struct SeriesHandover {
    struct OpenSeries {
        /// The places of its books in the list of all that the crawl collected.
        var books: Set<Int> = []
        /// Whether the index can have more books of it, or lack some that the server has.
        var hasGap: Bool
    }

    let sourceID: String
    var seriesFinished: @Sendable (OPDSFinishedSeries) -> Void
    var libraries: [OPDSLibrary] = []
    private(set) var openSeries: OpenSeries?
    private var foundSeriesIDs: Set<String> = []
    /// The addresses of the lists that failed for good, or that a limit of their server refused.
    private var missingLists: Set<String> = []

    init(sourceID: String, seriesFinished: @escaping @Sendable (OPDSFinishedSeries) -> Void) {
        self.sourceID = sourceID
        self.seriesFinished = seriesFinished
    }

    /// Returns `false` for a list below the open series, which that one gathers.
    ///
    /// - Parameter isPart: Whether the list is only a part of a series. It still opens, so that no list below it
    ///   is taken for a series.
    mutating func open(isPart: Bool) -> Bool {
        guard openSeries == nil else { return false }
        openSeries = OpenSeries(hasGap: isPart)
        return true
    }

    mutating func close() -> OpenSeries? {
        defer { openSeries = nil }
        return openSeries
    }

    mutating func noteBook(at index: Int) {
        openSeries?.books.insert(index)
    }

    mutating func noteGap() {
        openSeries?.hasGap = true
    }

    /// The list counts as visited all the same, so that each later series that leads to it lacks its books too.
    mutating func noteMissing(_ list: String) {
        missingLists.insert(list)
        noteGap()
    }

    func isMissing(_ list: String) -> Bool {
        missingLists.contains(list)
    }

    /// Returns whether no list before had books of these series. The first list decides about a series, because a
    /// later one can lack what that had.
    mutating func noteFound(_ seriesIDs: [String]) -> Bool {
        defer { foundSeriesIDs.formUnion(seriesIDs) }
        return foundSeriesIDs.isDisjoint(with: seriesIDs)
    }
}
