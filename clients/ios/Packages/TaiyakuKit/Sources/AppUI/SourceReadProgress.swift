import CoreModels
import Foundation
import Observation
import OPDSClient
import os
import SwiftUI

/// How far the read of a source is. A source has one for as long as it is being read, whoever asked for that.
///
/// Only `SourceReadProgressLine` reads `stage`, so that a new count draws one line again and not a whole screen.
@MainActor
@Observable
final class SourceReadProgress: Identifiable {
    enum Stage: Equatable, Sendable {
        case taiyaku
        case opds(OPDSCrawlProgress)
        case saving
        /// With the requests done.
        case checkingForRemovedBooks(Int)
    }

    /// The source's ID.
    nonisolated let id: String
    let startedAt: Date
    private(set) var stage: Stage

    /// What the crawl has said and the line does not show yet.
    private struct Unshown: Sendable {
        var latest: Stage?
        /// Whether a task is under way that will show `latest`.
        var hasUpdate = false
        /// Whether the crawl has ended, and what it says no longer counts.
        var isSaving = false

        /// Returns whether an update has to begin.
        mutating func keep(_ stage: Stage) -> Bool {
            latest = stage
            defer { hasUpdate = true }
            return !hasUpdate
        }

        mutating func take() -> Stage? {
            defer { self = Unshown(isSaving: isSaving) }
            return latest
        }
    }

    /// Held only to look at the value or change it. The requests of a crawl wait for whoever reports.
    @ObservationIgnored private nonisolated let unshown = OSAllocatedUnfairLock(initialState: Unshown())
    @ObservationIgnored private let interval: Duration
    /// The earliest time at which the text may change again.
    @ObservationIgnored private var nextChange: ContinuousClock.Instant?

    init(source: Source, startedAt: Date, interval: Duration = .milliseconds(500)) {
        id = source.id
        self.startedAt = startedAt
        self.interval = interval
        stage = source.kind == .opds ? .opds(.init(stage: .catalog, isWaitingForServer: false)) : .taiyaku
    }

    /// Can be called from anywhere. Keeps the latest and shows it at most every `interval`.
    nonisolated func report(_ progress: OPDSCrawlProgress) {
        let needsUpdate = unshown.withLock { $0.isSaving ? false : $0.keep(.opds(progress)) }
        if needsUpdate { update() }
    }

    /// For when the crawl has ended. The line keeps to its interval for this too, and shows no report after it.
    func noteSaving() {
        let needsUpdate = unshown.withLock { unshown in
            unshown.isSaving = true
            return unshown.keep(.saving)
        }
        if needsUpdate { update() }
    }

    /// For after the save. Can be called from anywhere, and is shown as `report` is.
    nonisolated func reportCheck(requestsDone: Int) {
        let needsUpdate = unshown.withLock { $0.keep(.checkingForRemovedBooks(requestsDone)) }
        if needsUpdate { update() }
    }

    /// Call before a crawl reports. The source can be crawled again before everyone who waited for the crawl before has
    /// gone on, and then the line is still the same.
    func noteCrawl() {
        unshown.withLock { $0.isSaving = false }
    }

    private nonisolated func update() {
        Task { @MainActor in
            if let nextChange {
                try? await Task.sleep(until: nextChange, clock: .continuous)
            }
            // Taken only now, so that the line shows the last value also when it came during the wait.
            guard let latest = unshown.withLock({ $0.take() }), latest != stage else { return }
            stage = latest
            nextChange = .now + interval
        }
    }

    func text(sourceName: String, locale: Locale = .autoupdatingCurrent) -> String {
        switch stage {
        case .taiyaku: "\(sourceName): reading the library"
        case .opds(let progress): "\(sourceName): \(Self.text(of: progress, locale: locale))"
        case .saving: "\(sourceName): saving"
        case .checkingForRemovedBooks(let requests):
            "\(sourceName): checking for removed books\(Self.text(ofRequests: requests, locale: locale))"
        }
    }

    private static func text(ofRequests count: Int, locale: Locale) -> String {
        switch count {
        case 0: ""
        case 1: ", 1 request done"
        default: ", \(count.formatted(.number.locale(locale))) requests done"
        }
    }

    private static func text(of progress: OPDSCrawlProgress, locale: Locale) -> String {
        func number(_ count: Int) -> String {
            count.formatted(.number.locale(locale))
        }
        let text = switch progress.stage {
        case .catalog: "reading the catalog"
        case .findingSeries(let found): "\(number(found)) series found"
        case .series(let read, let listed, nil): "\(number(read)) of \(number(listed)) series"
        case .series(let read, let listed, let library?): "\(number(read)) of \(number(listed)) series in \(library)"
        case .lists(let read): "\(number(read)) lists read"
        case .lastLists: "reading the last lists"
        }
        return progress.isWaitingForServer ? "\(text), waiting for the server" : text
    }
}

/// The line that says how far the read of a source is. Whoever shows it chooses its font and color.
struct SourceReadProgressLine: View {
    let progress: SourceReadProgress
    let sourceName: String

    var body: some View {
        Text(progress.text(sourceName: sourceName))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
    }
}
