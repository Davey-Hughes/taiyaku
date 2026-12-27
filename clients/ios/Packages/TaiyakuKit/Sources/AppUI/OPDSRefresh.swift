import CoreModels
import CryptoKit
import Foundation
import OPDSClient
import Storage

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

    /// When the last refresh began, or when the app was last back if it left during that refresh. It is `nil` when the
    /// refresh did not reach the catalog.
    private(set) var crawledAt: Date?
    /// How long after it the next one can run by itself.
    private(set) var wait: TimeInterval = 0
    /// How many lists the last crawl asked for, or nil if it missed something, because a failure shortens the wait that
    /// this is read from.
    var listsOfLastCrawl: Int? {
        guard crawledAt != nil, problem == nil else { return nil }
        return Int(wait / Self.secondsPerFeed)
    }

    /// The volumes that the last complete refresh did not find and none has found since, as digests of
    /// their IDs. An ID can be a whole address, and those of a large library would fill megabytes of the
    /// preferences.
    private var missedVolumes: Set<UInt64> = []
    /// What was wrong with the last refresh.
    private(set) var problem: Problem?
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
    var signals: OPDSRefreshSignals? {
        get { storedSignals?.signals }
        set { storedSignals = newValue.map(StoredSignals.init) }
    }

    private var storedSignals: StoredSignals?

    /// Decodes signals that it cannot read as none. They are learned again, and the rest of the record is not lost with
    /// them, nor the records of all other sources.
    private struct StoredSignals: Codable, Equatable {
        let signals: OPDSRefreshSignals?

        init(_ signals: OPDSRefreshSignals) {
            self.signals = signals
        }

        init(from decoder: any Decoder) {
            signals = try? OPDSRefreshSignals(from: decoder)
        }

        func encode(to encoder: any Encoder) throws {
            try signals.encode(to: encoder)
        }
    }

    /// A refresh asks for thousands of feeds in a large library, every one again each time. When it runs
    /// by itself it waits this long for each feed the last one took: about an hour for 1,000 series and 6 hours
    /// for 5,000. A refresh the person asks for never waits.
    private static let secondsPerFeed: TimeInterval = 4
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

    /// What the row in Sources says besides a problem.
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

    /// Takes in which of the stored volumes a crawl did not find, and returns those that are gone.
    ///
    /// A catalog can change while it is read, and a list can be empty for a moment, so a volume is gone
    /// only when two complete crawls in a row did not find it. An incomplete one settles nothing about
    /// what it did not find.
    mutating func noteMissing(_ volumeIDs: [String], isComplete: Bool) -> [String] {
        let digests = volumeIDs.map(Self.digest(of:))
        let missedBefore = missedVolumes
        missedVolumes = isComplete ? Set(digests) : missedBefore.intersection(digests)
        guard isComplete else { return [] }
        return zip(volumeIDs, digests).filter { missedBefore.contains($0.1) }.map(\.0)
    }

    private static func digest(of volumeID: String) -> UInt64 {
        SHA256.hash(data: Data(volumeID.utf8)).prefix(8).reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// `wasAskedFor` is for a person who is waiting for the answer, and hears it again.
    mutating func note(_ index: OPDSLibraryIndex, isFirstRead: Bool, startedAt date: Date, wasAskedFor: Bool) {
        // The short wait is not for lists that were only read late. A server that is late every time would be read in
        // full every half hour.
        waitAfterCrawl(of: index.feedCount, startedAt: date, hadFailures: index.gaps.failedFeeds > 0)
        lastTryGotNoAnswer = nil
        if index.gaps.hidesNothing {
            problem = nil
            closed = []
            lastGoodAt = date
            wasOnFirstReadBeforeEdit = nil
            lateInARow = index.gaps.readOutOfTurn ? (lateInARow ?? 0) + 1 : 0
        } else {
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
        _ error: any Error, feedCount: Int?, isFirstRead: Bool, hasSeries: Bool?, startedAt date: Date, wasAskedFor: Bool
    ) {
        if lastGoodAt == nil, problem == nil {
            // A record of an earlier version has only the time of the last crawl, which missed nothing if there is no
            // problem.
            lastGoodAt = crawledAt
        }
        lastTryGotNoAnswer = nil
        if let feedCount {
            waitAfterCrawl(of: feedCount, startedAt: date, hadFailures: true)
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

    private mutating func waitAfterCrawl(of feedCount: Int, startedAt date: Date, hadFailures: Bool) {
        crawledAt = date
        wait = Self.secondsPerFeed * Double(feedCount)
        if hadFailures {
            wait = min(wait, Self.longestWaitAfterFailures)
        }
    }

    private mutating func set(_ newProblem: Problem, wasAskedFor: Bool) {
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
