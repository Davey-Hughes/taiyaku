#if DEBUG && canImport(UIKit)
import QuartzCore
import UIKit

/// Times a press from the call to the frame that shows what it asked for.
@MainActor
final class PaintClock {
    struct Paint {
        /// From the call to the `targetTimestamp` of the first display-link tick that found the press painted.
        let milliseconds: Double
        /// The milliseconds left until that `targetTimestamp` when the tick found it. Near zero or below, the page may
        /// have been painted too late for that frame, and the press may have taken longer than `milliseconds`.
        let lead: Double
    }

    private var link: CADisplayLink?
    private var giveUp: Task<Void, Never>?
    private var pressedAt: CFTimeInterval = 0
    private var isPainted: () -> Bool = { false }
    private var result: CheckedContinuation<Paint?, Never>?

    /// Makes the press and waits until `isPainted` holds; `nil` after `limit`. One press at a time.
    func time(
        limit: Duration = .seconds(10),
        press: () -> Void,
        isPainted: @escaping () -> Bool
    ) async -> Paint? {
        self.isPainted = isPainted
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        // At the system's own choice of rate a tick can come frames after the paint.
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 120, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link

        pressedAt = CACurrentMediaTime()
        press()
        // Not left to the ticks, which stop with the screen.
        giveUp = Task { [weak self] in
            try? await Task.sleep(for: limit)
            guard !Task.isCancelled else { return }
            self?.stop(with: nil)
        }
        return await withCheckedContinuation { result = $0 }
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard isPainted() else { return }
        let target = link.targetTimestamp
        stop(with: Paint(milliseconds: (target - pressedAt) * 1000, lead: (target - CACurrentMediaTime()) * 1000))
    }

    private func stop(with paint: Paint?) {
        link?.invalidate()
        link = nil
        giveUp?.cancel()
        giveUp = nil
        isPainted = { false }
        result?.resume(returning: paint)
        result = nil
    }
}
#endif
