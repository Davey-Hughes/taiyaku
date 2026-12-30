#if canImport(UIKit)
import CoreModels
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    @Suite
    @MainActor
    struct ReadingLineTests {
        struct Screen: CustomTestStringConvertible, Sendable {
            let width: Double
            let height: Double
            let isRegularWidth: Bool
            var largestText = false
            var testDescription: String { "\(Int(width)) x \(Int(height))\(largestText ? ", largest text" : "")" }
        }

        private struct ControlsFrameKey: PreferenceKey {
            static var defaultValue: CGRect? { nil }
            static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) { value = value ?? nextValue() }
        }

        private final class FrameBox {
            var rows: [CGRect] = []
            var title: CGRect?
            var controls: CGRect?
        }

        // Long enough to need two lines on either screen if the row allowed them.
        private let title = String(repeating: "A Chapter With A Very Long Title ", count: 8)
        private let readout = "12 / 34  •  56%"

        @Test("The menu leaves the line exactly the room it takes on the page", arguments: [
            Screen(width: 1376, height: 1032, isRegularWidth: true),
            Screen(width: 402, height: 874, isRegularWidth: false),
            Screen(width: 402, height: 874, isRegularWidth: false, largestText: true),
        ])
        func theLineStandsWhereTheMenuLeavesRoom(screen: Screen) async throws {
            let page = try await measure(line(isMenuOpen: false, on: screen), on: screen)
            // Stacked as the readers stack their menu.
            let menu = try await measure(
                ZStack {
                    VStack(spacing: 0) {
                        Spacer()
                        ReaderBottomBar(title: title, readout: readout, isRegularWidth: screen.isRegularWidth) {
                            Slider(value: .constant(0.5))
                                .background {
                                    GeometryReader { proxy in
                                        Color.clear.preference(key: ControlsFrameKey.self, value: proxy.frame(in: .global))
                                    }
                                }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .ignoresSafeArea(edges: .bottom)
                    line(isMenuOpen: true, on: screen)
                },
                on: screen
            )

            let pageRow = try #require(page.box.rows.first)
            #expect(page.box.rows.count == 1, "\(page.box.rows)")
            #expect(menu.box.rows == page.box.rows, "page=\(page.box.rows) menu=\(menu.box.rows)")

            // The bar keeps 8 pt under its controls. A copy of another height would push them off that.
            let controls = try #require(menu.box.controls)
            #expect(abs(pageRow.minY - controls.maxY - 8) <= 0.5, "controls=\(controls) row=\(pageRow)")
            #expect(abs(pageRow.minX - controls.minX) <= 0.5, "controls=\(controls) row=\(pageRow)")
            #expect(abs(pageRow.maxX - controls.maxX) <= 0.5, "controls=\(controls) row=\(pageRow)")

            // Otherwise the case measures the ordinary text size a second time.
            if screen.largestText {
                #expect(pageRow.height > 22, "page=\(pageRow)")
            }

            // The page keeps this much clear of its text, so the line must fill it and no more.
            let room = BookViewportMetrics.readingLineReserve(shown: true, traits: page.traits)
            #expect(abs(screen.height - pageRow.minY - room) < 1, "page=\(pageRow) room=\(room)")
        }

        /// The `/book` reader's readout and the EPUB reader's.
        @Test("At the largest text size the title keeps some room beside the progress", arguments: [
            Screen(width: 402, height: 874, isRegularWidth: false, largestText: true),
            Screen(width: 375, height: 667, isRegularWidth: false, largestText: true),
        ], ["123 / 456  •  100%", "Page 123 of 456 • 100%"])
        func theTitleKeepsRoomAtTheLargestSize(screen: Screen, readout: String) async throws {
            let shown = try await measure(line(readout: readout, isMenuOpen: false, on: screen), on: screen)
            let row = try #require(shown.box.rows.first)
            let titleFrame = try #require(shown.box.title)

            // At its own width the line gives a title no more room than its text needs. The rest of the line is what no
            // title can have.
            let short = try await measure(ReadingLine(title: "A", readout: readout).fixedSize(), on: screen)
            let shortRow = try #require(short.box.rows.first)
            let shortTitle = try #require(short.box.title)
            let room = row.width - (shortRow.width - shortTitle.width)
            #expect(room >= 60, "room=\(room) row=\(row) short=\(shortRow), \(shortTitle)")
            // The title is cut after a whole letter, so it can leave some of its room, but less than the width of one.
            // No letter is wider than the line is high.
            #expect(titleFrame.width > room - row.height, "title=\(titleFrame) room=\(room)")
        }

        /// Only the theme's page colour is behind the line here. What the menu's glass makes of that
        /// colour is not measured.
        @Test(
            "The line keeps 3:1 against the bare page colour in every theme",
            arguments: BookTheme.allCases, [ColorSchemeContrast.standard, .increased]
        )
        func theLineKeepsItsContrastWithThePageColour(theme: BookTheme, increase: ColorSchemeContrast) {
            let backdrop = theme.backgroundRGB
            var last: [CGFloat]?
            for step in 0...10 {
                let ink = rgba(ReadingLineInk.color(theme: theme, menuShare: Double(step) / 10, contrast: increase))
                let seen = zip(ink, [backdrop.r, backdrop.g, backdrop.b]).map { $0 * ink[3] + $1 * (1 - ink[3]) }
                let contrast = contrast(seen, [backdrop.r, backdrop.g, backdrop.b])
                #expect(contrast >= 3, "share=\(step)/10 contrast=\(contrast)")
                if let last {
                    let change = zip(ink, last).map { abs($0 - $1) }.max() ?? 0
                    #expect(change < 0.1, "share=\(step)/10 change=\(change)")
                }
                last = ink
            }
            let muted = theme.mutedTextRGB
            let opacity = increase == .increased ? 1 : 0.85
            #expect(zip(rgba(ReadingLineInk.color(theme: theme, menuShare: 0, contrast: increase)), [muted.r, muted.g, muted.b, opacity])
                .allSatisfy { abs($0 - $1) < 0.01 })
            func secondaryLabel(_ contrast: UIAccessibilityContrast) -> [CGFloat] {
                rgba(UIColor.secondaryLabel.resolvedColor(
                    with: UITraitCollection { traits in
                        traits.userInterfaceStyle = theme.isDark ? .dark : .light
                        traits.accessibilityContrast = contrast
                    }
                ))
            }
            let secondary = secondaryLabel(increase == .increased ? .high : .normal)
            if increase == .increased {
                // Otherwise the case measures the standard colour a second time.
                #expect(secondary != secondaryLabel(.normal))
            }
            #expect(zip(rgba(ReadingLineInk.color(theme: theme, menuShare: 1, contrast: increase)), secondary)
                .allSatisfy { abs($0 - $1) < 0.01 })
        }

        @Test("With Increase Contrast the line keeps 4.5:1 on the bare page in every theme", arguments: BookTheme.allCases)
        func increasedContrastReachesSmallText(theme: BookTheme) {
            let page = theme.backgroundRGB
            let backdrop: [CGFloat] = [page.r, page.g, page.b]
            let ink = rgba(ReadingLineInk.color(theme: theme, menuShare: 0, contrast: .increased))
            let seen = zip(ink, backdrop).map { $0 * ink[3] + $1 * (1 - ink[3]) }
            let ratio = contrast(seen, backdrop)
            #expect(ratio >= 4.5, "contrast=\(ratio)")
        }

        // MARK: - Helpers

        private func rgba(_ color: UIColor) -> [CGFloat] {
            var (red, green, blue, alpha) = (CGFloat.zero, CGFloat.zero, CGFloat.zero, CGFloat.zero)
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return [red, green, blue, alpha]
        }

        /// The WCAG contrast ratio of two opaque colours.
        private func contrast(_ a: [CGFloat], _ b: [CGFloat]) -> CGFloat {
            func luminance(_ color: [CGFloat]) -> CGFloat {
                let linear = color.prefix(3).map { $0 <= 0.03928 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
                return 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
            }
            let (x, y) = (luminance(a), luminance(b))
            return (max(x, y) + 0.05) / (min(x, y) + 0.05)
        }

        private func line(readout: String? = nil, isMenuOpen: Bool, on screen: Screen) -> StandingReadingLine {
            StandingReadingLine(
                title: title,
                readout: readout ?? self.readout,
                isRegularWidth: screen.isRegularWidth,
                isMenuOpen: isMenuOpen,
                theme: .warmPaper
            )
        }

        private func measure(
            _ view: some View,
            on screen: Screen
        ) async throws -> (box: FrameBox, traits: UITraitCollection) {
            let box = FrameBox()
            let hosting = UIHostingController(
                rootView: view
                    .onPreferenceChange(ReadingLineMarksKey.self) { marks in
                        MainActor.assumeIsolated { box.rows = marks.map(\.frame) }
                    }
                    .onPreferenceChange(ReadingLineTitleFrameKey.self) { frame in
                        MainActor.assumeIsolated { box.title = frame }
                    }
                    .onPreferenceChange(ControlsFrameKey.self) { frame in
                        MainActor.assumeIsolated { box.controls = frame }
                    }
            )
            hosting.traitOverrides.horizontalSizeClass = screen.isRegularWidth ? .regular : .compact
            if screen.largestText {
                hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            }
            // A home indicator, which the page's row and the bar have to reach into alike.
            hosting.additionalSafeAreaInsets.bottom = 34
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: screen.width, height: screen.height))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            return (box, hosting.traitCollection)
        }
    }
}
#endif
