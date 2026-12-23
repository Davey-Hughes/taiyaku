#if DEBUG && canImport(UIKit)
import CoreModels
import Foundation
import UIKit

/// Turns and flips the pages of an opened volume by itself, and prints how long each press took to paint. An app
/// launched with `TAIYAKU_PAINT_BENCH` in its environment runs it on every volume opened.
///
/// A run starts with `paint start {"run":…,"pages":…}`. Every line has the run's number, since one volume can be
/// closed and another opened before the first run has noticed. A press prints
/// `paint {"run":…,"layout":…,"round":…,"matching":…,"action":…,"page":…,"ms":…,"lead":…}`. `page` is the index of the
/// page it led to, and `ms` and `lead` are those of `PaintClock.Paint`, or `null` for a press that never painted.
/// A press that only takes the reader to where the next one is made prints nothing.
/// What is left out prints `paint skipped {"run":…,"layout":…,"reason":…}`. The last line is `paint done {"run":…}`
/// when every press of the script was made and painted, and `paint incomplete {"run":…}` otherwise.
///
/// `matching` is `"off"` in the rounds without page matching and `"on"` in those with it. Each layout's first round has
/// it on and says `"warm-up"`: it is the one that finds the pages' files not yet fetched, so its times are not to be
/// compared. The cold first flips come after Single's rounds, under a round number of their own, off and on in turn.
///
/// A flip's line ends with `"measured":…,"linedUp":…`: whether the two pages it lines up were measured when it was
/// pressed, and whether its page came lined up. Both are `false` with matching off, and for a flip back to the page read.
@MainActor
final class PaintBench {
    static var isRequested: Bool {
        ProcessInfo.processInfo.environment["TAIYAKU_PAINT_BENCH"] != nil
    }

    private enum Action: String {
        case firstFlip = "first flip"
        case flipBack = "flip back"
        case repeatFlip = "repeat flip"
        case pageTurn = "page turn"
        case fastPageTurning = "fast page turning"
        case flipAfterFastTurning = "flip after fast turning"
        case coldFirstFlip = "cold first flip"
    }

    private enum Matching: String {
        case warmUp = "warm-up"
        case off
        case on
    }

    private struct Round {
        let layout: PageLayoutMode
        let number: Int
        let matching: Matching
    }

    /// Leaves out the rest of a layout.
    private struct Skipped: Error {
        let reason: String
    }

    private static var runsStarted = 0
    /// Counted, because a run whose reader was closed can end during the next one.
    private static var runsUnderWay = 0

    private static let firstPage = 40
    private static let steps = 8
    private static let fastTurns = 12
    /// In Single a flip follows each time, and one such flip a round would be too few to compare.
    private static let timesTurningFast = 3
    static let pagesNeeded = firstPage + steps + timesTurningFast * fastTurns + 1
    private static let rounds = [Matching.warmUp, .off, .on, .off, .on]
    private static let coldFlips = 20

    let number: Int
    private let controller: MangaReaderViewController
    private let rest: @MainActor () async -> Void
    private let limit: Duration
    private let makeMeasurer: @MainActor () -> PageMeasurer
    private let output: @MainActor (String) -> Void
    private let keepScreenOn: @MainActor (Bool) -> Void
    private let clock = PaintClock()
    /// The edition the volume was opened in, and the one it is flipped to.
    private let ownEdition: String
    private let otherEdition: String?
    private let pageCount: Int
    private var isWhole = true
    /// What the reader measures with in this round, or `nil` with matching off.
    private var measurer: PageMeasurer?
    /// The one the app has last given the reader, which goes back to it when the run ends.
    private var appMeasurer: PageMeasurer?

    init(
        controller: MangaReaderViewController,
        rest: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(1500)) },
        limit: Duration = .seconds(10),
        makeMeasurer: @escaping @MainActor () -> PageMeasurer = PaintBench.makeEmptyMeasurer,
        output: @escaping @MainActor (String) -> Void = PaintBench.printLine,
        keepScreenOn: @escaping @MainActor (Bool) -> Void = { UIApplication.shared.isIdleTimerDisabled = $0 }
    ) {
        Self.runsStarted += 1
        number = Self.runsStarted
        self.controller = controller
        self.rest = rest
        self.limit = limit
        self.makeMeasurer = makeMeasurer
        self.output = output
        self.keepScreenOn = keepScreenOn
        let snapshot = controller.currentSnapshot
        ownEdition = snapshot.editionKey
        otherEdition = snapshot.companionEditionKey
        pageCount = snapshot.totalPages
    }

    func run() async {
        // Nobody touches the screen during a run, and one that locks stops the display link.
        Self.runsUnderWay += 1
        keepScreenOn(true)
        defer {
            Self.runsUnderWay -= 1
            keepScreenOn(Self.runsUnderWay > 0)
            giveMeasurerBack()
        }
        output(#"paint start {"run":\#(number),"pages":\#(pageCount)}"#)
        for layout in [PageLayoutMode.single, .compare] {
            do throws(Skipped) {
                try await run(in: layout)
            } catch {
                reportSkipped(layout, because: error.reason)
            }
        }
        output(#"paint \#(isWhole ? "done" : "incomplete") {"run":\#(number)}"#)
    }

    private func run(in layout: PageLayoutMode) async throws(Skipped) {
        guard pageCount >= Self.pagesNeeded else {
            throw Skipped(reason: "the volume has \(pageCount) pages, and the script needs \(Self.pagesNeeded)")
        }
        try checkOpen()
        controller.setLayoutMode(layout)
        // Compare Editions falls back to Single, whose times would pass for its own.
        guard controller.currentSnapshot.layoutMode == layout else {
            throw Skipped(reason: otherEdition == nil ? "there is no other edition" : "the screen is too narrow")
        }
        if layout == .single, otherEdition == nil {
            reportSkipped(layout, because: "there is no other edition to flip to")
        }
        for (index, matching) in Self.rounds.enumerated() {
            try await run(Round(layout: layout, number: index + 1, matching: matching))
        }
        if layout == .single, let otherEdition {
            do throws(Skipped) {
                try await flipCold(to: otherEdition)
            } catch {
                // Single's rounds have all been run by then, so what they timed can be used.
                throw Skipped(reason: "the rest of the cold first flips: \(error.reason)")
            }
        }
    }

    private func run(_ round: Round) async throws(Skipped) {
        try await start(at: Self.firstPage, in: round)
        for _ in 0..<Self.steps {
            await rest()
            if round.layout == .single, let otherEdition {
                try await flipBackAndForth(to: otherEdition, in: round)
                await rest()
            }
            try await turn(as: .pageTurn, in: round)
        }
        for _ in 0..<Self.timesTurningFast {
            await rest()
            for _ in 0..<Self.fastTurns {
                try await turn(as: .fastPageTurning, in: round)
            }
            if round.layout == .single, let otherEdition {
                _ = try await flip(to: otherEdition, as: .flipAfterFastTurning, in: round)
                try await go(in: round, until: isPainted(in: ownEdition)) { controller.switchEdition(to: ownEdition) }
            }
        }
    }

    /// Flips at pages no round has flipped at, each as soon as it is drawn, when nothing has measured it yet.
    private func flipCold(to otherEdition: String) async throws(Skipped) {
        // A flip right after the jump to its page counts as rapid and would not wait for its pair, though the first
        // one in a volume just opened does.
        let rapidPress = controller.rapidPress
        controller.rapidPress = .zero
        defer { controller.rapidPress = rapidPress }
        for (index, page) in coldPages.enumerated() {
            let round = Round(
                layout: .single,
                number: Self.rounds.count + 1,
                matching: index.isMultiple(of: 2) ? .off : .on
            )
            try await start(at: page, in: round)
            _ = try await flip(to: otherEdition, as: .coldFirstFlip, in: round)
        }
    }

    /// Spread over all the pages the rounds do not come to, since the reader also loads the ones around each.
    private var coldPages: [Int] {
        let pages = Array(0..<Self.firstPage) + Array(Self.pagesNeeded..<pageCount)
        let step = pages.count / Self.coldFlips
        return (0..<Self.coldFlips).map { pages[$0 * step + step / 2] }
    }

    /// Goes to `page` in the reader's own edition, with no page decoded and nothing measured.
    private func start(at page: Int, in round: Round) async throws(Skipped) {
        // Without waiting for the page there to be painted: one that cannot be shown would end every part after it.
        let isInOwnEdition = { [controller, ownEdition] in controller.currentSnapshot.editionKey == ownEdition }
        try await go(in: round, until: isInOwnEdition) { controller.switchEdition(to: ownEdition) }
        await controller.activePrefetchCache.clearAll()
        measure(with: round.matching == .off ? nil : makeMeasurer())
        try await go(in: round, until: isPainted(in: ownEdition)) { controller.jumpToPage(page) }
    }

    /// The presses that follow are only what they are called from the right place, so none is made from another.
    private func go(
        in round: Round,
        until isThere: @escaping () -> Bool,
        press: () -> Void
    ) async throws(Skipped) {
        guard try await time(in: round, press: press, isPainted: isThere) != nil else {
            throw Skipped(reason: "the reader could not get to where the next press is made")
        }
    }

    private func measure(with next: PageMeasurer?) {
        // Not read any earlier: until it is diverted, the reader takes whatever the app gives it.
        if controller.divertMeasurer == nil { appMeasurer = controller.pageMeasurer }
        stopMeasuring()
        measurer = next
        controller.pageMeasurer = next
        controller.divertMeasurer = { [weak self] in self?.appMeasurer = $0 }
    }

    private func giveMeasurerBack() {
        // A run that ended before its first round has taken nothing from the reader.
        guard controller.divertMeasurer != nil else { return }
        stopMeasuring()
        controller.pageMeasurer = appMeasurer
    }

    /// A pair still in hand would take time from the presses that follow.
    private func stopMeasuring() {
        measurer?.stop(for: controller)
        controller.divertMeasurer = nil
    }

    /// Stops at a flip that never painted: the next would be to the edition still on screen, and take no time.
    private func flipBackAndForth(to otherEdition: String, in round: Round) async throws(Skipped) {
        let flips: [(String, Action)] = [
            (otherEdition, .firstFlip), (ownEdition, .flipBack), (otherEdition, .repeatFlip), (ownEdition, .flipBack),
        ]
        for (edition, action) in flips {
            guard try await flip(to: edition, as: action, in: round) else {
                // Also ends a flip still under way, which would change the edition during the next press.
                try await go(in: round, until: isPainted(in: ownEdition)) { controller.switchEdition(to: ownEdition) }
                return
            }
        }
    }

    /// Whether the flip painted.
    private func flip(to editionKey: String, as action: Action, in round: Round) async throws(Skipped) -> Bool {
        let isMeasured = controller.hasMeasuredFlip(to: editionKey)
        let paint = try await time(
            in: round,
            press: { controller.switchEdition(to: editionKey) },
            isPainted: isPainted(in: editionKey)
        )
        let isLinedUp = paint != nil && controller.isPageLinedUp
        report(paint, for: action, in: round, ending: #","measured":\#(isMeasured),"linedUp":\#(isLinedUp)"#)
        return paint != nil
    }

    private func turn(as action: Action, in round: Round) async throws(Skipped) {
        let before = controller.currentSnapshot
        let isPainted = isPainted(in: before.editionKey)
        let paint = try await time(
            in: round,
            press: {
                // For each press, since the reader's own setting comes back whenever SwiftUI updates it.
                controller.instantPageTurns = true
                controller.stepForward()
            },
            isPainted: { [controller] in
                controller.currentSnapshot.currentPageIndex != before.currentPageIndex && isPainted()
            }
        )
        report(paint, for: action, in: round)
    }

    /// Whether the reader shows its page, whichever that is by now, in `editionKey`.
    private func isPainted(in editionKey: String) -> () -> Bool {
        { [controller] in
            controller.hasPainted(editionKey: editionKey, page: controller.currentSnapshot.currentPageIndex)
        }
    }

    /// Asks before and after, since the reader can close or change its layout while a press waits for its page. The
    /// wait of a closed one ends at once, or its run would go on beside that of the next volume.
    private func time(
        in round: Round,
        press: () -> Void,
        isPainted: @escaping () -> Bool
    ) async throws(Skipped) -> PaintClock.Paint? {
        try checkStillShown(round.layout)
        let paint = await clock.time(limit: limit, press: press) { [controller] in
            controller.activePrefetchCache.isClosed || isPainted()
        }
        try checkStillShown(round.layout)
        return paint
    }

    /// A view made too narrow during Compare Editions goes on in Single, and its times would count for Compare's.
    private func checkStillShown(_ layout: PageLayoutMode) throws(Skipped) {
        try checkOpen()
        guard controller.currentSnapshot.layoutMode == layout else {
            throw Skipped(reason: "the reader changed to another layout")
        }
    }

    private func checkOpen() throws(Skipped) {
        guard !controller.activePrefetchCache.isClosed else { throw Skipped(reason: "the reader was closed") }
    }

    private func report(_ paint: PaintClock.Paint?, for action: Action, in round: Round, ending: String = "") {
        if paint == nil { isWhole = false }
        let page = controller.currentSnapshot.currentPageIndex
        let ms = paint.map { String(format: "%.1f", $0.milliseconds) } ?? "null"
        let lead = paint.map { String(format: "%.1f", $0.lead) } ?? "null"
        output(
            #"paint {"run":\#(number),"layout":"\#(round.layout.rawValue)","round":\#(round.number),"#
                + #""matching":"\#(round.matching.rawValue)","action":"\#(action.rawValue)","page":\#(page),"#
                + #""ms":\#(ms),"lead":\#(lead)\#(ending)}"#
        )
    }

    private func reportSkipped(_ layout: PageLayoutMode, because reason: String) {
        isWhole = false
        output(#"paint skipped {"run":\#(number),"layout":"\#(layout.rawValue)","reason":"\#(reason)"}"#)
    }

    static func makeEmptyMeasurer() -> PageMeasurer {
        PageMeasurer(cache: PageMatchCache(store: nil))
    }

    /// Written to the descriptor at once. Whoever launched the app reads this through a pipe, where `print` would
    /// hold the lines back until its buffer is full.
    static func printLine(_ line: String) {
        try? FileHandle.standardOutput.write(contentsOf: Data("\(line)\n".utf8))
    }
}
#endif
