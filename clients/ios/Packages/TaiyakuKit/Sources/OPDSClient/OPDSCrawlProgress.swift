import CoreModels
import Foundation
import os

/// How far a crawl of an OPDS catalog is.
public struct OPDSCrawlProgress: Sendable, Equatable {
    public enum Stage: Sendable, Equatable {
        case catalog
        case findingSeries(found: Int)
        /// `library` is nil when the catalog has one library or none, and for a list of series outside its libraries.
        case series(read: Int, listed: Int, library: String?)
        case lists(read: Int)
        case lastLists
    }

    public var stage: Stage
    /// From a request to the source's own server without an answer until that server's next answer.
    public var isWaitingForServer: Bool

    public init(stage: Stage, isWaitingForServer: Bool) {
        self.stage = stage
        self.isWaitingForServer = isWaitingForServer
    }
}

/// Counts what a crawl has read, and reports each change.
///
/// It only observes: nothing that the crawl reads or decides may depend on it.
final class CrawlProgressCounter: Sendable {
    /// The list from which a catalog without a list of series tells how many it has read. A list of series is
    /// usually found before it.
    private static let firstListToTell = 10

    private struct Count {
        var read = 0
        var listed = 0
    }

    private struct Counts {
        var listsRead = 0
        /// The addresses that gave a list, and those they redirected to.
        var addressesRead: Set<String> = []
        /// By library, or `nil` for the lists of series that belong to none.
        var series: [String?: Count] = [:]
        /// The libraries in which the series at an address counts. It is read once for all of them.
        var librariesBySeries: [String: [String?]] = [:]
        /// The library whose series are being read.
        var current: String?
        /// How many series the list has whose pages are being read.
        var found: Int?
        var libraryNames: [String: String] = [:]
        var isReadingLastLists = false
        var isWaitingForServer = false
        var isSilent = false
        var reported: OPDSCrawlProgress?

        var progress: OPDSCrawlProgress {
            OPDSCrawlProgress(stage: stage, isWaitingForServer: isWaitingForServer)
        }

        private var stage: OPDSCrawlProgress.Stage {
            if isReadingLastLists { return .lastLists }
            if let found { return .findingSeries(found: found) }
            if let count = series[current] {
                return .series(read: count.read, listed: count.listed, library: current.flatMap { libraryNames[$0] })
            }
            return listsRead >= CrawlProgressCounter.firstListToTell ? .lists(read: listsRead) : .catalog
        }
    }

    private let counts = OSAllocatedUnfairLock(initialState: Counts())
    private let report: @Sendable (OPDSCrawlProgress) -> Void
    private let reportListsRead: @Sendable (Int) -> Void

    init(report: @escaping @Sendable (OPDSCrawlProgress) -> Void, listsRead: @escaping @Sendable (Int) -> Void) {
        self.report = report
        reportListsRead = listsRead
        update { _ in }
    }

    /// Over all libraries, or `nil` when no list named a series.
    var seriesCount: OPDSLibraryIndex.SeriesCount? {
        let all = counts.withLock { Array($0.series.values) }
        guard !all.isEmpty else { return nil }
        return .init(read: all.map(\.read).reduce(0, +), listed: all.map(\.listed).reduce(0, +))
    }

    func noteLibraries(_ libraries: [OPDSLibrary]) {
        // The name of the only one would say nothing that the name of the source does not.
        guard libraries.count > 1 else { return }
        let names = Dictionary(libraries.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        update { $0.libraryNames = names }
    }

    /// For a list of series, with the number of those in the pages read so far.
    func noteFound(_ series: Int) {
        guard series > 0 else { return }
        update { $0.found = series }
    }

    /// For when the pages of a list are read. The crawl can choose to follow other links of it than its series, and
    /// `noteSeries` is not called then.
    func noteEndOfFinding() {
        update { $0.found = nil }
    }

    /// Adds the series that a list of them names. A page of that list can be read later than the others, and two
    /// lists of a library can name the same series, so one that the library has already is not added again.
    func noteSeries(_ addresses: [String], in library: String?) {
        update { counts in
            counts.found = nil
            for address in addresses {
                let libraries = counts.librariesBySeries[address, default: []]
                // A list outside the libraries repeats what these have.
                guard library == nil ? libraries.isEmpty : !libraries.contains(library) else { continue }
                counts.librariesBySeries[address] = libraries + [library]
                counts.series[library, default: Count()].listed += 1
                if counts.addressesRead.contains(address) { counts.series[library]?.read += 1 }
                counts.current = library
            }
        }
    }

    /// Called once for each list or page that was read. A series counts in each library that has it.
    ///
    /// - Parameter addresses: The one that was asked for, and the one that it redirected to.
    func noteRead(_ addresses: Set<String>) {
        update { counts in
            counts.listsRead += 1
            for address in addresses where counts.addressesRead.insert(address).inserted {
                guard let libraries = counts.librariesBySeries[address] else { continue }
                for library in libraries { counts.series[library]?.read += 1 }
                // One that is read again can be of another library than the one read last.
                if !libraries.contains(counts.current) { counts.current = libraries[0] }
            }
        }
    }

    /// For the lists set aside, which nobody knows the number of.
    func noteLastLists() {
        update { if !$0.series.isEmpty { $0.isReadingLastLists = true } }
    }

    /// For lists that the crawl goes through a second time. It goes on counting, and tells the result at the end if that
    /// is another one.
    func setSilent(_ isSilent: Bool) {
        update { $0.isSilent = isSilent }
    }

    func noteAnswer() {
        update { $0.isWaitingForServer = false }
    }

    func noteNoAnswer() {
        update { $0.isWaitingForServer = true }
    }

    /// Reports under the lock, because the requests of a crawl run side by side, and a report that overtook a newer
    /// one would stay as the last.
    private func update(_ change: @Sendable (inout Counts) -> Void) {
        counts.withLock { [report, reportListsRead] in
            let listsBefore = $0.listsRead
            change(&$0)
            if $0.listsRead > listsBefore { reportListsRead($0.listsRead) }
            let progress = $0.progress
            guard !$0.isSilent, progress != $0.reported else { return }
            $0.reported = progress
            report(progress)
        }
    }
}
