import Foundation
import Testing

extension Trait where Self == ConditionTrait {
    /// Marks a test, or a suite, that connects to a server it starts on this Mac.
    ///
    /// The sandbox of the macOS CI runner blocks 127.0.0.1. Such a test fails there, or passes without
    /// having checked anything when it expects that no request arrives.
    public static var needsLoopback: Self {
        .enabled(
            if: ProcessInfo.processInfo.environment["TAIYAKU_SKIP_LOOPBACK_TESTS"] != "1",
            "Skipped when TAIYAKU_SKIP_LOOPBACK_TESTS=1 because the sandboxed macOS runner blocks 127.0.0.1; run it locally."
        )
    }
}
