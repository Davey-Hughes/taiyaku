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

        let kind: Kind
        let reason: String
    }

    /// When the last refresh began, or when the app was last back if it left during that refresh. It is `nil` when the
    /// refresh did not reach the catalog.
    private(set) var crawledAt: Date?
    /// How long after it the next one can run by itself.
    private(set) var wait: TimeInterval = 0
    /// The volumes that the last complete refresh did not find and none has found since, as digests of
    /// their IDs. An ID can be a whole address, and those of a large library would fill megabytes of the
    /// preferences.
    private var missedVolumes: Set<UInt64> = []
    /// What was wrong with the last refresh.
    private(set) var problem: Problem?
    /// The kinds of problem the person has read and closed since the last refresh that had none.
    private var closed: Set<Problem.Kind> = []

    /// A refresh asks for thousands of feeds in a large library, every one again each time. When it runs
    /// by itself it waits this long for each feed the last one took: about an hour for 1,000 series and 6 hours
    /// for 5,000. A refresh the person asks for never waits.
    private static let secondsPerFeed: TimeInterval = 4
    /// Lists that failed may be well again long before that.
    private static let longestWaitAfterFailures: TimeInterval = 30 * 60

    /// Whether the problem is one the person has not closed.
    var isNotice: Bool {
        problem.map { !closed.contains($0.kind) } ?? false
    }

    func isDue(at now: Date) -> Bool {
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
    mutating func note(_ index: OPDSLibraryIndex, startedAt date: Date, wasAskedFor: Bool) {
        // The short wait is not for lists that were only read late. A server that is late every time would be read in
        // full every half hour.
        waitAfterCrawl(of: index.feedCount, startedAt: date, hadFailures: index.gaps.failedFeeds > 0)
        if index.gaps.hidesNothing {
            problem = nil
            closed = []
        } else {
            set(Problem(kind: .partial, reason: Self.reason(for: index.gaps)), wasAskedFor: wasAskedFor)
        }
    }

    /// `feedCount` is that of a catalog that was read and could not be saved.
    mutating func note(_ error: any Error, feedCount: Int?, startedAt date: Date, wasAskedFor: Bool) {
        if let feedCount {
            waitAfterCrawl(of: feedCount, startedAt: date, hadFailures: true)
        } else {
            // One request tells whether the server is well again.
            crawledAt = nil
        }
        let reason = switch (DatabaseFailure(error), error) {
        case (.diskFull, _): "There is not enough free space."
        case (.other, _): "It could not be saved. Close and reopen the app, then try again."
        case (nil, OPDSError.unauthorized): error.localizedDescription
        case (nil, _): OPDSCrawlGaps.reason(for: error)
        }
        set(Problem(kind: .failed, reason: reason), wasAskedFor: wasAskedFor)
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

    private static func reason(for gaps: OPDSCrawlGaps) -> String {
        var reasons: [String] = []
        if gaps.failedFeeds > 0 {
            reasons.append(gaps.failedFeeds == 1 ? "One list could not be read." : "\(gaps.failedFeeds) lists could not be read.")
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
                    : "\(gaps.unreadableItems) entries could not be read."
            )
        }
        return reasons.joined(separator: " ")
    }
}

/// Tells the person that the library may lag behind an OPDS source.
public struct SourceRefreshNotice: Identifiable, Equatable, Sendable {
    /// The source's ID.
    public let id: String
    public let title: String
    public let message: String

    init(source: Source, problem: OPDSRefreshRecord.Problem) {
        id = source.id
        title = switch problem.kind {
        case .failed: "“\(source.name)” could not be refreshed"
        case .partial: "“\(source.name)” was refreshed only in part"
        }
        message = "The library shown may be out of date. \(problem.reason)"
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
