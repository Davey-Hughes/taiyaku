#if canImport(UIKit)
import SwiftUI
import Testing
import TestSupport
@testable import AppUI

extension HostedScreen {
    /// Higher than a phone, because a list makes only the rows that fit.
    static let tallSize = CGSize(width: 402, height: 1600)

    static func sources(of environment: AppEnvironment) -> HostedScreen {
        HostedScreen(NavigationStack { SourcesView() }.environment(environment), size: tallSize)
    }

    /// Fails with what is there when nothing comes whose words are or start with these.
    func expectToShow(_ words: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: Never.self, sourceLocation: sourceLocation) { _ = try await waitFor(words) }
    }

    /// Fails when something whose words are or start with these stays, or when `anchor` does not come.
    func expectGone(_ words: String, beside anchor: String, sourceLocation: SourceLocation = #_sourceLocation) async {
        await #expect(throws: Never.self, sourceLocation: sourceLocation) { try await waitUntilGone(words, beside: anchor) }
    }

    /// Returns once the app asks something, and fails when it does not.
    func waitForQuestion(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("No question comes", sourceLocation: sourceLocation) { alert != nil }
    }
}
#endif
