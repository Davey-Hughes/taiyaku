/// What a list of an OPDS catalog says of one series.
public struct OPDSSeriesEntry: Sendable, Hashable, Codable {
    /// The library whose list it is, or "" for a list outside the libraries.
    public let libraryID: String
    /// The address of the series' own list, without a fragment.
    public let address: String
    public let title: String
    /// The date as the server wrote it, because only whether it is another one matters.
    public let updated: String?
    /// How many books the series is said to have. It can be a wrong guess from the entry's text.
    public let count: Int?

    public init(libraryID: String, address: String, title: String, updated: String?, count: Int?) {
        self.libraryID = libraryID
        self.address = address
        self.title = title
        self.updated = updated
        self.count = count
    }
}

/// An entry together with the books that the series' own lists had in the same crawl.
public struct OPDSSeriesReading: Sendable {
    public let entry: OPDSSeriesEntry
    /// The IDs of volumes, as the index of the crawl has them. They are not all in the series of this title there,
    /// because a book can name another series itself.
    public let volumeIDs: Set<String>
    /// Whether the series' lists were read to the end without a gap. Otherwise it can have more books than these.
    public let isWhole: Bool

    public init(entry: OPDSSeriesEntry, volumeIDs: Set<String>, isWhole: Bool) {
        self.entry = entry
        self.volumeIDs = volumeIDs
        self.isWhole = isWhole
    }
}
