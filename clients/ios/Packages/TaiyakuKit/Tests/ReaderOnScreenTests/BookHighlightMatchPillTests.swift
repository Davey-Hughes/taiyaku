#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign
import Testing
import TestSupport
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct BookHighlightMatchPillTests {
        enum Device: CaseIterable {
            case pad, phone, phoneOnItsSide

            var size: CGSize {
                switch self {
                case .pad: CGSize(width: 1032, height: 1376)
                case .phone: CGSize(width: 402, height: 874)
                case .phoneOnItsSide: CGSize(width: 956, height: 440)
                }
            }

            var safeAreaBottom: Double {
                switch self {
                case .pad: 20
                case .phone: 34
                case .phoneOnItsSide: 21
                }
            }

            /// A large phone is of regular width on its side, and keeps a phone's margins.
            var isRegularWidth: Bool { self != .phone }
            var isRegularHeight: Bool { self != .phoneOnItsSide }
        }

        /// The default size, the last one that the pill and the room under the text grow with, and the largest there is.
        private nonisolated static let textSizes: [UIContentSizeCategory] = [
            .large, .accessibilityMedium, .accessibilityExtraExtraExtraLarge,
        ]

        /// Longer than its room on every device.
        private let longName = String(repeating: "A Chapter With A Very Long Name ", count: 8) + "End"
        private let longProgress = "1234 / 1234  •  100%"

        @Test(
            "The pill stands between the chapter's name and the progress, which stay in their row, and below the end of the text",
            arguments: Device.allCases, textSizes
        )
        func highlightMatchPillStandsInTheLine(_ device: Device, _ textSize: UIContentSizeCategory) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let without = try await show(longName, longProgress, on: device, textSize, hasPill: false)
            let with = try await show(longName, longProgress, on: device, textSize)
            let pill = try #require(with.pill)
            let row = try #require(with.row)
            let name = try #require(with.name)
            let progress = try #require(with.progress)

            let before = try #require(without.row)
            #expect(isSame(row, before), "row=\(row) without the pill=\(before)")
            let progressBefore = try #require(without.progress)
            #expect(isSame(progress, progressBefore), "progress=\(progress) without the pill=\(progressBefore)")
            #expect(abs(name.minX - row.minX) <= 0.5, "name=\(name) row=\(row)")

            // Half a point for rounding, of the 8 on either side.
            #expect(pill.minX - name.maxX >= 7.5, "name=\(name) pill=\(pill)")
            #expect(progress.minX - pill.maxX >= 7.5, "pill=\(pill) progress=\(progress)")
            #expect(name.width >= 20, "name=\(name)")
            #expect(abs(pill.midY - row.midY) <= 0.5, "pill=\(pill) row=\(row)")
            let middle = min(device.size.width / 2, progress.minX - 8 - pill.width / 2)
            #expect(abs(pill.midX - middle) <= 1, "pill=\(pill) progress=\(progress)")

            // Each layer has an unseen copy of what the other draws, and VoiceOver must not find the copies.
            for label in [longName, longProgress, "Highlight match", "Turn Off Highlight Match"] {
                #expect(with.labels.filter { $0 == label }.count == 1, "\(label) in \(with.labels)")
            }

            if textSize == .large {
                #expect(row.height < 20, "row=\(row)")
            } else {
                // Otherwise the case measures the default size.
                #expect(row.height > 22, "row=\(row)")
            }
            #expect(pill.height > 20, "pill=\(pill)")
            if device == .pad {
                #expect(pill.width > 120, "pill=\(pill)")
                #expect(textSize == .large ? pill.height <= 32 : pill.height > 32, "pill=\(pill)")
            } else {
                // The symbol, which stays as small with large text.
                #expect(pill.width < 80 && pill.height <= 32, "pill=\(pill)")
            }

            let traits = UITraitCollection { traits in
                traits.horizontalSizeClass = device.isRegularWidth ? .regular : .compact
                traits.verticalSizeClass = device.isRegularHeight ? .regular : .compact
                traits.preferredContentSizeCategory = textSize
            }
            let endOfText = BookViewportMetrics.resolve(
                width: device.size.width,
                height: device.size.height,
                safeAreaTop: 0,
                safeAreaBottom: device.safeAreaBottom,
                readingLineReserve: BookViewportMetrics.readingLineReserve(shown: true, traits: traits),
                windowFillsScreen: true,
                previous: nil
            ).bottomInset
            let top = device.size.height - pill.minY
            #expect(top < endOfText, "the pill reaches \(top) up from the bottom, and the text ends at \(endOfText)")
        }

        @Test("The pill is the same and in the same place whatever the chapter is called", arguments: Device.allCases)
        func highlightMatchPillDoesNotFollowTheChapter(_ device: Device) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let long = try #require(try await show(longName, longProgress, on: device, .large).pill)
            for name in ["One", ""] {
                let short = try #require(try await show(name, longProgress, on: device, .large).pill)
                #expect(isSame(long, short), "long=\(long) \"\(name)\"=\(short)")
            }
        }

        @Test("Without chapter and progress the pill stands in the middle, at the same height", arguments: Device.allCases, textSizes)
        func highlightMatchPillStandsAlone(_ device: Device, _ textSize: UIContentSizeCategory) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            let beside = try #require(try await show(longName, longProgress, on: device, textSize).pill)
            for name in [longName, ""] {
                let shown = try await show(name, nil, on: device, textSize)
                let pill = try #require(shown.pill)
                #expect(shown.row == nil)
                #expect(abs(pill.midX - device.size.width / 2) <= 0.5, "\"\(name)\": pill=\(pill)")
                #expect(abs(pill.midY - beside.midY) <= 0.5, "\"\(name)\": pill=\(pill) beside the line=\(beside)")
                #expect(abs(pill.width - beside.width) <= 0.5, "\"\(name)\": pill=\(pill) beside the line=\(beside)")
            }
        }

        @Test("The ✕ takes 44 by 44 points and ends the mode, and VoiceOver finds the pill's name", arguments: [true, false])
        func highlightMatchPillEndsTheMode(isPadLayout: Bool) async throws {
            let automation = try AccessibilityAutomation()
            defer { automation.end() }
            var ends = 0
            let hosting = UIHostingController(rootView: BookHighlightMatchPill(isPadLayout: isPadLayout) { ends += 1 })
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))

            let elements = AccessibilityAutomation.elements(in: window)
            #expect(elements.filter { $0.accessibilityLabel == "Highlight match" }.count == 1)
            let button = try #require(elements.first { $0.accessibilityLabel == "Turn Off Highlight Match" })
            // Half a point for rounding: the frame is in the screen's points.
            let frame = button.accessibilityFrame
            #expect(frame.width >= 43.5 && frame.height >= 43.5, "frame=\(frame)")
            #expect(button.accessibilityActivate())
            #expect(ends == 1)
        }

        // MARK: - Helpers

        private struct Shown {
            var row: CGRect?
            var name: CGRect?
            var progress: CGRect?
            var pill: CGRect?
            /// What VoiceOver finds.
            var labels: [String] = []
        }

        private final class FrameBox {
            var shown = Shown()
        }

        private func isSame(_ a: CGRect, _ b: CGRect) -> Bool {
            abs(a.minX - b.minX) < 0.1 && abs(a.minY - b.minY) < 0.1
                && abs(a.width - b.width) < 0.1 && abs(a.height - b.height) < 0.1
        }

        /// Shows the line and the pill as the reader stacks them, and the pill alone without a `progress`.
        private func show(
            _ name: String,
            _ progress: String?,
            on device: Device,
            _ textSize: UIContentSizeCategory,
            hasPill: Bool = true
        ) async throws -> Shown {
            let isPadLayout = TaiyakuChromeMetrics.usesPadLayout(
                isRegularWidth: device.isRegularWidth,
                isRegularHeight: device.isRegularHeight
            )
            let pill = BookHighlightMatchPill(isPadLayout: isPadLayout) {}
            let box = FrameBox()
            let hosting = UIHostingController(
                rootView: ZStack {
                    if let progress {
                        StandingReadingLine(
                            title: name,
                            readout: progress,
                            isRegularWidth: isPadLayout,
                            isMenuOpen: false,
                            theme: .warmPaper,
                            pill: hasPill ? pill : nil
                        )
                    }
                    if hasPill {
                        StandingHighlightMatchPill(pill: pill, title: name, readout: progress, isRegularWidth: isPadLayout)
                    }
                }
                .onPreferenceChange(ReadingLineMarksKey.self) { marks in
                    MainActor.assumeIsolated { box.shown.row = marks.first?.frame }
                }
                .onPreferenceChange(ReadingLineTitleFrameKey.self) { frame in
                    MainActor.assumeIsolated { box.shown.name = frame }
                }
                .onPreferenceChange(BookHighlightMatchPillFrameKey.self) { frame in
                    MainActor.assumeIsolated { box.shown.pill = frame }
                }
            )
            hosting.traitOverrides.preferredContentSizeCategory = textSize
            hosting.additionalSafeAreaInsets.bottom = device.safeAreaBottom
            let window = UIWindow(frame: CGRect(origin: .zero, size: device.size))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            let elements = AccessibilityAutomation.elements(in: window)
            box.shown.labels = elements.compactMap(\.accessibilityLabel)
            if let progress {
                box.shown.progress = elements.first { $0.accessibilityLabel == progress }?.accessibilityFrame
            }
            return box.shown
        }
    }
}
#endif
