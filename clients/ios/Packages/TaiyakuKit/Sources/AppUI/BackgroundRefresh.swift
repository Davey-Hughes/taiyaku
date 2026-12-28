import Foundation
import os

/// What the app asks of iOS so that a refresh goes on while the app is away.
@MainActor
public protocol BackgroundTaskSystem: AnyObject {
    /// `began` can come late or never. It is not called after `refused`.
    func request(
        title: String, subtitle: String,
        began: @escaping @MainActor (any RunningBackgroundTask) -> Void, refused: @escaping @MainActor () -> Void
    )
}

/// A task that iOS has started.
@MainActor
public protocol RunningBackgroundTask: AnyObject {
    /// Called once when iOS or the person ends the task.
    var onExpiration: (@MainActor () -> Void)? { get set }
    func show(title: String, subtitle: String, fraction: Double)
    func end(_ ending: BackgroundTaskEnding)
}

public enum BackgroundTaskEnding: Equatable, Sendable {
    case done
    case failed
    /// A person cancelled at least one of the sources. iOS knows only success and failure, and this is no failure, so
    /// the text has to say that not everything was read.
    case cancelled(title: String, subtitle: String)

    /// What iOS is told.
    public var isSuccess: Bool { self != .failed }
}

/// How many lists one crawl has read, and how far the look for removed books after it is.
final class ListCount: Sendable {
    struct Check {
        let done: Int
        /// The books that are still to be asked for.
        let left: Int
    }

    private let stored = OSAllocatedUnfairLock(initialState: (lists: 0, check: Check?.none))

    var listsRead: Int { stored.withLock { $0.lists } }
    /// Nil until the look begins.
    var check: Check? { stored.withLock { $0.check } }

    /// Can be called from any thread and under another lock, so it must call nothing else.
    func note(_ listsRead: Int) {
        stored.withLock { $0.lists = listsRead }
    }

    /// As `note`.
    func noteCheck(done: Int, left: Int) {
        stored.withLock { $0.check = Check(done: done, left: left) }
    }
}

/// Decides when to ask iOS for a task, what the task shows and when it ends.
///
/// One task serves all sources that are read for a person. It follows a source from the first time that it is both
/// asked for and being read until it is no longer being read.
@MainActor
final class BackgroundRefresh {
    struct Item: Equatable {
        let id: String
        let name: String
        /// How many lists the last full read asked for, or nil if the one to come is not a full read, or nobody knows.
        let expectedLists: Int?
    }

    /// Nil never asks.
    var system: (any BackgroundTaskSystem)?
    var isRunning: Bool { task != nil }
    /// Called after each change of `isRunning`.
    var didChange: (@MainActor () -> Void)?
    /// Between two calls of `show`.
    var interval: Duration = .seconds(1)
    var locale: Locale = .autoupdatingCurrent

    /// The sources being read, as of the last update.
    private var active: Set<String> = []
    private var followed: Set<String> = []
    /// Every source followed since the last request, so that the numbers do not fall when one has been read.
    private var sinceRequest: [String: Item] = [:]
    private var failed: Set<String> = []
    /// Until the source is followed anew, not until a crawl begins: one that was cancelled can begin afterwards.
    private var cancelled: Set<String> = []
    private var counts: [String: ListCount] = [:]
    private var requestCount = 0
    /// The number of the request whose task has not begun and is still wanted.
    private var pending: Int?
    /// The requests given up before iOS answered them, by number, with how their refresh ended.
    private var givenUp: [Int: BackgroundTaskEnding] = [:]
    private var task: (any RunningBackgroundTask)?
    private var showing: Task<Void, Never>?
    /// What the running task has shown last.
    private var shownFraction = 0.0
    /// Lists and requests for removed books.
    private var shownSteps = 0

    func update(asked: [Item], active: Set<String>) {
        self.active = active
        followed.formIntersection(active)
        var hasNew = false
        for item in asked where active.contains(item.id) {
            if followed.insert(item.id).inserted {
                hasNew = true
                cancelled.remove(item.id)
            }
            sinceRequest[item.id] = item
        }
        let asks = hasNew && task == nil && pending == nil && system != nil
        if asks {
            sinceRequest = sinceRequest.filter { followed.contains($0.key) }
            failed = []
        }
        if followed.isEmpty {
            let ending = ending
            if let pending {
                givenUp[pending] = ending
            }
            pending = nil
            finish(ending)
        }
        dropEndedCounts()
        if asks {
            request()
        }
    }

    /// For each crawl as it begins, also one that nobody asked for, because a person can ask for it later.
    func beginCount(of id: String) -> ListCount {
        let count = ListCount()
        counts[id] = count
        // The new crawl takes the place of the one that failed.
        failed.remove(id)
        return count
    }

    func noteFailure(of id: String) {
        failed.insert(id)
    }

    /// To be called while the source is still being read, because the task can end as soon as it is not. The cancel of a
    /// read that nobody asked for is no part of the task.
    func noteCancel(of id: String) {
        guard followed.contains(id) else { return }
        cancelled.insert(id)
    }

    /// For a source that is edited or deleted, to be called while it is still being read. It then counts neither as read
    /// nor as cancelled. After an edit it joins again when it is asked for.
    func forget(_ id: String) {
        sinceRequest[id] = nil
    }

    /// The count of an ended crawl is part of the numbers of a task, and of no later one: its source can be asked for
    /// again before the new crawl begins.
    private func dropEndedCounts() {
        let hasTask = task != nil || pending != nil
        counts = counts.filter { active.contains($0.key) || (hasTask && sinceRequest[$0.key] != nil) }
    }

    private func request() {
        requestCount += 1
        let number = requestCount
        pending = number
        system?.request(
            title: title, subtitle: subtitle(listsRead: listsRead),
            began: { [weak self] task in
                guard let self, pending == number else {
                    task.end(self?.givenUp.removeValue(forKey: number) ?? .done)
                    return
                }
                begin(task)
            },
            refused: { [weak self] in
                guard let self else { return }
                givenUp[number] = nil
                guard pending == number else { return }
                pending = nil
                dropEndedCounts()
            }
        )
    }

    private func begin(_ newTask: any RunningBackgroundTask) {
        pending = nil
        task = newTask
        shownFraction = 0
        shownSteps = stepsDone
        newTask.onExpiration = { [weak self, weak newTask] in
            guard let self, let newTask, task === newTask else { return }
            finish(.failed)
        }
        show()
        showing = Task { [weak self, interval] in
            while (try? await Task.sleep(for: interval)) != nil {
                // The task can have ended between the end of the sleep and here.
                guard let self, !Task.isCancelled else { return }
                show()
            }
        }
        didChange?()
    }

    private func finish(_ ending: BackgroundTaskEnding) {
        guard let ended = task else { return }
        task = nil
        showing?.cancel()
        showing = nil
        ended.onExpiration = nil
        dropEndedCounts()
        // Told first, because iOS can suspend the app as soon as the task has ended.
        didChange?()
        ended.end(ending)
    }

    private func show() {
        let steps = stepsDone
        // There are fewer than before when a source is read again.
        let new = Double(max(0, steps - shownSteps))
        shownSteps = steps
        // Goes on by what is still to come, not as a share of a sum, which falls when a source joins or ends. The bar
        // would then stand, and iOS can end a task that seems to stall.
        if new > 0 {
            shownFraction += (0.99 - shownFraction) * new / (new + stepsToCome)
        }
        let isChecking = !followed.isEmpty && followed.allSatisfy { counts[$0]?.check != nil }
        task?.show(
            title: title, subtitle: isChecking ? "Checking for removed books" : subtitle(listsRead: listsRead),
            fraction: shownFraction
        )
    }

    private var title: String {
        if followed.count == 1, let id = followed.first, let item = sinceRequest[id] {
            return "Refreshing \(item.name)"
        }
        return "Refreshing \(followed.count) sources"
    }

    /// How the refresh ends if it ends now.
    private var ending: BackgroundTaskEnding {
        guard failed.isDisjoint(with: sinceRequest.keys) else { return .failed }
        let (all, cancelled) = (sinceRequest.count, cancelled.intersection(sinceRequest.keys).count)
        guard cancelled > 0 else { return .done }
        let lists = listsRead
        return .cancelled(
            title: cancelled == all ? "Refresh cancelled" : "Refreshed \(all - cancelled) of \(all) sources",
            subtitle: lists == 0 ? "No lists read" : subtitle(listsRead: lists)
        )
    }

    private var listsRead: Int {
        sinceRequest.keys.reduce(0) { $0 + (counts[$1]?.listsRead ?? 0) }
    }

    private var stepsDone: Int {
        sinceRequest.keys.reduce(listsRead) { $0 + (counts[$1]?.check?.done ?? 0) }
    }

    private func subtitle(listsRead: Int) -> String {
        switch listsRead {
        case 0: "Reading the catalog"
        case 1: "1 list read"
        default: "\(listsRead.formatted(.number.locale(locale))) lists read"
        }
    }

    /// How many lists and requests for removed books the sources still have to come, as an estimate. Always above zero while
    /// one is being read.
    private var stepsToCome: Double {
        followed.reduce(0) { sum, id in
            // After the crawl there are no more lists to come.
            if let check = counts[id]?.check { return sum + Double(max(1, check.left)) }
            let read = Double(counts[id]?.listsRead ?? 0)
            guard let lists = sinceRequest[id]?.expectedLists, lists > 0 else { return sum + read + 500 }
            let expected = Double(lists)
            // A catalog can have more lists than last time, so from nine tenths on the estimate grows with each list.
            return sum + max(expected - read, read - 0.8 * expected)
        }
    }
}
