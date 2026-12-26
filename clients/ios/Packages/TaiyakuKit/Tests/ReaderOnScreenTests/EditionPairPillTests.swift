#if canImport(UIKit)
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct EditionPairPillTests {
        private final class FrameBox {
            var frame: CGRect?
        }

        private let margin = 14.0
        private let longName = String(repeating: "Long Name ", count: 6)

        @Test func shortNamesMakeASmallCentredPill() async throws {
            let frame = try await pillFrame("English", "Japanese", width: 1376, height: 1032)
            #expect(frame.width > 100 && frame.width < 400, "pill=\(frame)")
            #expect(abs(frame.midX - 688) <= 0.5, "pill=\(frame)")
        }

        @Test("Long names are capped on a wide screen")
        func longNamesAreCapped() async throws {
            let frame = try await pillFrame(longName, longName, width: 1376, height: 1032)
            // Two names of 200 pt each, with the arrows, the swap button and the padding.
            #expect(frame.width > 400 && frame.width < 520, "pill=\(frame)")
        }

        @Test func longNamesShortenToFitAPhone() async throws {
            let frame = try await pillFrame(longName, longName, width: 402, height: 874)
            #expect(frame.minX >= margin - 0.5 && frame.maxX <= 402 - margin + 0.5, "pill=\(frame)")
            // A name that wraps would grow the pill downwards.
            #expect(frame.height < 60, "pill=\(frame)")
        }

        @Test("Offered the width it asked for, the pill asks for the same", arguments: [
            ("English, Second Printing", "Japanese"), ("Japanese", "A Much Longer Edition Name Than Two Hundred Points"),
            ("English", "German"),
        ])
        func itsWidthHolds(leading: String, trailing: String) {
            let hosting = UIHostingController(rootView: makePill(leading, trailing))
            for offered in stride(from: 120.0, through: 620.0, by: 7) {
                let first = hosting.sizeThatFits(in: CGSize(width: offered, height: 200)).width
                let second = hosting.sizeThatFits(in: CGSize(width: first, height: 200)).width
                #expect(abs(first - second) < 0.01, "\(offered): \(first) then \(second)")
            }
        }

        @Test("The leading name stands over the left page in a right-to-left interface too")
        func rightToLeftKeepsTheLeadingNameOnTheLeft() async throws {
            let box = FrameBox()
            let pill = makePill("English", "A Much Longer Edition Name")
                .onPreferenceChange(EditionPairPillLeadingNameFrameKey.self) { frame in
                    MainActor.assumeIsolated { box.frame = frame }
                }
                .environment(\.layoutDirection, .rightToLeft)
            try await show(pill, width: 1376, height: 1032)
            let name = try #require(box.frame)
            #expect(name.maxX < 688, "name=\(name)")
        }

        private func makePill(_ leading: String, _ trailing: String) -> some View {
            EditionPairPill(
                leadingTitle: leading,
                trailingTitle: trailing,
                leadingLabel: "Primary Column Edition",
                trailingLabel: "Companion Column Edition",
                role: .regularChrome,
                canSwap: true,
                onSwap: {},
                leadingMenu: { Button(leading) {} },
                trailingMenu: { Button(trailing) {} }
            )
            .padding(.horizontal, margin)
        }

        private func show(_ view: some View, width: Double, height: Double) async throws {
            let hosting = UIHostingController(rootView: view)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
        }

        private func pillFrame(
            _ leading: String,
            _ trailing: String,
            width: Double,
            height: Double
        ) async throws -> CGRect {
            let box = FrameBox()
            let pill = makePill(leading, trailing).onPreferenceChange(EditionPairPillFrameKey.self) { frame in
                MainActor.assumeIsolated { box.frame = frame }
            }
            try await show(pill, width: width, height: height)
            return try #require(box.frame)
        }
    }
}
#endif
