#if canImport(UIKit)
import SwiftUI
import Testing
import UIKit
@testable import ReaderEngine

extension ReaderOnScreenTests {
    /// Where the edition pill stands in a bar with the reader's margins and stand-ins for its controls.
    @Suite
    @MainActor
    struct ReaderTopBarTests {
        private enum Part: Hashable {
            case bar, close, title, firstButton, lastButton
        }

        private struct FramesKey: PreferenceKey {
            static var defaultValue: [Part: CGRect] { [:] }
            static func reduce(value: inout [Part: CGRect], nextValue: () -> [Part: CGRect]) {
                value.merge(nextValue()) { first, _ in first }
            }
        }

        private final class Box {
            var parts: [Part: CGRect] = [:]
            var pill: CGRect?
            var leadingName: CGRect?
        }

        private struct Frames {
            let bar: CGRect
            let close: CGRect
            let title: CGRect
            let pill: CGRect?
            let leadingName: CGRect?
            let firstButton: CGRect
            let lastButton: CGRect

            /// The parts from left to right, for a check that none runs into the next.
            var inOrder: [CGRect] {
                [close, title, pill, firstButton, lastButton].compactMap { $0 }.sorted { $0.minX < $1.minX }
            }
        }

        private let longName = String(repeating: "Long Name ", count: 6)
        private let longTitle = String(repeating: "A Book With A Long Title ", count: 6)
        private let margin = 14.0

        @Test("On a wide screen the pill stands in the buttons' row", arguments: [1376.0, 1194.0])
        func inLineOnAWideScreen(width: Double) async throws {
            let frames = try await frames(width: width, name: longName)
            let pill = try #require(frames.pill)
            expectInLine(pill, frames, width: width)
            // Two names of 200 pt each, with the arrows, the swap button and the padding.
            #expect(pill.width > 440 && pill.width < 520, "pill=\(pill)")
            #expect(frames.bar.height < 60, "bar=\(frames.bar)")
        }

        @Test("Names shorten before the pill leaves the row")
        func shorterNamesInANarrowerRow() async throws {
            let frames = try await frames(width: 1032, name: longName)
            let pill = try #require(frames.pill)
            expectInLine(pill, frames, width: 1032)
            // The same with two names of 120 pt.
            #expect(pill.width > 280 && pill.width < 360, "pill=\(pill)")
        }

        /// On the wider screen the pill would fit in the row only with its names squeezed.
        @Test("Without room in the row the pill stands centred below it", arguments: [402.0, 840.0])
        func belowWithoutRoom(width: Double) async throws {
            let frames = try await frames(width: width, name: longName, isCompact: width < 600)
            let pill = try #require(frames.pill)
            let row = max(frames.close.maxY, frames.title.maxY, frames.lastButton.maxY)
            #expect(abs(pill.minY - row - 8) <= 0.5, "pill=\(pill) row=\(row)")
            #expect(abs(pill.midX - width / 2) <= 0.5, "pill=\(pill)")
            #expect(pill.minX >= margin - 0.5 && pill.maxX <= width - margin + 0.5, "pill=\(pill)")
            // What is measured for the banners and panels under the bar.
            #expect(abs(frames.bar.maxY - pill.maxY) <= 0.5, "bar=\(frames.bar) pill=\(pill)")
        }

        @Test("In the lower row the names share the width there is, up to 200 pt each")
        func namesShareTheLowerRow() async throws {
            let short = try await frames(width: 402, name: longName, otherName: "Japanese", isCompact: true)
            let medium = try await frames(width: 402, name: longName, otherName: "Japanese Edition", isCompact: true)
            let long = try await frames(width: 402, name: longName, isCompact: true)

            // Beside a short name the long one reaches its 200 pt, with its arrow, and the pill
            // needs no more.
            let widest = try #require(short.leadingName)
            #expect(widest.width > 195 && widest.width < 220, "name=\(widest)")

            let barWidth = 402 - 2 * margin
            for frames in [medium, long] {
                let pill = try #require(frames.pill)
                #expect(abs(pill.width - barWidth) <= 0.5, "pill=\(pill)")
                #expect(pill.minY > frames.title.maxY, "pill=\(pill)")
            }
            let halved = try #require(long.leadingName)
            #expect(halved.width > 140 && halved.width < 155, "name=\(halved)")
            // The other name's spare room goes to the long one.
            let shared = try #require(medium.leadingName)
            #expect(shared.width > halved.width + 10, "name=\(shared) halved=\(halved)")
        }

        @Test("With larger text the names grow past 200 pt in the pill's own row, and not beside the buttons")
        func namesGrowInTheirOwnRow() async throws {
            let own = try await frames(width: 744, name: longName, otherName: "Japanese", largestText: true)
            let ownPill = try #require(own.pill), ownName = try #require(own.leadingName)
            #expect(ownPill.minY > own.lastButton.maxY, "pill=\(ownPill)")
            #expect(ownName.width > 300, "name=\(ownName)")
            #expect(ownPill.minX >= margin - 0.5 && ownPill.maxX <= 744 - margin + 0.5, "pill=\(ownPill)")

            let inLine = try await frames(width: 1376, name: longName, largestText: true)
            let pill = try #require(inLine.pill), name = try #require(inLine.leadingName)
            #expect(pill.minY < inLine.lastButton.maxY, "pill=\(pill)")
            // 200 pt of text at most, with an arrow of about 40.
            #expect(name.width > 195 && name.width < 260, "name=\(name)")
        }

        /// Both widths have room for the names, but not for two sides as wide as the longer one.
        @Test("No name is cut to keep the swap button in the middle", arguments: [(900.0, true), (402.0, false)])
        func namesComeBeforeEvenSides(width: Double, isInRow: Bool) async throws {
            let name = "English, Second Printing"
            let whole = try await frames(width: 1376, name: name, otherName: "Japanese")
            let frames = try await frames(width: width, name: name, otherName: "Japanese", isCompact: width < 600)
            let pill = try #require(frames.pill), wholePill = try #require(whole.pill)
            #expect(pill.width < wholePill.width - 10, "pill=\(pill) even=\(wholePill)")
            #expect((pill.minY < frames.lastButton.maxY) == isInRow, "pill=\(pill)")
            let leading = try #require(frames.leadingName), full = try #require(whole.leadingName)
            #expect(abs(leading.width - full.width) < 0.5, "name=\(leading) whole=\(full)")
        }

        @Test("A bar whose title side is full keeps the pill out of the row")
        func belowWhenTheRowIsFull() async throws {
            let frames = try await frames(width: 1376, name: "English", isRowFull: true)
            let pill = try #require(frames.pill)
            #expect(pill.minY >= max(frames.close.maxY, frames.lastButton.maxY) + 7.5, "pill=\(pill)")
        }

        @Test("A long title gives way to the pill, but keeps 200 pt with the close button")
        func theTitleGivesWay() async throws {
            let short = try await frames(width: 1032, title: "Book", name: "English")
            let long = try await frames(width: 1032, title: longTitle, name: "English")
            #expect(short.pill == long.pill)
            let pill = try #require(long.pill)
            #expect(long.title.maxX <= pill.minX - 12 + 0.5, "title=\(long.title) pill=\(pill)")
            #expect(long.title.maxX - long.close.minX >= 200, "title=\(long.title)")

            // With a phone's narrower buttons it is the title's 200 pt that decide.
            let atLimit = try await frames(width: 680, title: longTitle, name: "English", isCompact: true)
            #expect(atLimit.title.maxX - atLimit.close.minX >= 200 - 0.5, "title=\(atLimit.title)")
            #expect(abs(try #require(atLimit.pill).midY - atLimit.firstButton.midY) <= 0.5)
            let narrower = try await frames(width: 580, title: longTitle, name: "English", isCompact: true)
            #expect(try #require(narrower.pill).minY > narrower.title.maxY, "pill=\(String(describing: narrower.pill))")
        }

        @Test("In a right-to-left interface the sides swap and the pill stays centred", arguments: [1376.0, 402.0])
        func rightToLeft(width: Double) async throws {
            let isCompact = width < 600
            let frames = try await frames(width: width, name: longName, isCompact: isCompact, direction: .rightToLeft)
            let pill = try #require(frames.pill)
            #expect(abs(frames.close.maxX - (width - margin)) <= 0.5, "close=\(frames.close)")
            #expect(abs(frames.lastButton.minX - margin) <= 0.5, "last=\(frames.lastButton)")
            #expect(frames.title.maxX < frames.close.minX && frames.title.minX > frames.firstButton.maxX)
            #expect(abs(pill.midX - width / 2) <= 0.5, "pill=\(pill)")
            if !isCompact {
                expectInLine(pill, frames, width: width)
            }
        }

        @Test("At the largest text size nothing overlaps", arguments: [1376.0, 1032.0, 402.0])
        func largestText(width: Double) async throws {
            let frames = try await frames(
                width: width, title: longTitle, name: longName, isCompact: width < 600, largestText: true
            )
            let all = frames.inOrder
            for (index, a) in all.enumerated() {
                for b in all.dropFirst(index + 1) {
                    let shared = a.intersection(b)
                    #expect(shared.isNull || shared.width < 0.5 || shared.height < 0.5, "\(a) and \(b)")
                }
            }
            let pill = try #require(frames.pill)
            #expect(pill.minX >= margin - 0.5 && pill.maxX <= width - margin + 0.5, "pill=\(pill)")
        }

        @Test("Without a pill the bar is a plain row", arguments: [1376.0, 744.0, 402.0], ["Book", nil])
        func withoutAPill(width: Double, title: String?) async throws {
            let title = title ?? longTitle
            let isCompact = width < 600
            let bar = try await frames(width: width, title: title, name: nil, isCompact: isCompact)
            let box = try await show(
                HStack(spacing: spacing(isCompact)) {
                    leading(title)
                    Spacer(minLength: isCompact ? 4 : 8)
                    trailing(isCompact: isCompact)
                },
                width: width,
                direction: .leftToRight,
                largestText: false
            )
            #expect(bar.close == box.parts[.close])
            #expect(bar.title == box.parts[.title])
            #expect(bar.firstButton == box.parts[.firstButton])
            #expect(bar.lastButton == box.parts[.lastButton])
            #expect(bar.bar == box.parts[.bar])
        }

        // MARK: - Helpers

        private func expectInLine(
            _ pill: CGRect,
            _ frames: Frames,
            width: Double,
            sourceLocation: SourceLocation = #_sourceLocation
        ) {
            #expect(abs(pill.midX - width / 2) <= 0.5, "pill=\(pill)", sourceLocation: sourceLocation)
            #expect(abs(pill.midY - frames.firstButton.midY) <= 0.5, "pill=\(pill)", sourceLocation: sourceLocation)
            #expect(abs(pill.midY - frames.lastButton.midY) <= 0.5, "pill=\(pill)", sourceLocation: sourceLocation)
            let all = frames.inOrder
            for (a, b) in zip(all, all.dropFirst()) {
                let least = a == pill || b == pill ? 12.0 : 10.0
                #expect(b.minX - a.maxX >= least - 0.5, "\(a) and \(b)", sourceLocation: sourceLocation)
            }
        }

        private func spacing(_ isCompact: Bool) -> Double { isCompact ? 6 : 10 }

        private func part(_ part: Part) -> some View {
            GeometryReader { proxy in
                Color.clear.preference(key: FramesKey.self, value: [part: proxy.frame(in: .global)])
            }
        }

        @ViewBuilder
        private func leading(_ title: String) -> some View {
            Circle().frame(width: 40, height: 40).background(part(.close))
            Text(title).font(.subheadline).lineLimit(1).padding(.horizontal, 14).padding(.vertical, 7)
                .background(part(.title))
        }

        /// As wide as the ebook reader's in Compare: 246 pt on an iPad, 162 pt on a phone.
        @ViewBuilder
        private func trailing(isCompact: Bool) -> some View {
            let size = isCompact ? 36.0 : 40.0
            Capsule().frame(width: isCompact ? size : 96, height: size).background(part(.firstButton))
            Circle().frame(width: size, height: size)
            Circle().frame(width: size, height: size)
            Circle().frame(width: size, height: size).background(part(.lastButton))
        }

        private func frames(
            width: Double,
            title: String = "Book",
            name: String?,
            otherName: String? = nil,
            isRowFull: Bool = false,
            isCompact: Bool = false,
            direction: LayoutDirection = .leftToRight,
            largestText: Bool = false
        ) async throws -> Frames {
            let bar = ReaderTopBar(spacing: spacing(isCompact), openRoom: isRowFull ? nil : isCompact ? 4 : 8) {
                leading(title)
            } centre: {
                if let name {
                    EditionPairPill(
                        leadingTitle: name,
                        trailingTitle: otherName ?? name,
                        leadingLabel: "Primary Column Edition",
                        trailingLabel: "Companion Column Edition",
                        role: .regularChrome,
                        canSwap: true,
                        onSwap: {},
                        leadingMenu: { Button(name) {} },
                        trailingMenu: { Button(name) {} }
                    )
                }
            } trailing: {
                trailing(isCompact: isCompact)
            }
            let box = try await show(bar, width: width, direction: direction, largestText: largestText)
            #expect((box.pill == nil) == (name == nil))
            return Frames(
                bar: try #require(box.parts[.bar]),
                close: try #require(box.parts[.close]),
                title: try #require(box.parts[.title]),
                pill: box.pill,
                leadingName: box.leadingName,
                firstButton: try #require(box.parts[.firstButton]),
                lastButton: try #require(box.parts[.lastButton])
            )
        }

        private func show(
            _ bar: some View,
            width: Double,
            direction: LayoutDirection,
            largestText: Bool
        ) async throws -> Box {
            let box = Box()
            let hosting = UIHostingController(rootView: VStack(spacing: 0) {
                bar.background(part(.bar)).padding(.horizontal, margin)
                Spacer()
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .environment(\.layoutDirection, direction)
            .onPreferenceChange(FramesKey.self) { parts in
                MainActor.assumeIsolated { box.parts = parts }
            }
            .onPreferenceChange(EditionPairPillFrameKey.self) { frame in
                MainActor.assumeIsolated { box.pill = frame }
            }
            .onPreferenceChange(EditionPairPillLeadingNameFrameKey.self) { frame in
                MainActor.assumeIsolated { box.leadingName = frame }
            })
            if largestText {
                hosting.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
            }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
            window.rootViewController = hosting
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            hosting.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(300))
            return box
        }
    }
}
#endif
