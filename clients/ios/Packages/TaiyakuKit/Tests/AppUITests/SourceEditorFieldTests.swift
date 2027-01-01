#if canImport(UIKit)
import CoreModels
import Storage
import SwiftUI
import Testing
import UIKit
@testable import AppUI

@MainActor
struct SourceEditorFieldTests {
    @Test("A row of the source form keeps its height when its field gets text", arguments: DynamicTypeSize.allCases)
    func rowKeepsItsHeight(textSize: DynamicTypeSize) async throws {
        let filled = [
            SourceEditorDraft(name: "Home", urlText: "https://books.home.example", authMode: .apiKey, apiKey: "tyk_1"),
            SourceEditorDraft(
                name: "Home", urlText: "https://books.home.example", authMode: .basic,
                username: "reader", password: "secret", deviceKeyName: "Phone"
            ),
        ]
        for (draft, count) in zip(filled, [3, 5]) {
            let before = try await rows(SourceEditorDraft(authMode: draft.authMode), count: count, textSize: textSize)
            let after = try await rows(draft, count: count, textSize: textSize)
            #expect(before.count == count)
            #expect(after.map(\.height) == before.map(\.height))
            // With a height that did not follow the text size, the largest text would be higher than its row.
            #expect(after.allSatisfy { $0.height >= $0.textHeight })
        }
    }

    @Test("The example address is not shown as a link", arguments: [SourceKind.taiyaku, .opds])
    func exampleAddressIsNoLink(kind: SourceKind) async throws {
        let (window, defaults) = try showForm(SourceEditorDraft(authMode: .none), kind: kind)
        defer {
            window.isHidden = true
            defaults.cleanup()
        }
        for _ in 0..<500 where Self.fields(in: window).count < 2 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let fields = Self.fields(in: window)
        try #require(fields.count == 2)
        let example = try #require(fields[1].attributedPlaceholder)
        #expect(example.string.hasPrefix("https://"))
        #expect(example.attribute(.link, at: 0, effectiveRange: nil) == nil)
    }

    @Test("The sheet of a source that is there has the switch, as the source is stored", arguments: [false, true])
    func switchOfAnExistingSource(isLive: Bool) async throws {
        let source = Source(
            id: "s", kind: .opds, name: "Shelf", baseURL: URL(string: "https://books.home.example"), browsesLive: isLive
        )
        let (window, defaults) = try showForm(SourceEditorDraft(authMode: .none), kind: .opds, existing: source)
        defer {
            window.isHidden = true
            defaults.cleanup()
        }
        func toggles(in view: UIView) -> [UISwitch] {
            (view as? UISwitch).map { [$0] } ?? view.subviews.flatMap(toggles)
        }
        for _ in 0..<500 where toggles(in: window).isEmpty {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(toggles(in: window).map(\.isOn) == [isLive])
    }

    private struct Row: Equatable {
        let height: CGFloat
        let textHeight: CGFloat
    }

    /// The rows that hold a text field, once they have stopped changing.
    private func rows(_ draft: SourceEditorDraft, count: Int, textSize: DynamicTypeSize) async throws -> [Row] {
        let (window, defaults) = try showForm(draft, textSize: textSize)
        defer {
            window.isHidden = true
            defaults.cleanup()
        }
        var rows: [Row] = []
        var unchanged = 0
        for _ in 0..<500 where unchanged < 20 {
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
            let now = Self.fields(in: window).compactMap { field in
                Self.cell(of: field).map { Row(height: $0.bounds.height, textHeight: field.intrinsicContentSize.height) }
            }
            unchanged = now.count == count && now == rows ? unchanged + 1 : 0
            rows = now
        }
        return rows
    }

    private func showForm(
        _ draft: SourceEditorDraft,
        kind: SourceKind = .taiyaku,
        existing: Source? = nil,
        textSize: DynamicTypeSize = .large
    ) throws -> (window: UIWindow, defaults: EphemeralUserDefaults) {
        let defaults = EphemeralUserDefaults()
        let environment = AppEnvironment(database: try DatabaseManager.inMemory(), userDefaults: defaults.defaults)
        // Taller than a phone: a form makes only the rows that fit.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 1600))
        window.rootViewController = UIHostingController(
            rootView: SourceEditorSheet(kind: kind, existingSource: existing, initialDraft: draft, persistsDraft: false)
                .environment(environment)
                .environment(\.dynamicTypeSize, textSize)
        )
        window.makeKeyAndVisible()
        return (window, defaults)
    }

    /// The text fields from top to bottom. UIKit does not keep the cells of a list in that order.
    private static func fields(in window: UIWindow) -> [UITextField] {
        func all(in view: UIView) -> [UITextField] {
            (view as? UITextField).map { [$0] } ?? view.subviews.flatMap(all)
        }
        return all(in: window).sorted { $0.convert($0.bounds, to: nil).minY < $1.convert($1.bounds, to: nil).minY }
    }

    private static func cell(of view: UIView) -> UICollectionViewCell? {
        (view as? UICollectionViewCell) ?? view.superview.flatMap(cell)
    }
}
#endif
