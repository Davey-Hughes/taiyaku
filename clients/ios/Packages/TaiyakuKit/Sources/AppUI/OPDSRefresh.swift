import CoreModels
import CryptoKit
import Foundation
import Observation
import OPDSClient
import Storage

/// How much of an OPDS catalog a refresh reads.
enum OPDSReadKind: Equatable {
    case full
    /// What changed, as far as the signal tells.
    case quick(OPDSRefreshSignals.Signal)
    /// Some of the series, those whose books were read longest ago.
    case rotation

    /// Whether the crawl reads the list of newest books, and that only as far as the first page without a new one.
    var goesByNewestBooks: Bool {
        self == .quick(.newest) || self == .quick(.newestWithSeries)
    }

    /// Whether the crawl also reads each series that a book moved to, because the entry of that series changed. A rotation
    /// may not have come to it, and a book that moved is not among the newest.
    var findsMovedBooks: Bool {
        self == .quick(.date) || self == .quick(.count)
    }
}

/// A read of an OPDS source that is under way, until it is stored or given up.
///
/// A person can want more than it reads. It then goes on with a full read itself, so that whoever waits for the source
/// waits for one refresh, which one Cancel ends.
@MainActor
@Observable
final class OPDSReadUnderWay {
    /// Of the last crawl begun.
    private(set) var kind: OPDSReadKind
    /// Whether a person asked for more since that crawl began.
    private(set) var isFollowedByFullRead = false
    /// Whether a crawl that was to read less found new books by the list of the newest. If a full read follows, that is
    /// what the signal is for, and not a failure to tell.
    @ObservationIgnored var hasFoundNewBooks = false
    @ObservationIgnored private var endWork: (() -> Void)?

    /// Whether whoever waits for this refresh gets a full read.
    var endsWithEverything: Bool { kind == .full || isFollowedByFullRead }

    init(kind: OPDSReadKind) {
        self.kind = kind
    }

    /// Call when a person asks for the source. Returns whether a full read has to follow for them. Ends a crawl that does
    /// not give them what they want, and the look for books that seem gone, but no save: that would leave some of the books
    /// it found for later.
    func noteRequest(forEverything: Bool) -> Bool {
        // Nothing has shown what a rotation leaves out to be unchanged. One that goes by a signal is what the person would
        // get anyway.
        guard kind == .rotation || forEverything && kind != .full else { return false }
        isFollowedByFullRead = true
        endWork?()
        return true
    }

    /// Returns `nil` if everything has to be read instead: because `crawl` did, or because a person asked for that.
    func readChanges(
        _ crawl: @escaping @MainActor () async throws -> OPDSLibraryIndex?
    ) async throws -> OPDSLibraryIndex? {
        try await unlessAllIsAskedFor(crawl) ?? nil
    }

    /// Does work that a full read makes needless, and returns `nil` if a person asked for that.
    ///
    /// The work has a task of its own, because a cancelled task stays cancelled, and that of the refresh has to go on.
    func unlessAllIsAskedFor<Value: Sendable>(
        _ work: @escaping @MainActor () async throws -> Value
    ) async throws -> Value? {
        let task = Task { try await work() }
        endWork = { task.cancel() }
        let result = await withTaskCancellationHandler { await task.result } onCancel: { task.cancel() }
        endWork = nil
        // The refresh itself was cancelled, so nothing follows, whatever a person asked for before. After an edit the record
        // of the source is that of another address, and the full read must not be noted as due there.
        try Task.checkCancellation()
        return isFollowedByFullRead ? nil : try result.get()
    }

    func beginFullRead() {
        kind = .full
        isFollowedByFullRead = false
    }
}

/// What the app remembers about the refreshes of an OPDS source, across launches.
struct OPDSRefreshRecord: Codable, Equatable {
    struct Problem: Codable, Equatable {
        enum Kind: String, Codable {
            /// The catalog could not be read at all.
            case failed
            /// Some of it could not.
            case partial
        }

        struct Count: Codable, Equatable {
            let read: Int
            let listed: Int
        }

        let kind: Kind
        let reason: String
        // Records of earlier versions have none of these. They stay optional, because a record that does not decode
        // takes its missed volumes with it.
        /// Whether no refresh of the source has missed nothing yet.
        let isFirstRead: Bool?
        /// Whether the library has series of the source. Only for a catalog that could not be read, and nil when that is
        /// unknown.
        fileprivate(set) var hasSeries: Bool?
        /// Whether lists could not be read, and not only entries or lists that the app does not ask for.
        let hasFailedLists: Bool?
        /// Only when each list that failed was the first page of one series, because otherwise more is missing than it
        /// says.
        let seriesCount: Count?

        init(
            kind: Kind, reason: String, isFirstRead: Bool? = nil, hasSeries: Bool? = nil, hasFailedLists: Bool? = nil,
            seriesCount: Count? = nil
        ) {
            self.kind = kind
            self.reason = reason
            self.isFirstRead = isFirstRead
            self.hasSeries = hasSeries
            self.hasFailedLists = hasFailedLists
            self.seriesCount = seriesCount
        }
    }

    /// How much of the catalog a refresh read.
    enum Extent: String, Codable {
        case everything
        /// What the signals of the server said had changed.
        case quick
        /// Some series in turn, because nothing told which had changed.
        case some
    }

    struct Sync: Codable, Equatable {
        let endedAt: Date
        let extent: Extent
    }

    /// When the last refresh began, or when the app was last back if it left during that refresh. It is `nil` when the
    /// refresh did not reach the catalog.
    private(set) var crawledAt: Date?
    /// How long after it the next one can run by itself.
    private(set) var wait: TimeInterval = 0
    /// How many lists the last full read asked for, or nil if it missed something: it can then have asked for fewer than
    /// the next one will.
    private(set) var listsOfLastFullRead: Int?
    /// Whether a refresh that was not a full read found more to do than it can, a person asked for more than it reads, or
    /// a full read did not count and can have left out a book. A full read that counts takes it away.
    var needsFullRead: Bool?
    /// Whether too many books that seem gone have made a full read due, and none has been complete since. They make no other
    /// one due until then, or full reads and quick ones would go on in turn while an entry cannot be read. The weekly full
    /// read comes all the same. A refresh that finds fewer such books settles nothing: it can have left out their series.
    var fullReadIsForGoneBooks: Bool?
    /// Whether some new books can have been stored as found while older ones, which stand behind them in the list of newest
    /// books, are still to be read. The next refresh by that list would stop before those. Apart from `needsFullRead`, because
    /// the save that sets this takes it away again, and must not take away what a person asked for meanwhile.
    var newBooksCanHide: Bool?
    /// Whether the last crawl ended at one of the limits of the adapter.
    private(set) var reachedLimit: Bool?

    /// The volumes that the last complete refresh did not find and none has found since, as digests of
    /// their IDs. An ID can be a whole address, and those of a large library would fill megabytes of the
    /// preferences.
    private var missedVolumes: Set<UInt64> = []
    /// What was wrong with the last refresh, or what an earlier one missed that no later one has settled.
    private(set) var problem: Problem?
    /// What the source lacked before it could not be read at all. A refresh that reads only what changed does not settle it.
    private var problemBeforeFailure: Problem?
    /// The kinds of problem the person has read and closed since the last refresh that had none.
    private var closed: Set<Problem.Kind> = []
    /// When the last refresh that missed nothing began.
    private(set) var lastGoodAt: Date?
    /// How many refreshes in a row missed nothing but read lists out of turn, which removes nothing.
    private(set) var lateInARow: Int?
    /// Whether the last refresh ran by itself and the server gave no answer.
    private(set) var lastTryGotNoAnswer: Bool?
    /// Whether the source was on its first read when no problem says so: an edit took the rest of the record away, or
    /// that read was cancelled.
    private var wasOnFirstReadBeforeEdit: Bool?
    /// When the person cancelled a refresh, until the source is read again.
    private(set) var cancelledAt: Date?
    /// How far the source has shown that its server tells of changes.
    var signals: OPDSRefreshSignals? { storedSignals?.value }
    var server: OPDSServerFacts? { storedServer?.value }
    /// The last refresh that missed nothing, whatever earlier ones missed.
    var lastSync: Sync? { storedSync?.value }
    /// Whether the signals counted the last full read that ended by itself, well or not. While they do not, each one that is
    /// due leaves the next one due. One that was cancelled or cut off is in `unfinishedFullReads` alone.
    var lastFullReadCounted: Bool? { storedLastFullReadCounted?.value }
    /// How many refreshes in a row were to read less and went on to a full read, because they could not tell what
    /// changed. Only for the person to see: what a refresh reads does not go by it.
    var refreshesThatCouldNotTell: Int { storedRefreshesThatCouldNotTell?.value ?? 0 }
    /// How many full reads in a row began and did not come to `note`, because they were cancelled or the app was away or
    /// gone. One that is under way is among them. Only for the person to see, like `refreshesThatCouldNotTell`.
    var unfinishedFullReads: Int { storedUnfinishedFullReads?.value ?? 0 }

    private var storedSignals: Droppable<OPDSRefreshSignals>?
    private var storedServer: Droppable<OPDSServerFacts>?
    private var storedSync: Droppable<Sync>?
    private var storedLastFullReadCounted: Droppable<Bool>?
    private var storedRefreshesThatCouldNotTell: Droppable<Int>?
    private var storedUnfinishedFullReads: Droppable<Int>?

    /// Decodes what it cannot read as none. It is learned again, and the rest of the record is not lost with it, nor the
    /// records of all other sources.
    private struct Droppable<Value: Codable & Equatable>: Codable, Equatable {
        let value: Value?

        init(_ value: Value) {
            self.value = value
        }

        init(from decoder: any Decoder) {
            value = try? Value(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            try value.encode(to: encoder)
        }
    }

    /// A refresh asks for thousands of feeds in a large library, every one again each time. When it runs
    /// by itself it waits this long for each feed the last one took: about an hour for 1,000 series and 6 hours
    /// for 5,000. A refresh the person asks for never waits.
    private static let secondsPerFeed: TimeInterval = 4
    /// A quick refresh reads so few lists that the next one would follow within a minute.
    private static let shortestWaitAfterPartOfCatalog: TimeInterval = 15 * 60
    /// The first has nothing to compare its entries with.
    private static let fullReadsBeforeOthers = 2
    /// What no signal tells of, such as a book that was swapped for another, is found by then.
    private static let longestTimeWithoutFullRead: TimeInterval = 7 * 24 * 60 * 60
    /// A refresh that is not a full read asks for each list outside the series all the same, so too many of them only cost
    /// time. Up to this many are never too many, and in a large source up to a tenth of all lists.
    private static let otherListsOfAnySource = 20
    /// Lists that failed may be well again long before that.
    private static let longestWaitAfterFailures: TimeInterval = 30 * 60
    /// A server at home gives no answer whenever the person is out, and the library is hardly older for that.
    private static let longestSilence: TimeInterval = 24 * 60 * 60
    /// Long enough that the read the person stopped does not come back the same day, and a source that they forget is
    /// still read again.
    private static let waitAfterCancel: TimeInterval = 24 * 60 * 60

    /// Whether the problem is one the person has not closed.
    var isNotice: Bool {
        problem.map { !closed.contains($0.kind) } ?? false
    }

    /// Whether no refresh of the source has missed nothing yet.
    var isOnFirstRead: Bool {
        problem?.isFirstRead ?? wasOnFirstReadBeforeEdit ?? false
    }

    /// What is left of the record after an edit of the source. The rest can be about another server.
    var afterEdit: OPDSRefreshRecord? {
        guard isOnFirstRead else { return nil }
        var record = OPDSRefreshRecord()
        record.wasOnFirstReadBeforeEdit = true
        return record
    }

    /// What the row in Sources and Info say besides a problem.
    func remark(
        now: Date = .now, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent
    ) -> String? {
        if let cancelledAt {
            let (time, day) = cancelledAt.timeAndDay(now: now, calendar: calendar, locale: locale)
            let when = day.map { "on \($0) at \(time)" } ?? "at \(time)"
            return "Cancelled \(when). The app reads it again after a day, or when you refresh."
        }
        if lastTryGotNoAnswer == true {
            return "The last try got no answer."
        }
        guard let lateInARow, lateInARow >= 3 else { return nil }
        return "The server answered some lists late each time, so books that it no longer has may still be shown."
    }

    func isDue(at now: Date) -> Bool {
        if let cancelledAt {
            // One from the future means that the clock was set back.
            return now < cancelledAt || now.timeIntervalSince(cancelledAt) >= Self.waitAfterCancel
        }
        guard let crawledAt else { return true }
        // A crawl from the future means that the clock was set back.
        return now < crawledAt || now.timeIntervalSince(crawledAt) >= wait
    }

    /// What the refreshes go by while no full read is due.
    enum Basis: Equatable {
        /// Too few full reads have counted.
        case notKnownYet
        case signal(OPDSRefreshSignals.Signal)
        case rotation
        case everything(Reason)

        enum Reason {
            case limit
            case noSeriesLists
            /// For signals of an earlier version, which do not say whether there are lists of series.
            case seriesListsNotKnown
            case tooManyOtherLists
        }
    }

    var basis: Basis {
        // First, because a source at its limit never counts a full read.
        if reachedLimit == true { return .everything(.limit) }
        guard let signals, signals.fullReads >= Self.fullReadsBeforeOthers else { return .notKnownYet }
        let listsSeries = signals.listsSeries == true
        let mostOtherLists = max(Self.otherListsOfAnySource, (listsOfLastFullRead ?? 0) / 10)
        guard listsSeries, signals.otherListCount <= mostOtherLists else {
            // Without lists of series nothing tells which to read, and with too many others a read of what changed saves too
            // little, because it asks for each of those. The newest books can still show that none is new. One that is new
            // can be in any of the lists, whatever series it names.
            if signals.newest == .proven { return .signal(.newest) }
            let reason: Basis.Reason = switch signals.listsSeries {
            case true?: .tooManyOtherLists
            case false?: .noSeriesLists
            case nil: .seriesListsNotKnown
            }
            return .everything(reason)
        }
        return signals.best.map(Basis.signal) ?? .rotation
    }

    /// What the next refresh reads.
    func nextRead(wasAskedFor: Bool, wantsEverything: Bool, now: Date) -> OPDSReadKind {
        guard !wantsEverything, needsFullRead != true, newBooksCanHide != true,
              let lastFullReadAt = signals?.lastFullReadAt,
              // One from the future means that the clock was set back.
              now >= lastFullReadAt, now.timeIntervalSince(lastFullReadAt) < Self.longestTimeWithoutFullRead
        else { return .full }
        return switch basis {
        case .signal(let signal): .quick(signal)
        // A person who asks wants to see what is new, and the rotation can be days from it.
        case .rotation: wasAskedFor ? .full : .rotation
        case .notKnownYet, .everything: .full
        }
    }

    /// Takes in how many lists a full read asked for. `counts` is whether the signals count it as one.
    private mutating func noteFullRead(lists: Int?, counts: Bool) {
        listsOfLastFullRead = lists
        storedLastFullReadCounted = Droppable(counts)
        storedUnfinishedFullReads = nil
        // It can have stored a new book and missed an older one, and so can the reads by dates or counts before it. The list
        // of newest books would then end at the first. Without that signal no read ends at a known book, and another full one
        // would only cost time.
        if !counts, signals?.newest == .proven { needsFullRead = true }
    }

    /// Takes in the signals after a read, or what is left of them. Once they count another full read, nothing makes one due
    /// any more: only the signals know which full reads count.
    mutating func noteSignals(_ new: OPDSRefreshSignals) {
        if new.fullReads > signals?.fullReads ?? 0 { (needsFullRead, newBooksCanHide) = (nil, nil) }
        // Those refreshes went by the signal from before.
        if new.best != signals?.best { storedRefreshesThatCouldNotTell = nil }
        storedSignals = Droppable(new)
    }

    mutating func noteServer(_ facts: OPDSServerFacts) {
        storedServer = Droppable(facts)
    }

    /// Takes in that a refresh goes on to a full read, because it could not tell what changed.
    mutating func noteCouldNotTell() {
        storedRefreshesThatCouldNotTell = Droppable(refreshesThatCouldNotTell + 1)
    }

    /// Takes in that a refresh could tell what changed, also if it goes on to a full read for that.
    mutating func noteCouldTell() {
        storedRefreshesThatCouldNotTell = nil
    }

    /// Call as a full read begins, because nothing is noted of one that ends with the app.
    mutating func noteFullReadBegins() {
        storedUnfinishedFullReads = Droppable(unfinishedFullReads + 1)
    }

    /// Takes in which of the stored volumes a crawl did not find, and returns those that are gone.
    /// `notedAsGone` are those of which the server itself said so long enough ago (`opdsVolumesNotedAsGone`).
    ///
    /// A catalog can change while it is read, and a list can be empty for a moment, so a volume is gone
    /// only when two complete crawls in a row did not find it, or one after the server's own answer. An incomplete one
    /// settles nothing about what it did not find.
    mutating func noteMissing(_ volumeIDs: [String], isComplete: Bool, notedAsGone: Set<String> = []) -> [String] {
        let digests = volumeIDs.map(Self.digest(of:))
        let missedBefore = missedVolumes
        missedVolumes = isComplete ? Set(digests) : missedBefore.intersection(digests)
        guard isComplete else { return [] }
        // Another one takes away what this one was the first to miss, so it is worth asking for.
        fullReadIsForGoneBooks = nil
        return zip(volumeIDs, digests).filter { missedBefore.contains($0.1) || notedAsGone.contains($0.0) }.map(\.0)
    }

    private static func digest(of volumeID: String) -> UInt64 {
        SHA256.hash(data: Data(volumeID.utf8)).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// `wasAskedFor` is for a person who is waiting for the answer, and hears it again.
    mutating func note(
        _ index: OPDSLibraryIndex, after kind: OPDSReadKind, isFirstRead: Bool, startedAt date: Date,
        wasAskedFor: Bool, endedAt: Date = .now
    ) {
        // The short wait is not for lists that were only read late. A server that is late every time would be read in
        // full every half hour.
        waitAfterCrawl(of: index.feedCount, kind: kind, startedAt: date, hadFailures: index.gaps.failedFeeds > 0)
        lastTryGotNoAnswer = nil
        reachedLimit = index.gaps.reachedLimit || !index.gaps.limitedServers.isEmpty
        if kind == .full {
            noteFullRead(
                lists: index.gaps.hidesNothing ? index.feedCount : nil,
                counts: index.hasReadAllLists && !index.volumes.isEmpty
            )
        } else {
            noteCouldTell()
        }
        if index.gaps.hidesNothing {
            let extent: Extent = switch kind {
            case .full: .everything
            case .quick: .quick
            case .rotation: .some
            }
            storedSync = Droppable(Sync(endedAt: endedAt, extent: extent))
            if kind == .full {
                (problem, problemBeforeFailure) = (nil, nil)
                lateInARow = index.gaps.readOutOfTurn ? (lateInARow ?? 0) + 1 : 0
            } else {
                // It did not look at what an earlier refresh missed.
                closed.remove(.failed)
                if problem?.kind == .failed { (problem, problemBeforeFailure) = (problemBeforeFailure, nil) }
            }
            guard problem == nil else { return }
            closed = []
            lastGoodAt = date
            wasOnFirstReadBeforeEdit = nil
        } else {
            problemBeforeFailure = nil
            lateInARow = 0
            let count = Self.seriesCount(of: index)
            let problem = Problem(
                kind: .partial,
                reason: Self.reason(for: index.gaps, countsLists: count == nil),
                isFirstRead: isFirstRead,
                hasFailedLists: index.gaps.failedFeeds > 0,
                seriesCount: count
            )
            set(problem, wasAskedFor: wasAskedFor)
        }
    }

    /// `feedCount` is that of a catalog that was read and could not be saved. `hasSeries` is nil when nobody knows
    /// whether the library has series of the source.
    mutating func note(
        _ error: any Error, after kind: OPDSReadKind, feedCount: Int?, isFirstRead: Bool, hasSeries: Bool?,
        startedAt date: Date, wasAskedFor: Bool
    ) {
        if lastGoodAt == nil, problem == nil {
            // A record of an earlier version has only the time of the last crawl, which missed nothing if there is no
            // problem.
            lastGoodAt = crawledAt
        }
        lastTryGotNoAnswer = nil
        if kind == .full {
            noteFullRead(lists: nil, counts: false)
        }
        if let feedCount {
            waitAfterCrawl(of: feedCount, kind: kind, startedAt: date, hadFailures: true)
            lateInARow = 0
        } else {
            // One request tells whether the server is well again.
            crawledAt = nil
            if !wasAskedFor, OPDSCrawlGaps.isLostConnection(error) {
                lastTryGotNoAnswer = true
                if problem?.kind == .failed, let hasSeries {
                    // A refresh in between can have stored some and been cut off, which leaves no other trace here.
                    problem?.hasSeries = hasSeries
                }
                // Otherwise the last answer still tells what the person has.
                if problem != nil || wasGoodLately(at: date) { return }
            }
        }
        let reason = switch (DatabaseFailure(error), error) {
        case (.diskFull, _): "There is not enough free space."
        case (.other, _): "It could not be saved. Close and reopen the app, then try again."
        case (nil, OPDSError.unauthorized): error.localizedDescription
        case (nil, _): OPDSCrawlGaps.reason(for: error)
        }
        set(
            Problem(kind: .failed, reason: reason, isFirstRead: isFirstRead, hasSeries: hasSeries),
            wasAskedFor: wasAskedFor
        )
    }

    private func wasGoodLately(at now: Date) -> Bool {
        guard let lastGoodAt else { return false }
        // One from the future means that the clock was set back, and nobody knows how old the library is.
        return lastGoodAt <= now && now.timeIntervalSince(lastGoodAt) < Self.longestSilence
    }

    mutating func noteCancel(at date: Date, isFirstRead: Bool) {
        cancelledAt = date
        // A problem says it itself. Without one, the next read would not show the series in batches again.
        if isFirstRead, problem == nil {
            wasOnFirstReadBeforeEdit = true
        }
    }

    /// Takes the cancel away as the next read begins. If iOS closes the app during that read, the next launch does not
    /// wait out the day.
    mutating func noteReadAfterCancel() {
        cancelledAt = nil
    }

    mutating func close() {
        if let problem {
            closed.insert(problem.kind)
        }
    }

    private mutating func waitAfterCrawl(
        of feedCount: Int, kind: OPDSReadKind, startedAt date: Date, hadFailures: Bool
    ) {
        crawledAt = date
        wait = Self.secondsPerFeed * Double(feedCount)
        if hadFailures {
            wait = min(wait, Self.longestWaitAfterFailures)
        }
        if kind != .full {
            wait = max(wait, Self.shortestWaitAfterPartOfCatalog)
        }
    }

    private mutating func set(_ newProblem: Problem, wasAskedFor: Bool) {
        if newProblem.kind == .failed, problem?.kind == .partial { problemBeforeFailure = problem }
        problem = newProblem
        if wasAskedFor {
            closed.remove(newProblem.kind)
        }
    }

    private static func seriesCount(of index: OPDSLibraryIndex) -> Problem.Count? {
        guard let count = index.seriesCount, index.gaps.failedFeeds > 0,
              index.gaps.failedFeeds == count.listed - count.read
        else {
            return nil
        }
        return Problem.Count(read: count.read, listed: count.listed)
    }

    /// `countsLists` is false when the notice already says how many series could not be read.
    private static func reason(for gaps: OPDSCrawlGaps, countsLists: Bool) -> String {
        var reasons: [String] = []
        if gaps.failedFeeds > 0 {
            if countsLists {
                reasons.append(
                    gaps.failedFeeds == 1
                        ? "One list could not be read."
                        : "\(gaps.failedFeeds.formatted()) lists could not be read."
                )
            }
            reasons += [gaps.failureReason].compactMap { $0 }
        }
        if gaps.foundNothing {
            reasons.append(
                "The server listed no books or comics, so nothing was removed. "
                    + "If the server really is empty, delete this source."
            )
        }
        if gaps.reachedLimit {
            reasons.append("The catalog has more lists than the app can read.")
        }
        if !gaps.limitedServers.isEmpty {
            reasons.append("The app reads only part of the linked catalog on \(gaps.limitedServers.joined(separator: ", ")).")
        }
        if gaps.passedOverLists {
            reasons.append("The app cannot open one or more lists of this catalog.")
        }
        if gaps.unreadableItems > 0 {
            reasons.append(
                gaps.unreadableItems == 1
                    ? "One entry could not be read."
                    : "\(gaps.unreadableItems.formatted()) entries could not be read."
            )
        }
        return reasons.joined(separator: " ")
    }
}

/// Tells the person what the library may lack of an OPDS source.
public struct SourceRefreshNotice: Identifiable, Equatable, Sendable {
    /// The source's ID.
    public let id: String
    public let title: String
    public let message: String

    init(source: Source, problem: OPDSRefreshRecord.Problem, locale: Locale = .autoupdatingCurrent) {
        func number(_ count: Int) -> String {
            count.formatted(.number.locale(locale))
        }
        let name = "“\(source.name)”"
        let effect: String?
        switch (problem.kind, isFirstRead: problem.isFirstRead == true) {
        case (.failed, isFirstRead: true) where problem.hasSeries == false:
            title = "\(name) could not be read"
            effect = "Nothing was added. The app tries again by itself."
        case (.failed, isFirstRead: true):
            title = "\(name) could not be refreshed"
            effect = "The library shown is not complete yet."
        case (.failed, isFirstRead: false):
            title = "\(name) could not be refreshed"
            effect = "The library shown may be out of date."
        case (.partial, isFirstRead: true) where problem.hasFailedLists == true:
            title = "\(name) is not complete yet"
            let whatIsHere = problem.seriesCount.map {
                "\(number($0.read)) of \(number($0.listed)) series \($0.read == 1 ? "is" : "are") here."
            }
            effect = "\(whatIsHere ?? "Some series are missing.") The app tries again by itself."
        case (.partial, isFirstRead: true):
            title = "\(name) was read only in part"
            effect = nil
        case (.partial, isFirstRead: false):
            title = "\(name) was refreshed only in part"
            effect = problem.seriesCount.map {
                "\(number($0.listed - $0.read)) of \(number($0.listed)) series could not be read and may be out of date."
            } ?? "The library shown may be out of date."
        }
        id = source.id
        message = [effect, problem.reason].compactMap { $0 }.joined(separator: " ")
    }
}

#if canImport(UIKit)
import SwiftUI

struct SourceRefreshNoticeRow: View {
    let notice: SourceRefreshNotice
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(notice.title)
                    .font(.subheadline.weight(.semibold))
                Text(notice.message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                    // The area to tap reaches into the padding of the row, which stays as high as its text.
                    .padding(-8)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
        }
    }
}
#endif
