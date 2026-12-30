import CoreModels
import Foundation

/// Which lists a crawl of an OPDS catalog reads.
public enum OPDSReadingPlan: Sendable {
    case everything
    /// The lists of series, and of the single series only those that changed.
    case changes(OPDSKnownCatalog)
}

/// What is known of a catalog from earlier crawls, by which a crawl leaves out the series that did not change.
///
/// The crawl takes each entry at its word. Where a series is to be read each time, because its entry lacks what the server
/// tells of changes by, the caller leaves it out of `entries`.
public struct OPDSKnownCatalog: Sendable {
    /// What the crawl does with the list of the books that were added last.
    public enum Use: Sendable {
        case ignore
        /// The series that a new book names are read, whatever their entries say.
        case readTheirSeries
        /// A new book ends the crawl, because nothing tells which series has it.
        case stopIfAnyIsNew
    }

    /// Only those whose books were read, with what the lists of series said of them then.
    public let entries: Set<OPDSSeriesEntry>
    /// The addresses of series to be read whether they changed or not, as entries have them.
    public let alsoRead: Set<String>
    public let newestBooks: Use
    /// The books that are not new, for `newestBooks`, with IDs as in `OPDSLibraryIndex.volumes`. The caller has to take them
    /// from the sightings of earlier crawls. A book that was stored in another way, such as by opening it from a search,
    /// would end the list too early, and hide that its series has new books. Those of
    /// `OPDSLibraryIndex.newestBooksNotFound` belong here too, or each crawl would take them for new.
    public let knownVolumeIDs: Set<String>
    /// The last known answer to `OPDSLibraryIndex.datesAreOfTheRequest`. If it is true, the crawl leaves the dates out of
    /// its entries before it compares them, so those in `entries` have to be without one too.
    public let datesAreOfTheRequest: Bool

    public init(
        entries: Set<OPDSSeriesEntry>,
        alsoRead: Set<String> = [],
        newestBooks: Use = .ignore,
        knownVolumeIDs: Set<String> = [],
        datesAreOfTheRequest: Bool = false
    ) {
        self.entries = entries
        self.alsoRead = alsoRead
        self.newestBooks = newestBooks
        self.knownVolumeIDs = knownVolumeIDs
        self.datesAreOfTheRequest = datesAreOfTheRequest
    }
}

/// What a crawl of an OPDS catalog found.
public struct OPDSLibraryIndex: Sendable {
    public enum Outcome: Sendable, Equatable {
        case full
        /// Of the series only those that changed were read, and `unchanged` has the others.
        case changes
        /// The changes cannot be told, so the crawl ended before it read any series. The index has nothing but `feedCount`
        /// and `gaps`.
        case needsFullRead
    }

    public let series: [Series]
    public let volumes: [Volume]
    public let editions: [Edition]
    /// The feeds the crawl asked for, each counted once however often it was asked for, so that it tells how large the
    /// catalog is.
    public let feedCount: Int
    public var gaps: OPDSCrawlGaps
    /// The servers of the lists that the first one leads to, whether the crawl could read them or not.
    public var servers: Set<WebOrigin> = []
    /// Server-configured libraries discovered from a root `Libraries` hub, in server order.
    public let libraries: [OPDSLibrary]
    /// Maps each normalized `Series.id` to the `OPDSLibrary.id` values under which it was reached.
    public let seriesLibraryIDs: [String: Set<String>]
    /// Over all libraries. Nil when the crawl found no list of series, or left out the series that did not change.
    public var seriesCount: SeriesCount?
    /// What the crawl read of each series that a list of series names, once for each library that lists it. The books
    /// of one whose own list was not read are missing, and it is not whole. Those in `unchanged` are not here.
    public var readings: [OPDSSeriesReading]
    /// How many lists were read that hold books and belong to no series.
    public var otherListCount: Int
    /// Whether the crawl read every list that it can ask for, apart from those of single series. A limit that was reached
    /// makes it false, and so does any other list or page that failed. What the crawl passes over does not: a link that it
    /// cannot follow, or the rest of a group that the server cut off (`OPDSCrawlGaps.passedOverLists`). Always false unless
    /// `outcome` is `.full`.
    public var hasReadAllLists: Bool
    /// `nil` if the root links to no such list, if it could not be read, or if `outcome` is not `.full`.
    public var newestBooks: OPDSNewestBooks?
    /// Whether the dates in the lists of series are the time of the request, and so say nothing of the series. `nil` if
    /// it could not be told, or if `outcome` is not `.full`. The readings have the dates in any case, unless
    /// `OPDSKnownCatalog.datesAreOfTheRequest` kept them out.
    public var datesAreOfTheRequest: Bool?
    /// How the server is searched, as the first feed says. Nil when that is not known.
    public var search: OPDSSearchSupport?
    /// That of the first list.
    public var version: OPDSVersion?
    /// Whether the first list links to a list of the newest books, whether or not that one could be read. `nil` if
    /// `outcome` is not `.full`.
    public var linksToNewestBooks: Bool?
    public var outcome: Outcome
    /// The entries of the series that were left out. They are still listed. The index lacks their books, but for those that
    /// another list has, such as that of a library that lists its books alone.
    public var unchanged: Set<OPDSSeriesEntry>
    /// Whether a series that no list names is not in the catalog any more. Not if a list that can name series was missed, or if
    /// the server cut one off (`OPDSCrawlGaps.passedOverLists`).
    public var namesAllSeries: Bool
    /// The books by which the crawl told what changed (`OPDSKnownCatalog.Use.readTheirSeries`), each with the address of the
    /// series that it names. The list of that series can have failed, or lack the book.
    public var newBooks: [String: String]
    /// Whether a crawl of the changes found a new book in the list of the newest, also one that names no known series. If it
    /// needs a full read for that reason, it has told what it can.
    public var listsNewBooks: Bool

    /// How many series the lists of series name, and how many of those could be read. One that two libraries have
    /// counts in both.
    public struct SeriesCount: Sendable, Equatable {
        public let read: Int
        public let listed: Int

        public init(read: Int, listed: Int) {
            self.read = read
            self.listed = listed
        }
    }

    public init(
        series: [Series],
        volumes: [Volume],
        editions: [Edition],
        feedCount: Int,
        gaps: OPDSCrawlGaps,
        servers: Set<WebOrigin> = [],
        libraries: [OPDSLibrary] = [],
        seriesLibraryIDs: [String: Set<String>] = [:],
        seriesCount: SeriesCount? = nil,
        readings: [OPDSSeriesReading] = [],
        otherListCount: Int = 0,
        hasReadAllLists: Bool = false,
        newestBooks: OPDSNewestBooks? = nil,
        datesAreOfTheRequest: Bool? = nil,
        search: OPDSSearchSupport? = nil,
        outcome: Outcome = .full,
        unchanged: Set<OPDSSeriesEntry> = [],
        namesAllSeries: Bool = false,
        newBooks: [String: String] = [:],
        listsNewBooks: Bool = false,
        version: OPDSVersion? = nil,
        linksToNewestBooks: Bool? = nil
    ) {
        self.series = series
        self.volumes = volumes
        self.editions = editions
        self.feedCount = feedCount
        self.gaps = gaps
        self.servers = servers
        self.libraries = libraries
        self.seriesLibraryIDs = seriesLibraryIDs
        self.seriesCount = seriesCount
        self.readings = readings
        self.otherListCount = otherListCount
        self.hasReadAllLists = hasReadAllLists
        self.newestBooks = newestBooks
        self.datesAreOfTheRequest = datesAreOfTheRequest
        self.search = search
        self.outcome = outcome
        self.unchanged = unchanged
        self.namesAllSeries = namesAllSeries
        self.newBooks = newBooks
        self.listsNewBooks = listsNewBooks
        self.version = version
        self.linksToNewestBooks = linksToNewestBooks
    }

    /// The books of `newestBooks` that the crawl found in no list that it stores books of. Empty unless `hasReadAllLists`,
    /// because a list that was missed can have such a book.
    ///
    /// That does not cover the list of a single series that failed, whose new books are here too. The next crawl finds them
    /// only because it reads that series in any case: its reading is not whole, so it is stored without a `booksReadAt`, and
    /// the caller must not pass its entry in `OPDSKnownCatalog.entries`.
    public var newestBooksNotFound: Set<String> {
        guard hasReadAllLists, let newestBooks else { return [] }
        return Set(newestBooks.pages.joined().map(\.volumeID)).subtracting(volumes.map(\.id))
    }

    /// Otherwise an entry that is missing here may still be in the catalog, and a book may belong to another series.
    public var isComplete: Bool {
        outcome == .full && gaps == OPDSCrawlGaps()
    }
}

/// The first pages of a server's list of the books that were added last.
public struct OPDSNewestBooks: Sendable {
    /// A book with the series that it names itself, if any. The ID is as in `OPDSLibraryIndex.volumes`.
    public typealias Book = (volumeID: String, seriesName: String?)

    public let pages: [[Book]]
    /// Whether the list goes on after these pages.
    public let isCutOff: Bool

    public init(pages: [[Book]], isCutOff: Bool) {
        self.pages = pages
        self.isCutOff = isCutOff
    }
}

/// What a crawl knows it did not see, and whether it read its lists in order.
public struct OPDSCrawlGaps: Sendable, Equatable {
    /// Feeds that could not be fetched or read.
    public var failedFeeds = 0
    /// Why the first of them failed, in a sentence for the person.
    public var failureReason: String?
    /// Entries left out because they are malformed.
    public var unreadableItems = 0
    /// Whether the catalog goes on past the number or depth of feeds a crawl reads.
    public var reachedLimit = false
    /// The hosts of the linked servers that have more lists than a crawl asks them for.
    public var limitedServers: [String] = []
    /// Whether the catalog has a list, or the rest of one, that no link the crawl can follow leads to.
    public var passedOverLists = false
    /// Whether the catalog listed nothing, though the library has volumes of it.
    public var foundNothing = false
    /// Whether a list may have been read after others that come behind it. A book can then be in another series than
    /// in a crawl in order, and a series can lack one of its libraries.
    public var readOutOfTurn = false

    /// Whether there is nothing to tell the person, because the crawl knows of nothing that it did not see.
    public var hidesNothing: Bool {
        var inOrder = self
        inOrder.readOutOfTurn = false
        return inOrder == OPDSCrawlGaps()
    }

    /// Whether a request failed on the way to a server, and not through what the server answered.
    public static func isLostConnection(_ error: any Error, isLinkedServer: Bool = false) -> Bool {
        switch (error as? URLError)?.code {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .dataNotAllowed, .internationalRoamingOff,
             .callIsActive:
            return true
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed:
            return !isLinkedServer
        default:
            return isLostSocket(error)
        }
    }

    /// Whether the system tells of a lost connection as the error of a socket, alone or as the cause of another error.
    private static func isLostSocket(_ error: any Error) -> Bool {
        let causes = sequence(first: error as NSError) { $0.userInfo[NSUnderlyingErrorKey] as? NSError }
        return causes.contains {
            $0.domain == NSPOSIXErrorDomain && [ECONNABORTED, ECONNRESET, ENOTCONN, ETIMEDOUT].contains(Int32($0.code))
        }
    }

    /// Says why a list failed, and on which server when that is a linked one. An error page can be markup of
    /// any length, so it is left out.
    public static func reason(for error: any Error, linkedServer: WebOrigin? = nil) -> String {
        let linkedCatalog = linkedServer.map { "A linked catalog on \($0.hostAndPort)" }
        let server = linkedCatalog ?? "The server"
        switch error {
        case OPDSError.unauthorized:
            return "\(server) refused access."
        case OPDSError.httpStatus(let code, _):
            return "\(server) answered with error \(code)."
        case OPDSError.invalidFeed, OPDSError.unsupportedFormat:
            return "\(server) sent something that is not a catalog."
        case is ForeignServerRefusal:
            // It names the server itself, and says what to do.
            return error.localizedDescription
        default:
            let reason = error.localizedDescription
            return linkedCatalog.map { "\($0) could not be read. \(reason)" } ?? reason
        }
    }
}
