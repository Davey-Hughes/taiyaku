import CoreModels
import Foundation

/// What a crawl of an OPDS catalog found.
public struct OPDSLibraryIndex: Sendable {
    public let series: [Series]
    public let volumes: [Volume]
    public let editions: [Edition]
    /// The feeds the crawl asked for: what it cost the server and the device.
    public let feedCount: Int
    public var gaps: OPDSCrawlGaps
    /// The servers of the lists that the first one leads to, whether the crawl could read them or not.
    public var servers: Set<WebOrigin> = []
    /// Server-configured libraries discovered from a root `Libraries` hub, in server order.
    public let libraries: [OPDSLibrary]
    /// Maps each normalized `Series.id` to the `OPDSLibrary.id` values under which it was reached.
    public let seriesLibraryIDs: [String: Set<String>]

    public init(
        series: [Series],
        volumes: [Volume],
        editions: [Edition],
        feedCount: Int,
        gaps: OPDSCrawlGaps,
        servers: Set<WebOrigin> = [],
        libraries: [OPDSLibrary] = [],
        seriesLibraryIDs: [String: Set<String>] = [:]
    ) {
        self.series = series
        self.volumes = volumes
        self.editions = editions
        self.feedCount = feedCount
        self.gaps = gaps
        self.servers = servers
        self.libraries = libraries
        self.seriesLibraryIDs = seriesLibraryIDs
    }

    /// Otherwise an entry that is missing here may still be in the catalog.
    public var isComplete: Bool {
        gaps == OPDSCrawlGaps()
    }
}

/// What a crawl knows it did not see.
public struct OPDSCrawlGaps: Sendable, Equatable {
    /// Feeds that could not be fetched or read.
    public var failedFeeds = 0
    /// Why the first of them failed, in a sentence for the person.
    public var failureReason: String?
    /// Whether one of them failed because a connection was lost, as when the system suspends the app. What
    /// a server answers, or that a linked one is gone, would be the same the next time.
    public var lostConnection = false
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

    /// Whether a request failed on the way to a server, and not through what the server answered.
    public static func isLostConnection(_ error: any Error, isLinkedServer: Bool = false) -> Bool {
        switch (error as? URLError)?.code {
        case .networkConnectionLost, .notConnectedToInternet, .timedOut, .dataNotAllowed, .internationalRoamingOff,
             .callIsActive:
            return true
        case .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost, .secureConnectionFailed:
            return !isLinkedServer
        default:
            return false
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
