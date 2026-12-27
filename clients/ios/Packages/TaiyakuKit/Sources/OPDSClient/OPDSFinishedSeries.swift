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

/// Gathers the books of one series at a time, for the readings of the index and for the `seriesFinished` of
/// `OPDSAdapter.buildLibraryIndex`.
///
/// The series is the outermost list that is one, from when its first page is recorded until the lists below it are.
/// All recording in between is of that series, because the crawl records one list at a time.
struct SeriesHandover {
    struct OpenSeries {
        /// That of its outermost list, or of the series that set this list aside.
        let address: String
        /// The places of its books in the list of all that the crawl collected.
        var books: Set<Int> = []
        /// Whether the index can have more books of it, or lack some that the server has.
        var hasGap: Bool
        /// The addresses of the lists that it leads to and the crawl reads after all others. Apart from `hasGap`, because
        /// a first read hands the series over without them.
        var listsSetAside: Set<String> = []

        mutating func formUnion(_ other: OpenSeries) {
            books.formUnion(other.books)
            hasGap = hasGap || other.hasGap
            listsSetAside.formUnion(other.listsSetAside)
        }
    }

    let sourceID: String
    /// `nil` when nobody asked for finished series, and once no other can be handed over.
    var seriesFinished: (@Sendable (OPDSFinishedSeries) -> Void)?
    var libraries: [OPDSLibrary] = []
    private(set) var openSeries: OpenSeries?
    private var foundSeriesIDs: Set<String> = []
    /// The addresses of the lists that failed for good, or that a limit of their server refused.
    private var missingLists: Set<String> = []

    init(sourceID: String, seriesFinished: (@Sendable (OPDSFinishedSeries) -> Void)?) {
        self.sourceID = sourceID
        self.seriesFinished = seriesFinished
    }

    /// Returns `false` for a list below the open series, which that one gathers.
    ///
    /// - Parameter isPart: Whether the list is only a part of a series. It still opens, so that no list below it
    ///   is taken for a series.
    mutating func open(at address: String, isPart: Bool) -> Bool {
        guard openSeries == nil else { return false }
        openSeries = OpenSeries(address: address, hasGap: isPart)
        return true
    }

    mutating func close() -> OpenSeries? {
        defer { openSeries = nil }
        return openSeries
    }

    mutating func noteBook(at index: Int) {
        openSeries?.books.insert(index)
    }

    mutating func noteSetAside(_ list: String) {
        openSeries?.listsSetAside.insert(list)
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

    /// For a crawl that goes through the lists since `start` again, and notes there what is missing. If a series knew
    /// already that a list after it fails, its gaps would depend on the library that was read first.
    mutating func takeBackMissingLists(to start: SeriesHandover) {
        missingLists = start.missingLists
    }

    /// Returns whether no list before had books of these series. The first list decides about a series, because a
    /// later one can lack what that had.
    mutating func noteFound(_ seriesIDs: [String]) -> Bool {
        defer { foundSeriesIDs.formUnion(seriesIDs) }
        return foundSeriesIDs.isDisjoint(with: seriesIDs)
    }
}
