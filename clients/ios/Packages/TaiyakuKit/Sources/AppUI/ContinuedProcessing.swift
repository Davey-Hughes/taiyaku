#if os(iOS)
import BackgroundTasks
import Foundation
import os

/// Asks iOS for a continued processing task, which lets the app go on with what a person began after it has left the
/// screen. Only the app target makes one, so that no test talks to iOS.
@available(iOS 26.0, *)
@MainActor
public final class ContinuedProcessing: BackgroundTaskSystem {
    private nonisolated static let log = Logger(subsystem: "dev.taiyaku", category: "ContinuedProcessing")

    private let bundleID: String

    /// `Info.plist` has to permit `<bundleID>.refresh.*`.
    public init(bundleID: String) {
        self.bundleID = bundleID
    }

    public func request(
        title: String, subtitle: String,
        began: @escaping @MainActor (any RunningBackgroundTask) -> Void, refused: @escaping @MainActor () -> Void
    ) {
        // A new one for each request, because iOS ends an app that registers one twice.
        let identifier = "\(bundleID).refresh.\(UUID().uuidString)"
        let answer = Answer(began: began, refused: refused)
        // iOS calls the launch handler on a background queue, and its header names no queue for the expiration handler.
        // Without `@Sendable` they would belong to the main actor, and the app would crash on any other queue.
        let isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil) {
            @Sendable task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                DispatchQueue.main.async { answer.refuse() }
                return
            }
            let running = ContinuedTask(task)
            // Set before the main actor has its turn, because iOS ends a task without a handler with no warning.
            task.expirationHandler = { @Sendable in
                DispatchQueue.main.async { running.expire() }
            }
            DispatchQueue.main.async { answer.begin(running) }
        }
        guard isRegistered else {
            Self.log.error("Info.plist does not permit \(identifier, privacy: .public)")
            answer.refuse()
            return
        }
        // Apple asks not to submit from the main thread. The priority is high because the person can leave at once.
        Task.detached(priority: .userInitiated) {
            do {
                try await Self.submit(identifier: identifier, title: title, subtitle: subtitle)
            } catch {
                let details = error as NSError
                // The first two are no fault of the app: Background App Refresh is off or this is the simulator, or
                // iOS has no room for a task now.
                let level: OSLogType = switch (error as? BGTaskScheduler.Error)?.code {
                case .unavailable, .immediateRunIneligible: .default
                default: .error
                }
                Self.log.log(level: level, """
                    iOS refuses a task: \(details.domain, privacy: .public) \(details.code, privacy: .public), \
                    \(String(describing: error), privacy: .private)
                    """)
                await answer.refuse()
            }
        }
    }

    private nonisolated static func submit(identifier: String, title: String, subtitle: String) async throws {
        let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: subtitle)
        // A task that waits in the queue of iOS would begin at a time that nobody expects.
        request.strategy = .fail
        if #available(iOS 27.0, *) {
            try await BGTaskScheduler.shared.submitTaskRequest(request)
        } else {
            try BGTaskScheduler.shared.submit(request)
        }
    }
}

/// Passes on the first answer to a request and no other. iOS keeps the launch handler for as long as the app runs, so
/// this also lets go of what the request was for.
@available(iOS 26.0, *)
@MainActor
private final class Answer {
    private var began: (@MainActor (any RunningBackgroundTask) -> Void)?
    private var refused: (@MainActor () -> Void)?

    init(began: @escaping @MainActor (any RunningBackgroundTask) -> Void, refused: @escaping @MainActor () -> Void) {
        self.began = began
        self.refused = refused
    }

    func begin(_ task: ContinuedTask) {
        // iOS can end a task before the main actor hears that it began.
        guard !task.hasEnded, let began else {
            task.end(.failed)
            refuse()
            return
        }
        self.began = nil
        refused = nil
        began(task)
    }

    func refuse() {
        let refused = refused
        began = nil
        self.refused = nil
        refused?()
    }
}

/// The task's expiration handler keeps this alive until `end` clears it.
@available(iOS 26.0, *)
@MainActor
private final class ContinuedTask: RunningBackgroundTask {
    /// One list more moves the progress even after many thousands.
    private nonisolated static let units: Int64 = 1_000_000_000

    var onExpiration: (@MainActor () -> Void)?
    private(set) var hasEnded = false
    /// Only the main actor uses it once the launch handler has set it up.
    private nonisolated(unsafe) let task: BGContinuedProcessingTask

    nonisolated init(_ task: BGContinuedProcessingTask) {
        self.task = task
        task.progress.totalUnitCount = Self.units
    }

    func show(title: String, subtitle: String, fraction: Double) {
        guard !hasEnded else { return }
        task.progress.completedUnitCount = Int64(fraction * Double(Self.units))
        task.updateTitle(title, subtitle: subtitle)
    }

    func end(_ ending: BackgroundTaskEnding) {
        guard !hasEnded else { return }
        hasEnded = true
        onExpiration = nil
        switch ending {
        case .done: task.progress.completedUnitCount = Self.units
        case .failed: break
        // The progress stays where it is, because a full bar would say that everything was read.
        case .cancelled(let title, let subtitle): task.updateTitle(title, subtitle: subtitle)
        }
        task.setTaskCompleted(success: ending.isSuccess)
        task.expirationHandler = nil
    }

    func expire() {
        guard !hasEnded else { return }
        let onExpiration = onExpiration
        self.onExpiration = nil
        onExpiration?()
        // iOS can end an app that leaves an expired task open.
        end(.failed)
    }
}
#endif
