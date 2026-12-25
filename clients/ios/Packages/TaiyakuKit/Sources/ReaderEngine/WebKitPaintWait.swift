#if canImport(UIKit)
import UIKit
import WebKit

extension WKWebView {
    /// Runs `action` once WebKit has painted and committed what the web view now shows, or after
    /// `timeoutMilliseconds` when that takes longer.
    ///
    /// WebKit keeps painted only a little more than the viewport, so a scroll view that jumps a page shows
    /// the part past that edge blank until the web process has painted it. A reader that covers the web view
    /// for a turn lifts the cover from here. The same commit brings the scroll view a scroll that the web
    /// page made itself.
    func afterPaintCommit(
        fallbackWorld: WKContentWorld,
        timeoutMilliseconds: Int = 180,
        _ action: @escaping @MainActor () -> Void
    ) {
        @MainActor
        final class OnceGate {
            var fired = false
        }

        let gate = OnceGate()
        let fireOnce: @MainActor () -> Void = {
            guard !gate.fired else { return }
            gate.fired = true
            action()
        }

        // Wait for WebKit's UIProcess presentation update and GPU tile commit across the full
        // visible viewport (with a tiny 16pt output width so memory overhead is negligible).
        // Unlike JS requestAnimationFrame alone, takeSnapshot(afterScreenUpdates: true) waits
        // for newly exposed tiles to finish rasterizing and committing before uncovering the web view.
        if window != nil && bounds.width >= 1 && bounds.height >= 1 {
            let config = WKSnapshotConfiguration()
            config.rect = bounds
            config.snapshotWidth = 16
            config.afterScreenUpdates = true
            takeSnapshot(with: config) { _, _ in
                fireOnce()
            }
        } else {
            callAsyncJavaScript(
                "return await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(() => resolve(true))));",
                arguments: [:],
                in: nil,
                in: fallbackWorld
            ) { _ in
                Task { @MainActor in
                    fireOnce()
                }
            }
        }

        let timeout = max(1, timeoutMilliseconds)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(timeout))
            fireOnce()
        }
    }
}
#endif
