#if canImport(UIKit)
import CoreModels
import Foundation
import os
import TaiyakuAPI
import Testing
import UIKit
@testable import ReaderEngine

/// What the bench prints when it cannot make every press. Its lines are read later, by people who did not watch the
/// run, so a press that did not happen must not have a time, and a partial run must not end like a whole one.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct PaintBenchTests {
    private nonisolated static let wide = CGSize(width: 1024, height: 768)
    private nonisolated static let narrow = CGSize(width: 393, height: 852)
    /// Longer than any test takes.
    private nonisolated static let never = Duration.seconds(3600)
    private nonisolated static let matched = PageMeasurement.matched(
        score: 0.9, s: 1.1, dx: 0.02, dy: -0.03, aspectA: 0.66, aspectB: 0.66
    )

    /// One file each, and every raw page one later in English.
    private static func detail(pageCount: Int) -> TaiyakuWorkDetail {
        func edition(_ key: String, _ pages: Int) -> TaiyakuSidecarEdition {
            TaiyakuSidecarEdition(
                label: key,
                members: [TaiyakuMember(path: "\(key).cbz", sha256: key, pages: pages)],
                spreads: []
            )
        }
        let run = TaiyakuRunEntry(a: "0-\(pageCount - 1)", b: "1-\(pageCount)")
        return TaiyakuWorkDetail(
            work: TaiyakuWorkInfo(title: "Vol 1", reading: .ltr),
            editions: ["raw": edition("raw", pageCount), "en": edition("en", pageCount + 1)],
            hub: "raw",
            alignments: [TaiyakuAlignment(from: "raw", to: "en", runs: [run])]
        )
    }

    private func makeReader(
        pageCount: Int = PaintBench.pagesNeeded,
        hasOtherEdition: Bool = true,
        isAligned: Bool = false,
        viewport: CGSize = wide
    ) async throws -> Reader {
        let page = CGSize(width: 80, height: 120)
        let otherPageCount = hasOtherEdition ? pageCount + (isAligned ? 1 : 0) : 0
        let reader = try await Reader(
            pages: Array(repeating: page, count: pageCount),
            otherEditionPages: Array(repeating: page, count: otherPageCount),
            initialPage: 0,
            viewport: viewport,
            layoutMode: .single,
            workDetail: isAligned ? Self.detail(pageCount: pageCount) : nil,
            editionMapper: { from, page, to in
                guard isAligned, from != to else { return page }
                return to == "en" ? page + 1 : max(page - 1, 0)
            }
        )
        try await reader.wait("the first page had loaded") { $0.display(of: 0) == .image }
        return reader
    }

    private struct Press: Decodable {
        let layout: String
        let round: Int
        let matching: String
        let action: String
        let page: Int
        let ms: Double?
        let lead: Double?
        let measured: Bool?
        let linedUp: Bool?

        init(_ line: String) throws {
            self = try JSONDecoder().decode(Self.self, from: Data(line.dropFirst("paint ".count).utf8))
        }
    }

    private struct Run {
        let number: Int
        /// Those after the opening one.
        let lines: [String]

        var presses: [String] { lines.filter { $0.hasPrefix(#"paint {"run":\#(number),"#) } }
        var done: String { #"paint done {"run":\#(number)}"# }
        var incomplete: String { #"paint incomplete {"run":\#(number)}"# }

        func press(_ start: String) -> String {
            #"paint {"run":\#(number),"layout":\#(start)"#
        }

        func skipped(_ layout: String, _ reason: String) -> String {
            #"paint skipped {"run":\#(number),"layout":"\#(layout)","reason":"\#(reason)"}"#
        }
    }

    private func run(
        _ reader: Reader,
        settle: Duration = .zero,
        limit: Duration = .seconds(10),
        onLine: @escaping (String) -> Void = { _ in },
        onRest: @escaping () -> Void = {},
        keepScreenOn: @escaping @MainActor (Bool) -> Void = { _ in },
        makeMeasurer: @escaping @MainActor () -> PageMeasurer = PaintBench.makeEmptyMeasurer
    ) async -> Run {
        var lines: [String] = []
        let pageCount = reader.controller.currentSnapshot.totalPages
        let bench = PaintBench(
            controller: reader.controller,
            rest: {
                onRest()
                try? await Task.sleep(for: settle)
            },
            limit: limit,
            makeMeasurer: makeMeasurer,
            output: { line in
                lines.append(line)
                onLine(line)
            },
            keepScreenOn: keepScreenOn
        )
        await bench.run()
        #expect(lines.first == #"paint start {"run":\#(bench.number),"pages":\#(pageCount)}"#)
        return Run(number: bench.number, lines: Array(lines.dropFirst()))
    }

    @Test func aWholeRunTimesEveryPressAndSaysItIsDone() async throws {
        let reader = try await makeReader()
        let app = Self.emptyMeasurer()
        reader.controller.pageMeasurer = app
        let run = await run(reader)
        #expect(run.lines == run.presses + [run.done])
        let presses = try run.presses.map(Press.init)
        #expect(presses.count == 635)
        #expect(presses.allSatisfy { $0.ms != nil })
        // A tick has no more than its own frame left, of 16.7 ms.
        #expect(presses.allSatisfy { ($0.lead ?? .infinity) <= 16.7 })
        #expect(presses.filter { $0.action.contains("flip") }.count == 195)

        var rounds: [String] = []
        for press in presses {
            let round = "\(press.layout) \(press.round) \(press.matching)"
            if rounds.last != round { rounds.append(round) }
        }
        let coldFlips = Array(repeating: ["single 6 off", "single 6 on"], count: 10).flatMap { $0 }
        #expect(rounds == ["single 1 warm-up", "single 2 off", "single 3 on", "single 4 off", "single 5 on"] + coldFlips
            + ["compare 1 warm-up", "compare 2 off", "compare 3 on", "compare 4 off", "compare 5 on"])
        #expect(presses.filter { $0.action == "cold first flip" }.map(\.round) == Array(repeating: 6, count: 20))
        #expect(reader.controller.pageMeasurer === app)
    }

    /// Pages turned in the other edition would count for the reader's own, and without a rest the reader would still be
    /// loading what the last presses asked for.
    @Test func aRoundsPressesComeFromRestInItsOwnEdition() async throws {
        let reader = try await makeReader()
        var made: [String] = []
        _ = await run(reader, onLine: { line in
            guard let press = try? Press(line) else { return }
            guard press.round == 1 else { return reader.controller.cancelAllWork() }
            made.append("\(press.action) \(press.page) \(reader.edition)")
        }, onRest: { made.append("rest") })
        let steps = (40...47).flatMap { page in
            ["rest", "first flip \(page) en", "flip back \(page) raw", "repeat flip \(page) en", "flip back \(page) raw"]
                + ["rest", "page turn \(page + 1) raw"]
        }
        let turningFast = [60, 72, 84].flatMap { last in
            ["rest"] + (last - 11...last).map { "fast page turning \($0) raw" } + ["flip after fast turning \(last) en"]
        }
        // The next round's first press comes after a rest too.
        #expect(made == steps + turningFast + ["rest"])
    }

    /// SwiftUI can set it at any time, and until the first round the bench does not keep it from the reader.
    @Test func aMeasurerTheAppSetsAsTheRunStartsIsTheOneItGetsBack() async throws {
        let reader = try await makeReader()
        reader.controller.pageMeasurer = Self.emptyMeasurer()
        let app = Self.emptyMeasurer()
        _ = await run(reader) { line in
            if line.hasPrefix("paint start") { reader.controller.pageMeasurer = app }
            if line.contains(#""action""#) { reader.controller.cancelAllWork() }
        }
        #expect(reader.controller.pageMeasurer === app)
    }

    // MARK: - Page matching

    private static func emptyMeasurer(
        measure: @escaping @Sendable (PageMatchJob) async throws -> PageMeasurement = { _ in matched }
    ) -> PageMeasurer {
        PageMeasurer(cache: PageMatchCache(store: nil), measure: measure)
    }

    /// Every flip waits for its pair and nothing is measured ahead, so the first one to a page never finds it measured,
    /// unless an earlier round's measurements are still there.
    @Test func aFlipSaysWhetherItsPairWasMeasuredAndItsPageCameLinedUp() async throws {
        let reader = try await makeReader(isAligned: true)
        reader.controller.rest = Self.never
        reader.controller.waitCap = Self.never
        reader.controller.rapidPress = .zero
        let run = await run(reader, makeMeasurer: { Self.emptyMeasurer() })
        #expect(run.lines.last == run.done)

        var found: [String: Set<String>] = [:]
        for press in try run.presses.map(Press.init) {
            let state = switch (press.measured, press.linedUp) {
            case (nil, nil): "says nothing"
            case (false, false): "plain"
            case (false, true): "measured by the flip"
            case (true, true): "measured before"
            default: "\(press)"
            }
            found["\(press.matching), \(press.action)", default: []].insert(state)
        }
        var expected: [String: Set<String>] = [
            "off, cold first flip": ["plain"],
            "on, cold first flip": ["measured by the flip"],
        ]
        for matching in ["warm-up", "off", "on"] {
            let isOff = matching == "off"
            expected["\(matching), first flip"] = [isOff ? "plain" : "measured by the flip"]
            expected["\(matching), flip back"] = ["plain"]
            expected["\(matching), repeat flip"] = [isOff ? "plain" : "measured before"]
            expected["\(matching), flip after fast turning"] = [isOff ? "plain" : "measured by the flip"]
            expected["\(matching), page turn"] = ["says nothing"]
            expected["\(matching), fast page turning"] = ["says nothing"]
        }
        #expect(found == expected)
    }

    /// The page flipped back from is still on screen then, lined up.
    @Test func aFlipBackThatNeverPaintedDidNotComeLinedUp() async throws {
        let reader = try await makeReader(isAligned: true)
        reader.controller.rapidPress = .zero
        reader.controller.waitCap = Self.never
        let run = await run(reader, limit: .seconds(2), onLine: { line in
            if line.contains(#""first flip""#) {
                reader.provider.hold([40])
                reader.cache.dropPagesNotHeld()
            }
            if line.contains(#""flip back""#) { reader.controller.cancelAllWork() }
        }, makeMeasurer: { Self.emptyMeasurer() })
        let presses = try run.presses.map(Press.init)
        #expect(presses.map(\.linedUp) == [true, false])
        #expect(presses.last?.page == 41)
        #expect(presses.last?.ms == nil)
    }

    /// Any press is rapid to this reader, so no other flip waits.
    @Test func aColdFlipWaitsForItsPairHoweverSoonItIsPressed() async throws {
        let reader = try await makeReader(isAligned: true)
        reader.controller.rest = Self.never
        reader.controller.waitCap = Self.never
        reader.controller.rapidPress = Self.never
        var rapidPressAfterwards: Duration?
        let run = await run(reader, onLine: { line in
            guard line.contains(#""compare""#), rapidPressAfterwards == nil else { return }
            rapidPressAfterwards = reader.controller.rapidPress
            reader.controller.cancelAllWork()
        }, makeMeasurer: { Self.emptyMeasurer() })
        let linedUp = try run.presses.map(Press.init).filter { $0.linedUp == true }
        #expect(linedUp.count == 10)
        #expect(linedUp.allSatisfy { $0.action == "cold first flip" && $0.matching == "on" })
        #expect(rapidPressAfterwards == Self.never)
    }

    /// The shortest volume there is, whose pages for these flips are too close together not to be loaded for one
    /// another, and a long one.
    @Test(arguments: [0, 140])
    func aColdFlipComesWithoutARestAtAPageNotFlippedAtBeforeWithNeitherPageDecoded(_ morePages: Int) async throws {
        let pageCount = PaintBench.pagesNeeded + morePages
        let reader = try await makeReader(pageCount: pageCount)
        var flippedAt: Set<Int> = []
        var coldPages: [Int] = []
        var requestsBefore = (raw: 0, en: 0)
        var hasRested = false
        _ = await run(reader, onLine: { line in
            guard line.hasPrefix("paint {"), let press = try? Press(line) else { return }
            if press.action == "cold first flip" {
                coldPages.append(press.page)
                #expect(!hasRested)
                #expect(!flippedAt.contains(press.page))
                #expect(reader.provider.requestLog.dropFirst(requestsBefore.raw).contains(press.page))
                #expect(reader.otherProvider.requestLog.dropFirst(requestsBefore.en).contains(press.page))
            }
            if press.action.contains("flip") { flippedAt.insert(press.page) }
            requestsBefore = (reader.provider.requestLog.count, reader.otherProvider.requestLog.count)
            hasRested = false
            if press.layout == "compare" { reader.controller.cancelAllWork() }
        }, onRest: { hasRested = true })
        #expect(coldPages.count == 20)
        // The volume's last page would mark it as read.
        #expect(!coldPages.contains(pageCount - 1))
    }

    /// Compare Editions is timed all the same, and with the reader as it was. The rounds before are whole, so the line
    /// has to say that only these flips are missing.
    @Test func aPageThatCannotBeShownEndsTheColdFlips() async throws {
        let reader = try await makeReader()
        reader.provider.fail(pages: [5], with: URLError(.timedOut))
        let rapidPress = reader.controller.rapidPress
        var rapidPressAfterwards: Duration?
        let run = await run(reader, limit: .seconds(2)) { line in
            guard line.contains(#""action""#), line.contains(#""compare""#) else { return }
            rapidPressAfterwards = reader.controller.rapidPress
            reader.controller.cancelAllWork()
        }
        #expect(run.presses.filter { $0.contains("cold first flip") }.count == 2)
        #expect(run.lines.contains(run.skipped("single", "the rest of the cold first flips: \(Self.lost)")))
        #expect(rapidPressAfterwards == rapidPress)
    }

    /// A pair still being measured would take the processor and the network from the next round's presses.
    @Test func whatARoundIsStillMeasuringIsStoppedBeforeTheNextOnesFirstPress() async throws {
        let reader = try await makeReader(isAligned: true)
        reader.controller.rest = .zero
        reader.controller.waitCap = .zero
        // One for each measurer, in the order they were made.
        let counts = OSAllocatedUnfairLock(initialState: [(begun: Int, stopped: Int)]())
        func isMeasuringForAnotherRound() -> Bool {
            let own = reader.controller.pageMeasurer == nil ? 0 : 1
            return counts.withLock { $0.dropLast(own).contains { $0.begun > $0.stopped } }
        }
        _ = await run(reader, settle: .milliseconds(20), onLine: { line in
            guard line.contains(#""action""#) else { return }
            #expect(!isMeasuringForAnotherRound())
            if line.contains(#""compare""#) { reader.controller.cancelAllWork() }
        }, onRest: { #expect(!isMeasuringForAnotherRound()) }, makeMeasurer: {
            let index = counts.withLock {
                $0.append((begun: 0, stopped: 0))
                return $0.count - 1
            }
            return Self.emptyMeasurer { _ in
                try await withTaskCancellationHandler {
                    counts.withLock { $0[index].begun += 1 }
                    try await Task.sleep(for: Self.never)
                    return Self.matched
                } onCancel: {
                    counts.withLock { $0[index].stopped += 1 }
                }
            }
        })
        let all = counts.withLock { $0 }
        #expect(all.prefix(3).allSatisfy { $0.begun > 0 })
        #expect(!all.contains { $0.begun > $0.stopped })
    }

    /// One with a store would find the pairs the app has measured, and leave it those of the run.
    @Test func theBenchsOwnMeasurerHasNoStore() throws {
        let cache = PaintBench.makeEmptyMeasurer().cache
        let store = try #require(Mirror(reflecting: cache).children.first { $0.label == "store" })
        #expect(store.value as? any PageMatchStoring == nil)
    }

    // MARK: - What it cannot time

    /// The reader is still in its own edition then, and a flip back would be to the page already on screen. The page
    /// comes in right after, when the flip must no longer take the reader along.
    @Test func aFlipThatNeverPaintedEndsTheFlipsOfItsStep() async throws {
        let reader = try await makeReader()
        reader.otherProvider.hold([40])
        var editionsTurnedIn: Set<String> = []
        let run = await run(reader, settle: .milliseconds(100), limit: .seconds(1)) { line in
            if line.contains("null") { reader.otherProvider.release([40]) }
            if line.contains(#""page turn""#) { editionsTurnedIn.insert(reader.edition) }
        }
        #expect(editionsTurnedIn == ["raw"])
        #expect(run.lines[0] == run.press(#""single","round":1,"matching":"warm-up","action":"first flip","page":40,"#
            + #""ms":null,"lead":null,"measured":false,"linedUp":false}"#))
        #expect(run.lines[1].hasPrefix(run.press(#""single","round":1,"matching":"warm-up","action":"page turn","page":41,"#)))
        #expect(run.lines[2].hasPrefix(run.press(#""single","round":1,"matching":"warm-up","action":"first flip","page":41,"#)))
        #expect(run.lines.last == run.incomplete)
    }

    @Test func aVolumeTooShortForTheScriptIsRefusedBeforeAnyPress() async throws {
        let reader = try await makeReader(pageCount: 84)
        let app = Self.emptyMeasurer()
        reader.controller.pageMeasurer = app
        let reason = "the volume has 84 pages, and the script needs 85"
        let run = await run(reader)
        #expect(run.lines == [run.skipped("single", reason), run.skipped("compare", reason), run.incomplete])
        #expect(reader.page == 0)
        #expect(reader.saved.isEmpty)
        #expect(reader.controller.pageMeasurer === app)
    }

    @Test func aVolumeWithOneEditionIsOnlyTurned() async throws {
        let reader = try await makeReader(hasOtherEdition: false)
        let run = await run(reader)
        #expect(run.lines.first == run.skipped("single", "there is no other edition to flip to"))
        #expect(run.lines.suffix(2) == [run.skipped("compare", "there is no other edition"), run.incomplete])
        #expect(run.presses.count == 220)
        #expect(!run.presses.contains { $0.contains("flip") })
    }

    @Test func aNarrowScreenSkipsCompareEditions() async throws {
        let reader = try await makeReader(viewport: Self.narrow)
        let run = await run(reader)
        #expect(run.lines.suffix(2) == [run.skipped("compare", "the screen is too narrow"), run.incomplete])
        #expect(run.presses.count == 415)
    }

    /// The reader goes on in Single then, and would turn its pages as if nothing had happened.
    @Test func aScreenMadeNarrowDuringCompareEditionsEndsItsPart() async throws {
        let reader = try await makeReader()
        let run = await run(reader) { line in
            if line.contains(#""compare""#), reader.controller.currentSnapshot.layoutMode == .compare {
                reader.resize(to: Self.narrow)
            }
        }
        #expect(run.lines.suffix(2) == [run.skipped("compare", "the reader changed to another layout"), run.incomplete])
        #expect(run.presses.count == 416)
        #expect(reader.page == 41)
    }

    /// The page turned to comes in after the change, and paints in the other layout.
    @Test func aPressDuringWhichTheScreenIsMadeNarrowIsNotTimed() async throws {
        let reader = try await makeReader()
        var narrowing: Task<Void, any Error>?
        let run = await run(reader) { line in
            guard line.contains(#""compare""#), line.contains(#""page":41,"#) else { return }
            reader.provider.hold([47])
            narrowing = Task {
                try await reader.wait("the held page was turned to") { $0.page == 47 }
                reader.resize(to: Self.narrow)
                reader.release([47])
            }
        }
        try await #require(narrowing).value
        #expect(run.lines.suffix(2) == [run.skipped("compare", "the reader changed to another layout"), run.incomplete])
        #expect(run.presses.last?.contains(#""compare","round":1,"matching":"warm-up","action":"page turn","page":46,"#) == true)
    }

    @Test func aRunThatCannotGetToItsStartPressesNothing() async throws {
        let reader = try await makeReader()
        reader.provider.fail(pages: [40], with: URLError(.timedOut))
        let run = await run(reader, limit: .milliseconds(500))
        #expect(run.lines == [run.skipped("single", Self.lost), run.skipped("compare", Self.lost), run.incomplete])
    }

    private static let lost = "the reader could not get to where the next press is made"

    @Test func aReaderClosedBetweenPressesEndsTheRun() async throws {
        let reader = try await makeReader()
        let app = Self.emptyMeasurer()
        reader.controller.pageMeasurer = app
        let run = await run(reader) { line in
            if line.contains(#""page":49,"#) { reader.controller.cancelAllWork() }
        }
        #expect(run.presses.count == 41)
        #expect(run.lines.dropFirst(41) == closed(run))
        #expect(reader.page == 49)
        #expect(reader.controller.pageMeasurer === app)
    }

    /// The press has no page to wait for any more, which is not the reader being slow.
    @Test func aReaderClosedDuringAPressEndsTheRunWithoutATime() async throws {
        let reader = try await makeReader()
        reader.otherProvider.hold([40])
        let closing = Task {
            try await reader.wait("the flip was under way") { $0.otherProvider.requestedPages.contains(40) }
            reader.controller.cancelAllWork()
        }
        let start = ContinuousClock.now
        let run = await run(reader)
        #expect(ContinuousClock.now - start < .seconds(5))
        try await closing.value
        #expect(run.lines[...] == closed(run))
    }

    private func closed(_ run: Run) -> ArraySlice<String> {
        let reason = "the reader was closed"
        return [run.skipped("single", reason), run.skipped("compare", reason), run.incomplete]
    }

    /// A volume is closed and another opened: the first run ends while the second goes on.
    @Test func aRunThatEndsLeavesTheScreenOnForTheNext() async throws {
        let closedReader = try await makeReader()
        closedReader.controller.cancelAllWork()
        let openReader = try await makeReader()
        var isScreenKeptOn = false
        var openLines = 0
        let openRun = Task {
            await run(openReader, onLine: { _ in openLines += 1 }, keepScreenOn: { isScreenKeptOn = $0 })
        }
        try await waitUntil("the second run had begun") { openLines > 1 }
        #expect(isScreenKeptOn)

        let firstRun = await run(closedReader, keepScreenOn: { isScreenKeptOn = $0 })
        #expect(isScreenKeptOn)

        openReader.controller.cancelAllWork()
        let secondRun = await openRun.value
        #expect(!isScreenKeptOn)
        #expect(firstRun.number != secondRun.number)
    }
}
#endif
