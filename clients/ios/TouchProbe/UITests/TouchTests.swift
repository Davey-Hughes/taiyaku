import Network
import notify
import XCTest

/// Sends real touches to the probe app. Every step runs, whatever the steps before it did, and prints the
/// pages it meant to turn and the pages turned; the required steps that went wrong fail the test together
/// at its end.
@MainActor
final class TouchTests: XCTestCase {
    func testHorizontalBook() throws {
        let probe = try ProbeRun(edition: "en")
        let right = probe.at(0.9, 0.5)
        let left = probe.at(0.1, 0.5)

        // A hand's fastest pace, in the page's outer margin, where WebKit finds nothing to magnify.
        probe.paced("12 edge taps 145 ms apart at 0.978", count: 12, gap: 0.145, from: probe.at(0.978, 0.5))
        probe.paced("12 edge taps 145 ms apart at 0.99", count: 12, gap: 0.145, from: probe.at(0.99, 0.5))
        probe.paced("6 still taps 250 ms apart", count: 6, gap: 0.25, from: right)
        probe.paced("6 still taps 350 ms apart", count: 6, gap: 0.35, from: right)
        probe.paced("4 still taps 600 ms apart", count: 4, gap: 0.6, from: right)
        probe.paced("6 taps 250 ms apart sliding 6 points left", count: 6, gap: 0.25, from: right, required: false, slide: CGVector(dx: -6, dy: 1))
        probe.paced("6 taps 250 ms apart sliding 6 points right", count: 6, gap: 0.25, from: right, required: false, slide: CGVector(dx: 6, dy: -1))

        // Each finger comes down as the one before it lifts, so the hold is the pace.
        probe.rapid("8 still taps held 183 ms each", count: 8, hold: 0.183, from: right)
        probe.rapid("8 still taps held 133 ms each", count: 8, hold: 0.133, from: right)
        probe.rapid("8 still taps held 100 ms each", count: 8, hold: 0.1, from: right)
        probe.rapid("6 still taps held 67 ms each", count: 6, hold: 0.067, from: right)
        probe.rapid("8 still taps held 50 ms each", count: 8, hold: 0.05, from: right)
        probe.rapid("6 taps held 67 ms each sliding 5 points left", count: 6, hold: 0.067, from: right) { _ in CGVector(dx: -5, dy: 1) }
        probe.rapid("6 taps held 67 ms each sliding 12 points left", count: 6, hold: 0.067, from: right) { _ in CGVector(dx: -12, dy: 2) }
        probe.rapid("6 taps held 67 ms each sliding 12 points right", count: 6, hold: 0.067, from: right) { _ in CGVector(dx: 12, dy: -2) }
        probe.rapid("6 taps held 50 ms each sliding 25 points left", count: 6, hold: 0.05, from: right) { _ in CGVector(dx: -25, dy: 3) }
        probe.rapid("6 taps held 50 ms each sliding 25 points right", count: 6, hold: 0.05, from: right) { _ in CGVector(dx: 25, dy: -3) }
        probe.rapid("8 taps held 67 ms each sliding by turns", count: 8, hold: 0.067, from: right) { i in
            [CGVector(dx: -3, dy: 1), CGVector(dx: -14, dy: 4), CGVector(dx: 6, dy: -2), CGVector(dx: -20, dy: 6),
             CGVector(dx: 0, dy: 0), CGVector(dx: 10, dy: 8), CGVector(dx: -9, dy: -3), CGVector(dx: -16, dy: 2)][i]
        }

        probe.step("8 taps on the right", expect: 8) { for _ in 0..<8 { right.tap() } }
        probe.step("3 taps on the left", expect: -3) { for _ in 0..<3 { left.tap() } }
        probe.holdsAtTheEdge()
        probe.step("3 swipes forward", expect: 3) {
            for _ in 0..<3 { probe.swipe(from: probe.at(0.8, 0.5), to: probe.at(0.35, 0.5)) }
        }
        probe.step("2 swipes back", expect: -2) {
            for _ in 0..<2 { probe.swipe(from: probe.at(0.2, 0.5), to: probe.at(0.65, 0.5)) }
        }
        probe.step("4 times a swipe forward, then a tap at rest", expect: 8) {
            for _ in 0..<4 {
                probe.swipe(from: probe.at(0.8, 0.5), to: probe.at(0.35, 0.5))
                right.tap()
            }
        }
        probe.tapsThenSwipes("4 times a tap and a swipe begun during its slide", count: 4)
        probe.swipesThenTaps("4 times a swipe forward and a tap straight after its lift", count: 4)
        for (name, slide) in [("sideways", CGVector(dx: -14, dy: 2)), ("the other way", CGVector(dx: 14, dy: -2))] {
            probe.step("6 taps that slide 14 points \(name)", expect: 6) {
                for _ in 0..<6 { probe.swipe(from: right, to: right.withOffset(slide), velocity: XCUIGestureVelocity(120)) }
            }
        }
        // Whether a flick to the right on the right is a tap or a swipe back is the scroll view's to decide.
        for (name, slide, required) in [("left", CGVector(dx: -25, dy: 3), true), ("right", CGVector(dx: 25, dy: -3), false),
                                        ("down", CGVector(dx: 3, dy: 25), true), ("up", CGVector(dx: -3, dy: -25), true)] {
            probe.step("6 taps that flick 25 points \(name)", expect: 6, required: required) {
                for _ in 0..<6 { probe.swipe(from: right, to: right.withOffset(slide), velocity: XCUIGestureVelocity(800)) }
            }
        }
        for (degrees, required) in [(13.0, true), (24.0, true), (37.0, false)] {
            probe.step("2 swipes forward on a slant of \(Int(degrees)) degrees", expect: 2, required: required) {
                let across = probe.width * 0.45
                let slant = CGVector(dx: -across, dy: across * tan(degrees * .pi / 180))
                for _ in 0..<2 { probe.swipe(from: probe.at(0.8, 0.35), to: probe.at(0.8, 0.35).withOffset(slant)) }
            }
        }
        probe.step("4 taps on the right after all that", expect: 4, required: false) { for _ in 0..<4 { right.tap() } }
        probe.resizesThenASwipe()
        probe.resizeUnderAFinger()
        probe.turnUnderAFinger()
        probe.selectionToTheEdge()
        probe.keys()
        probe.pastTheEnds()
        probe.doubleTapOnAWord()
        try probe.finish()
    }

    /// A vertical book's next page is on the left: a tap there and a swipe to the right go forward.
    func testVerticalBook() throws {
        let probe = try ProbeRun(edition: "ja")
        let right = probe.at(0.9, 0.5)
        let left = probe.at(0.1, 0.5)

        probe.paced("6 still taps 350 ms apart on the left", count: 6, gap: 0.35, from: left)
        probe.step("3 taps on the right", expect: -3) { for _ in 0..<3 { right.tap() } }
        probe.step("3 swipes forward", expect: 3) {
            for _ in 0..<3 { probe.swipe(from: probe.at(0.2, 0.5), to: probe.at(0.65, 0.5)) }
        }
        probe.step("2 swipes back", expect: -2) {
            for _ in 0..<2 { probe.swipe(from: probe.at(0.8, 0.5), to: probe.at(0.35, 0.5)) }
        }
        probe.resizesThenASwipe()
        probe.resizeUnderAFinger()
        probe.turnUnderAFinger()
        probe.pastTheEnds()
        probe.doubleTapOnAWord()
        try probe.finish()
    }

    /// Two editions side by side, where the menu over selected text has an item of the reader's own. The English one is
    /// the companion, because its lines then begin between the two tap zones.
    func testComparedBook() throws {
        let probe = try ProbeRun(edition: "ja", comparedWith: "en", blocks: 300)
        let right = probe.at(0.9, 0.5)
        probe.highlightMatch()
        probe.tapsInTheMode()
        // The steps after this one tap words at the edge for another page.
        probe.endTheMode()
        probe.step("8 taps on the right", expect: 8) { for _ in 0..<8 { right.tap() } }
        probe.paced("6 still taps 250 ms apart", count: 6, gap: 0.25, from: right)
        probe.tapWhileAPairIsLit()
        probe.tapsWithAWordSelected()
        probe.holdsAtTheEdge()
        try probe.finish()
    }

    /// A book of one page has both its ends on it, and content no wider than the view.
    func testBookOfOnePage() throws {
        let probe = try ProbeRun(edition: "en", blocks: 1)
        for ask in [Ask.next, .previous] {
            probe.pastAnEnd(ask, of: "the only page")
            // At its lift the scroll view may not have moved yet, and the reader asks only from past the end.
            probe.flickPastAnEnd("6 flicks of 60 points past the only page for the \(ask.rawValue) volume", ask, points: 60, count: 6, required: false)
        }
        try probe.finish()
    }

    /// A book is to load nothing from the network, and a held link is not a followed one. The links lead to a server in
    /// the test, which counts what comes.
    func testHeldLinks() throws {
        let server = try CountingServer()
        defer { server.stop() }
        let probe = try ProbeRun(edition: "en", blocks: 4, links: server.address)
        probe.holds(server)
        try probe.finish()
    }
}

/// A web server on this machine that writes down the first line of each request.
private final class CountingServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "dev.taiyaku.probe.server")
    private var lines: [String] = []

    /// The address, without a slash at its end.
    private(set) var address = ""

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { [weak self] in self?.answer($0) }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, let port = listener.port else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "the test's web server did not start"])
        }
        address = "http://127.0.0.1:\(port.rawValue)"
    }

    /// The requests that came so far.
    var requests: [String] { queue.sync { lines } }

    func stop() { listener.cancel() }

    private func answer(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, _ in
            // A connection counts without a request, too: the book is not to make one.
            self?.lines.append(data.flatMap { String(decoding: $0, as: UTF8.self).components(separatedBy: "\r\n").first } ?? "a connection")
            let page = "<!doctype html><title>Page</title><p>A page of the web"
            let answer = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(page.utf8.count)\r\nConnection: close\r\n\r\n\(page)"
            connection.send(content: Data(answer.utf8), completion: .contentProcessed { _ in connection.cancel() })
        }
    }
}

/// A volume that the reader can ask for at an end of the book.
private enum Ask: String {
    case next, previous
}

/// One launch of the probe app over one edition of its book, and what the steps on it found.
@MainActor
private final class ProbeRun {
    let app = XCUIApplication()
    /// The app's record of the run is `probe-<record>.txt`.
    private let record: String
    /// A vertical book's next page is on the left.
    private let isVertical: Bool
    private let transition: String
    private let state: XCUIElement
    /// Parts of step names to run, from `PROBE_ONLY`; empty for every step.
    private let only: [String]
    /// Whether the printed steps are left out, from `PROBE_REQUIRED`.
    private let requiredOnly: Bool
    private var stepsRun = 0
    /// Steps that were picked and could not be sent with this transition, each with the reason.
    private var leftOut: [String] = []
    private var failures: [String] = []

    /// How long a tap's finger is down.
    private static let tapHold = 0.067
    /// How far a gap between two taps may be from the one a step is named for, as a share of it.
    private static let paceMargin = 0.15

    /// `companion` is the edition to compare the book with. `blocks` makes a short book; without it the book has a
    /// few hundred pages. With `links`, an address, the book is the one of links to it.
    init(edition: String, comparedWith companion: String? = nil, blocks: Int? = nil, links: String? = nil) throws {
        let environment = ProcessInfo.processInfo.environment
        record = [edition, companion, blocks.map(String.init)].compactMap { $0 }.joined(separator: "-")
        // Two editions side by side are both set horizontally.
        isVertical = edition == "ja" && companion == nil
        let asked = environment["PROBE_TRANSITION"] ?? "slide"
        // The app stops at one it does not know, too: sliding instead would leave a step out unseen.
        transition = try XCTUnwrap(["slide", "fade", "instant"].first { $0 == asked }, "PROBE_TRANSITION is \(asked), not slide, fade or instant")
        only = (environment["PROBE_ONLY"] ?? "").split(separator: ",").map(String.init)
        requiredOnly = environment["PROBE_REQUIRED"] == "1"
        state = app.staticTexts["probe-state"]
        // Synthesized touches are sent as points of an upright screen.
        XCUIDevice.shared.orientation = .portrait
        app.launchEnvironment = ["PROBE_EDITION": edition, "PROBE_TRANSITION": transition, "PROBE_RECORD": record]
        if let companion { app.launchEnvironment["PROBE_COMPARE"] = companion }
        if let blocks { app.launchEnvironment["PROBE_BLOCKS"] = String(blocks) }
        if let links { app.launchEnvironment["PROBE_LINKS"] = links }
        app.launch()
        _ = try XCTUnwrap(state.waitForExistence(timeout: 120) ? state : nil, "the probe app did not open its book")
    }

    func at(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
        app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y))
    }

    var width: CGFloat { app.windows.firstMatch.frame.width }

    private func isPicked(_ name: String, required: Bool) -> Bool {
        (required || !requiredOnly) && (only.isEmpty || only.contains { name.contains($0) })
    }

    /// What a step sent, read from the app's record: a note for its line, and what made it another step than
    /// the one its name tells.
    typealias Sent = (note: String, fault: String?)

    /// Runs one step. Once `settle` seconds have passed, the reader has to have turned `expect` pages, the
    /// scroll view to stand at the page the reader reports, in that page's place, and nothing to be left
    /// over the page or holding it aside. It has to ask for another volume, by a swipe, as often as `asks`
    /// says, and otherwise not at all. Without `expect` the step changes the window's width, and with it what a
    /// page holds: the book has to stay at the page it was laid out at. Its line also says where the book stood
    /// in `since`, or else before the step, and a place lost there is not a failure. `sent` looks at the fingers
    /// that came down during the step. The answer is the app's state after the step, nil when it was not run.
    @discardableResult
    func step(_ name: String, expect: Int?, required: Bool = true, settle: TimeInterval = 1.5, asks: (volume: Ask, times: Int)? = nil,
              since start: State? = nil, sent: ([Down]) -> Sent = { _ in ("", nil) }, _ touches: () throws -> Void) -> State? {
        guard isPicked(name, required: required) else { return nil }
        stepsRun += 1
        Thread.sleep(forTimeInterval: 1.2)
        func stateNow() -> State { (expect == nil ? look() : nil) ?? read() }
        let before = stateNow()
        do {
            try touches()
        } catch {
            // Touches that cannot be sent fail the test in a printed step too: that is not the reader's doing.
            failures.append("\(name): not sent, \(error.localizedDescription)")
            print("STEP \(name): NOT SENT, \(error.localizedDescription)")
            // Pages that the touches before the error turned are not the next step's.
            Thread.sleep(forTimeInterval: settle)
            return nil
        }
        Thread.sleep(forTimeInterval: settle)
        let after = stateNow()
        func value(_ key: String) -> Double { after[key]?.first ?? .nan }
        func change(_ key: String) -> Double { value(key) - (before[key]?.first ?? .nan) }
        let page = value("page"), off = value("off"), slid = value("slid"), covers = value("covers")
        let next = change("next"), previous = change("previous"), otherwise = change("otherAsks")
        func asked(for volume: Ask) -> Double { asks.map { $0.volume == volume ? Double($0.times) : 0 } ?? 0 }
        let isRight = (expect.map { change("page") == Double($0) } ?? (page == value("laidOutAt"))) && value("onScreen") == page
            && abs(off) <= 0.5 && abs(slid) <= 0.5 && covers == 0
            && next == asked(for: .next) && previous == asked(for: .previous) && otherwise == 0
        let downs = Down.latest(change("downs"), in: after)
        let (sentNote, sentFault) = sent(downs)
        var fault = sentFault
        if expect == nil, change("layouts") != 1 {
            fault = String(format: "the book was laid out %.0f times for a new width, not once", change("layouts"))
        }
        var notes = sentNote.isEmpty ? [] : [sentNote]
        if asks != nil || next != 0 || previous != 0 || otherwise != 0 {
            notes.append(String(format: "asked for the next volume %.0f times, for the previous %.0f, not by a swipe %.0f; let go %.0f points past the end at %.2f points a millisecond",
                                next, previous, otherwise, abs(value("pastEnd")), value("letGoAt")))
        }
        if change("keys") != 0 { notes.append(String(format: "%.0f keys arrived", change("keys"))) }
        if change("strays") != 0 {
            notes.append(String(format: "the scroll view left a page's place %.0f times with no finger moving it", change("strays")))
        }
        let turned = expect.map { String(format: "expected %d, got %.0f", $0, change("page")) }
            ?? String(format: "expected to stay at page %.0f, where the book was laid out in %.0f ms; %@",
                      value("laidOutAt"), value("layoutTime"), Self.place(after, was: start ?? before))
        let found = String(format: "%@; reader at page %.0f, scroll view at page %.0f; %.2f points off a page's place, %.2f slid aside, %.0f covers; %d fingers down, %.0f touches arrived, %.0f double taps%@; lines %.0f to %.0f of probe-%@.txt",
                           turned, page, value("onScreen"), off, slid, covers, downs.count, change("touches"),
                           change("doubleTaps"), notes.map { "; " + $0 }.joined(), (before["lines"]?.first ?? .nan) + 1, value("lines"), record)
        let verdict = fault.map { "  <-- NOT SENT AS NAMED: \($0)" } ?? (isRight ? "" : required ? "  <-- FAILS" : "  <-- DIFFERS, not required")
        print("STEP \(name): \(found)\(verdict)")
        if let fault {
            failures.append("\(name): not sent as named, \(fault); \(found)")
        } else if required, !isRight {
            failures.append("\(name): \(found)")
        }
        return after
    }

    /// Taps at a hand's pace: one event, with `gap` seconds from one finger's coming down to the next one's.
    /// The step is not the one it is named for when a gap comes out clearly longer or shorter than that.
    func paced(_ name: String, count: Int, gap: Double, from start: XCUICoordinate, required: Bool = true, slide: CGVector = .zero) {
        step("paced \(name)", expect: count, required: required, settle: 4, sent: { downs in
            guard downs.count == count else { return ("", "\(downs.count) of \(count) taps came down") }
            let asked = gap * 1000
            let wrong = Self.gaps(downs).first { abs($0 - asked) > asked * Self.paceMargin }
            return (Self.pace(downs), wrong.map { String(format: "a gap of %.0f ms, not %.0f", $0, asked) })
        }) {
            let tap = touch(from: start.screenPoint, by: slide, hold: Self.tapHold)
            let taps = (0..<count).flatMap { _ in [tap, pause(gap - Self.tapHold)] }
            try ProbeTouch.send(taps.dropLast())
        }
    }

    /// Taps with no time between them, as no hand taps. The player loses some of those that slide, so these
    /// steps are printed and never required.
    func rapid(_ name: String, count: Int, hold: Double, from start: XCUICoordinate, slide: (Int) -> CGVector = { _ in .zero }) {
        step("rapid \(name)", expect: count, required: false, settle: 4, sent: { (Self.pace($0), nil) }) {
            let point = start.screenPoint
            try ProbeTouch.send((0..<count).map { touch(from: point, by: slide($0), hold: hold) })
        }
    }

    /// Taps for the next page, each with a swipe forward that begins while the tap's slide is running. Other
    /// transitions have no slide for a swipe to begin in, and with Reduce Motion the reader uses none.
    func tapsThenSwipes(_ name: String, count: Int) {
        guard isPicked(name, required: true) else { return }
        let noSlide = transition != "slide" ? "with PROBE_TRANSITION=\(transition)" : read()["reduceMotion"] == [1] ? "under Reduce Motion" : nil
        if let noSlide {
            leftOut.append("\(name): left out, pages do not slide \(noSlide)")
            print("STEP \(leftOut.last!)")
            return
        }
        // The first turn by a tap after a launch begins its slide a tenth of a second later than the others
        // do. With this one behind it, every swipe of the step comes down at about the same moment of its
        // slide. It is sent also when steps ran before: they may have been swipes, with no tap among them.
        at(0.9, 0.5).tap()
        step(name, expect: 2 * count, sent: { downs in
            guard downs.count == 2 * count else { return ("", "\(downs.count) of \(2 * count) fingers came down") }
            let swipes = stride(from: 1, to: downs.count, by: 2).map { downs[$0] }
            let note = "swipes begun \(Self.list(swipes.map(\.intoSlide))) ms into the slides, \(Self.list(swipes.map(\.sinceLift))) ms after the taps lifted"
            return (note, swipes.allSatisfy { $0.intoSlide >= 0 } ? nil : "a swipe began when no slide was running")
        }) {
            let tap = touch(from: at(0.9, 0.5).screenPoint, by: .zero, hold: Self.tapHold)
            let swipe = quickSwipe()
            // The slide begins about a tenth of a second after the lift and lasts two tenths.
            for _ in 0..<count { try sendAndRest([tap, pause(0.25), swipe]) }
        }
    }

    /// Swipes forward, each with a tap for the next page a tenth of a second after the finger lifts. The page
    /// is still in flight then, and a touch may only stop it, so the step is printed and never required.
    func swipesThenTaps(_ name: String, count: Int) {
        step(name, expect: 2 * count, required: false, sent: { downs in
            let taps = stride(from: 1, to: downs.count, by: 2).map { downs[$0] }
            return ("taps \(Self.list(taps.map(\.sinceLift))) ms after the lifts", nil)
        }) {
            let tap = touch(from: at(0.9, 0.5).screenPoint, by: .zero, hold: Self.tapHold)
            let swipe = quickSwipe()
            for _ in 0..<count { try sendAndRest([swipe, pause(0.1), tap]) }
        }
    }

    private func quickSwipe() -> ProbeTouch {
        touch(from: at(0.8, 0.5).screenPoint, by: CGVector(dx: -width * 0.45, dy: 0), hold: 0.25)
    }

    private func sendAndRest(_ touches: [ProbeTouch]) throws {
        try ProbeTouch.send(touches)
        Thread.sleep(forTimeInterval: 1.2)
    }

    private static func gaps(_ downs: [Down]) -> [Double] { zip(downs.dropFirst(), downs).map { $0.made - $1.made } }

    private static func pace(_ downs: [Down]) -> String {
        let gaps = gaps(downs)
        guard let longest = gaps.max() else { return "" }
        return String(format: "a tap every %.0f ms, the longest gap %.0f", gaps.reduce(0, +) / Double(gaps.count), longest)
    }

    /// Times for a step's line, with a dash for one that does not exist.
    private static func list(_ times: [Double]) -> String {
        times.map { $0 < 0 ? "-" : String(format: "%.0f", $0) }.joined(separator: ", ")
    }

    // MARK: - The ends of the book

    /// At the first page and at the last one.
    func pastTheEnds() {
        var wentToAnEnd = false
        for (place, ask) in [("first", Ask.previous), ("last", .next)] {
            let page = "the \(place) page"
            guard endSteps(ask, page).contains(where: { isPicked($0, required: true) }) else { continue }
            wentToAnEnd = true
            tell("\(place)-page")
            guard wait({ state in
                state["page"]?.first == (ask == .previous ? 0 : (state["pages"]?.first ?? .nan) - 1) && self.isSettled(state)
            }) != nil else {
                failures.append("the book did not get to \(page)")
                continue
            }
            pastAnEnd(ask, of: page)
        }
        if wentToAnEnd {
            tell("opening-page")
            _ = wait(isSettled)
        }
    }

    private func endSteps(_ ask: Ask, _ page: String) -> [String] {
        ["a pull past \(page) for the \(ask.rawValue) volume", "a flick past \(page) for the \(ask.rawValue) volume"]
    }

    /// A slow pull, which can ask by its length alone, and a flick too short to, which can ask by its speed alone.
    func pastAnEnd(_ ask: Ask, of page: String) {
        let steps = endSteps(ask, page)
        let (start, way) = pull(for: ask)
        step(steps[0], expect: 0, asks: (ask, 1)) {
            start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: way * width * 0.45, dy: 0)),
                        withVelocity: .slow, thenHoldForDuration: 0.5)
        }
        flickPastAnEnd(steps[1], ask, points: 120, count: 1)
    }

    func flickPastAnEnd(_ name: String, _ ask: Ask, points: CGFloat, count: Int, required: Bool = true) {
        let (start, way) = pull(for: ask)
        step(name, expect: 0, required: required, asks: (ask, count)) {
            for _ in 0..<count {
                swipe(from: start, to: start.withOffset(CGVector(dx: way * points, dy: 0)), velocity: XCUIGestureVelocity(1200))
            }
        }
    }

    /// Where a finger that asks for a volume comes down, and which way it moves: the scroll view's offset goes the other.
    private func pull(for ask: Ask) -> (start: XCUICoordinate, way: CGFloat) {
        let way: CGFloat = (ask == .next) == isVertical ? 1 : -1
        return (at(0.5 - way * 0.2, 0.5), way)
    }

    // MARK: - The window's width

    private static let narrower360 = "narrower-by-360", narrower200 = "narrower-by-200", fullWidth = "full-width"

    /// Four changes of the window's width with no swipe among them, after which UIKit can count the next
    /// swipe's page from where the scroll view stood before the last one. Each time the window is as wide as
    /// before, the book has to be back at its page.
    func resizesThenASwipe() {
        let name = "a swipe forward after four changes of the window's width"
        guard isPicked(name, required: true),
              let first = narrowAndWiden(Self.narrower360, for: name),
              let last = narrowAndWiden(Self.narrower200, for: name)
        else { return }
        step(name, expect: 1, sent: { _ in ("the changes left the book at " + Self.place(last.after, was: first.before), nil) }) {
            swipeForward()
        }
    }

    /// Gives the window the width `narrower` and then its own again. The step `name` fails when the book is not at
    /// the page it was at before.
    private func narrowAndWiden(_ narrower: String, for name: String) -> (before: State, after: State)? {
        guard let changes = resize([narrower, Self.fullWidth], for: name) else { return nil }
        let isBack = changes.after["page"] == changes.before["page"]
        let found = "\(narrower) and back: " + Self.place(changes.after, was: changes.before)
        print("RESIZE \(found)\(isBack ? "" : "  <-- FAILS")")
        if !isBack { failures.append("\(name): \(found)") }
        return changes
    }

    /// The same, with a finger holding the page between two pages from before the last change until the book
    /// is laid out for it. The reader does not move a page that a finger holds.
    func resizeUnderAFinger() {
        let held = "a finger holds the page through a change of the window's width"
        guard isPicked(held, required: false) else { return }
        guard let changes = resize([Self.narrower360, Self.fullWidth, Self.narrower200], for: held) else { return }
        step(held, expect: nil, required: false, since: changes.before) {
            holdBetweenTwoPages { self.tell(Self.fullWidth) }
        }
        step(held + ", then a swipe forward", expect: 1, required: false) { swipeForward() }
    }

    /// Turns the device while a finger holds the page between two pages.
    func turnUnderAFinger() {
        let name = "the device turned while a finger holds the page"
        guard isPicked(name, required: true) else { return }
        let turned = step(name, expect: nil) {
            holdBetweenTwoPages { XCUIDevice.shared.orientation = .landscapeLeft }
        }
        XCUIDevice.shared.orientation = .portrait
        if let turned { _ = awaitLayout("upright", from: turned, for: name) }
    }

    /// Rests a finger with the page drawn aside, does `action` meanwhile, and lifts the finger well after any
    /// layout that comes of it. The main queue runs while the finger is held, and XCUIAutomation turns the
    /// device from there alone.
    private func holdBetweenTwoPages(_ action: @escaping @MainActor () -> Void) {
        var token: Int32 = 0
        notify_register_dispatch("dev.taiyaku.probe.finger-down", &token, .main) { _ in
            // The finger has come to rest by then.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { MainActor.assumeIsolated(action) }
        }
        defer { notify_cancel(token) }
        let way: CGFloat = isVertical ? 1 : -1
        let start = at(0.5 - way * 0.2, 0.5)
        start.press(forDuration: 0.02, thenDragTo: start.withOffset(CGVector(dx: way * width * 0.3, dy: 0)),
                    withVelocity: .slow, thenHoldForDuration: 10)
    }

    /// Gives the window each width in turn and waits until the book is laid out for it: the app's state before
    /// the first and after the last, nil when the book was not laid out for one of them.
    private func resize(_ changes: [String], for name: String) -> (before: State, after: State)? {
        let before = look() ?? read()
        var after = before
        for change in changes {
            tell(change)
            guard let state = awaitLayout(change, from: after, for: name) else { return nil }
            after = state
        }
        return (before, after)
    }

    /// The app's state once the book is laid out for another width than it was in `before`. Without that the step
    /// `name` fails: the changes are what it is about.
    private func awaitLayout(_ change: String, from before: State, for name: String) -> State? {
        // On a quiet Mac the layout is over by then, and a look adds nothing to the web page's work during it.
        Thread.sleep(forTimeInterval: 1)
        // A book whose window was not resized is settled too, but it has as many pages as before.
        guard let laidOut = wait({ isSettled($0) && $0["pages"] != before["pages"] }) else {
            let state = read()
            let found = String(format: "not laid out for another width after %@: %.0f pages, was %.0f; %@", change,
                               state["pages"]?.first ?? .nan, before["pages"]?.first ?? .nan,
                               state["resizing"] == [0] ? "no layout is under way" : "a layout did not end")
            print("STEP \(name): \(found)  <-- FAILS")
            failures.append("\(name): \(found)")
            return nil
        }
        // The book is laid out, whether or not the web page can say what stands first on the screen.
        let state = look() ?? laidOut
        print(String(format: "RESIZE %@: laid out in %.0f ms; %@", change, state["layoutTime"]?.first ?? .nan, Self.place(state, was: before)))
        return state
    }

    /// Where the book stands, and where it stood in `before`. The reader's block alone would hide a page lost: it
    /// is the one the reader remembers, and a layout leaves it as it is.
    private static func place(_ state: State, was before: State) -> String {
        func value(_ key: String, in state: State) -> Double { state[key]?.first ?? .nan }
        /// A dash when the web page has not named the block at the page the book is at.
        func firstBlock(in state: State) -> String {
            guard state["lookedAt"] == state["page"], let block = state["firstBlock"]?.first else { return "-" }
            return String(format: "%.0f", block)
        }
        return String(format: "page %.0f of %.0f, was %.0f of %.0f; first block on the screen %@, was %@; block the reader remembers %.0f, was %.0f",
                      value("page", in: state), value("pages", in: state), value("page", in: before), value("pages", in: before),
                      firstBlock(in: state), firstBlock(in: before), value("block", in: state), value("block", in: before))
    }

    /// Whether the book is laid out for the window's width, and the scroll view stands at the reader's page.
    private func isSettled(_ state: State) -> Bool {
        state["resizing"] == [0] && abs(state["off"]?.first ?? .nan) <= 0.5 && state["page"] == state["onScreen"]
    }

    // MARK: - What else scrolls a web page

    /// WebKit scrolls towards the edge that a selection is dragged to.
    func selectionToTheEdge() {
        let name = "a selection dragged to the page's edge"
        guard isPicked(name, required: false) else { return }
        step(name, expect: 0, required: false) {
            at(0.32, 0.5).press(forDuration: 1.2, thenDragTo: at(0.995, 0.6), withVelocity: .slow, thenHoldForDuration: 4)
            print("STEP \(name): Copy \(app.menuItems["Copy"].waitForExistence(timeout: 2) ? "appears" : "does not appear")")
        }
        // A selection would take the next step's first tap.
        at(0.5, 0.95).tap()
    }

    /// Holds a word and chooses the reader's own item in the menu that opens: a word between the two tap zones, and
    /// one that begins both a sentence and a line, where WebKit starts the selection in the sentence before. On a
    /// screen of 1032 by 1376 points the second point is on such a word, "nothing"; on one of another size it can be
    /// on another word or on none.
    func highlightMatch() {
        let steps = [("hold a word, then Highlight match", at(0.6, 0.5)),
                     ("hold a word that begins a sentence and a line, then Highlight match", at(0.545, 0.886))]
        guard steps.contains(where: { isPicked($0.0, required: true) }) else { return }
        // The first hold after the simulator starts can select its word and open no menu, so it is not a step's.
        at(0.6, 0.5).press(forDuration: 0.8)
        print("HOLD the first hold opens \(app.menuItems["Copy"].waitForExistence(timeout: 2) ? "a" : "no") menu")
        for (name, word) in steps {
            // Between the tap zones and below the text, a tap drops the selection.
            at(0.5, 0.95).tap()
            endTheMode()
            highlightMatch(name, holding: word)
        }
    }

    /// Ends the highlight match mode, if it is on, and with it the light. With the mode off the light of a landing stays,
    /// so only the mode is waited for.
    func endTheMode() {
        tell("end-mode")
        if wait({ $0["mode"] == [0] }) == nil {
            failures.append("the highlight match mode did not end")
        }
    }

    /// The item has to stand beside Copy: one behind the menu's arrow would not be found.
    private func highlightMatch(_ name: String, holding word: XCUICoordinate) {
        guard isPicked(name, required: true) else { return }
        let wasLit = wait({ $0["lit"] == [0] }) == nil
        var hasCopy = false, hasHighlight = false
        let after = step(name, expect: 0) {
            word.press(forDuration: 0.8)
            let highlight = app.menuItems["Highlight match"]
            hasCopy = app.menuItems["Copy"].waitForExistence(timeout: 2)
            hasHighlight = highlight.waitForExistence(timeout: 2)
            let items = app.menuItems.allElementsBoundByIndex.map { "\($0.label)\($0.isHittable ? "" : " (out of reach)")" }
            print("STEP \(name): the menu shows \(items.joined(separator: ", "))")
            hasHighlight = hasHighlight && highlight.isHittable
            if hasHighlight { highlight.tap() }
        }
        guard let after else { return }
        let isLit = after["lit"] == [1], isOn = after["mode"] == [1]
        guard !(hasCopy && hasHighlight && isLit && isOn && !wasLit) else { return }
        let found = "Copy \(hasCopy ? "appears" : "does not appear"), Highlight match \(hasHighlight ? "appears" : "does not appear"), a sentence \(wasLit ? "was lit before the step" : isLit ? "is lit" : "is not lit"), the mode is \(isOn ? "on" : "off")"
        print("STEP \(name): \(found)  <-- FAILS")
        failures.append("\(name): \(found)")
    }

    /// Taps for the next page on the page that the book opens at, in the mode that Highlight match starts: on a
    /// sentence, on a screen of 1032 by 1376 points, and in the outer margin. Neither turns a page there, and the
    /// swipe after them does.
    func tapsInTheMode() {
        let steps: [(String, () -> Void, pages: Int, lit: Double)] = [
            ("a tap on a sentence at the page's edge in the mode", { self.at(0.9, 0.546).tap() }, pages: 0, lit: 1.0),
            ("a tap in the margin at the page's edge in the mode", { self.at(0.99, 0.5).tap() }, pages: 0, lit: 1.0),
            ("a swipe forward in the mode", { self.swipeForward() }, pages: 1, lit: 1.0),
        ]
        guard steps.contains(where: { isPicked($0.0, required: true) }) else { return }
        let highlight = app.menuItems["Highlight match"]
        holdAWordOnTheOpeningPage()
        // Without the steps before these, this can be the simulator's first hold, which opens no menu.
        if !highlight.waitForExistence(timeout: 2) { holdAWordOnTheOpeningPage() }
        if highlight.waitForExistence(timeout: 2) { highlight.tap() }
        let isReady = wait({ $0["lit"] == [1] }) != nil
        for (name, send, pages, lit) in steps where isPicked(name, required: true) {
            guard isReady else {
                print("STEP \(name): NOT SENT, no pair was lit")
                failures.append("\(name): not sent, no pair was lit")
                continue
            }
            guard let after = step(name, expect: pages, { send() }), after["lit"] != [lit] || after["mode"] != [1] else { continue }
            let found = "a sentence \(after["lit"] == [1] ? "is" : "is not") lit, the mode is \(after["mode"] == [1] ? "on" : "off")"
            print("STEP \(name): \(found)  <-- FAILS")
            failures.append("\(name): \(found)")
        }
    }

    /// A tap for the next page on the page that the book opens at, with a pair lit there and the mode off.
    func tapWhileAPairIsLit() {
        let name = "a tap on the right while a pair is lit"
        guard isPicked(name, required: true) else { return }
        tell("lit-landing")
        _ = wait(isSettled)
        guard wait({ $0["lit"] == [1] && $0["mode"] == [0] }) != nil else {
            print("STEP \(name): NOT SENT, no pair was lit")
            failures.append("\(name): not sent, no pair was lit")
            return
        }
        guard let after = step(name, expect: 1, { at(0.9, 0.5).tap() }), after["lit"] != [0] else { return }
        print("STEP \(name): a sentence is still lit  <-- FAILS")
        failures.append("\(name): a sentence is still lit")
    }

    /// Two taps for the next page on the page that the book opens at, the first with a word selected there.
    func tapsWithAWordSelected() {
        let name = "a tap on the right while a word is selected", next = "a tap on the right after that"
        // The second step begins where the first one leaves the reader, so it is not run alone.
        guard isPicked(name, required: true) else { return }
        holdAWordOnTheOpeningPage()
        guard app.menuItems["Copy"].waitForExistence(timeout: 2) else {
            print("STEP \(name): NOT SENT, no word was selected")
            failures.append("\(name): not sent, no word was selected")
            return
        }
        // On a sentence, on a screen of 1032 by 1376 points.
        let right = at(0.9, 0.546)
        for (name, pages) in [(name, 0), (next, 1)] {
            step(name, expect: pages, sent: { ("", $0.count == 1 ? nil : "\($0.count) taps came down") }) { right.tap() }
        }
    }

    /// Between the two tap zones, and far enough above the next tap for the menu not to be in its way. On a screen of
    /// 1032 by 1376 points the point is on a word, "crowded"; on one of another size it can be between two lines.
    private func holdAWordOnTheOpeningPage() {
        tell("opening-page")
        _ = wait(isSettled)
        // Drops a selection.
        at(0.5, 0.95).tap()
        at(0.63, 0.259).press(forDuration: 0.8)
    }

    /// Holds words in the part of the page where a tap turns back. On the page that both books open at, on a screen of
    /// 1032 by 1376 points, every point is on a line of text. Between two lines the holds would pass with a reader that
    /// asks about a selection in the margin alone.
    func holdsAtTheEdge() {
        let name = "4 holds of 0.8 s at the page's edge"
        guard isPicked(name, required: true) else { return }
        tell("opening-page")
        _ = wait(isSettled)
        step(name, expect: 0) {
            for height in [0.322, 0.361, 0.62, 0.802] {
                at(0.055, height).press(forDuration: 0.8)
                // Drops the selection where a tap turns no page.
                at(0.5, 0.95).tap()
            }
        }
    }

    /// On the page that both books open at, and between the two tap zones, where a tap turns no page. On a screen of
    /// 1032 by 1376 points the point is on a word there, "crowded" in English and "の" in Japanese; on one of
    /// another size it can fall between two lines. Last in its test, because a selection left on the page would take
    /// the next step's first tap.
    func doubleTapOnAWord() {
        let name = "double tap on a word"
        guard isPicked(name, required: false) else { return }
        tell("opening-page")
        _ = wait(isSettled)
        step(name, expect: 0, required: false) {
            at(0.32, 0.508).doubleTap()
            print("STEP \(name): Copy \(app.menuItems["Copy"].waitForExistence(timeout: 2) ? "appears" : "does not appear")")
        }
    }

    /// Holds a picture and links in the book of links. Each has to open its menu, a picture's with the item that saves
    /// it, and nothing may ask `server` for a page. A tap on a link, and the first item of its menu, have to hand it on once and turn no page.
    func holds(_ server: CountingServer) {
        let menus: [(name: String, held: XCUIElement, item: String)] = [
            ("a held picture that is no link", app.images["A picture that is no link"], "Save to Photos"),
            ("held words that lead to the web", app.links["Words that lead to the web"], "Copy Link"),
            ("a held picture that leads to the web", app.images["A picture that leads to the web"], "Save to Photos"),
            ("a held picture that leads into the book", app.images["A picture that leads into the book"], "Save to Photos"),
        ]
        for (name, held, item) in menus where isPicked(name, required: true) {
            guard held.waitForExistence(timeout: 5) else {
                failures.append("\(name): not sent, it is not on the page")
                continue
            }
            var titles: [String] = []
            let before = server.requests.count
            step(name, expect: 0) {
                // The first hold after the simulator started can open no menu.
                for _ in 0..<2 where titles.isEmpty {
                    try hold(held)
                    // A preview loads its page while the menu is open.
                    Thread.sleep(forTimeInterval: 3)
                    titles = app.collectionViews.buttons.allElementsBoundByIndex.map(\.label)
                }
                let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
                shot.name = name
                shot.lifetime = .keepAlways
                XCTContext.runActivity(named: name) { $0.add(shot) }
                try ProbeTouch.send([touch(from: at(0.5, 0.97).screenPoint, by: .zero, hold: Self.tapHold)])
            }
            let asked = server.requests.dropFirst(before)
            print("STEP \(name): menu \(titles), \(asked.count) requests \(asked)")
            if !titles.contains(item) { failures.append("\(name): the menu has no \(item), only \(titles)") }
            if !asked.isEmpty { failures.append("\(name): the web was asked for \(asked.joined(separator: ", "))") }
        }
        let words = app.links["Words that lead to the web"]
        let ways: [(name: String, send: () throws -> Void)] = [
            ("a tap on words that lead to the web", { words.tap() }),
            ("the item that opens held words that lead to the web", {
                try self.hold(words)
                // WebKit names it "Open Link" in a menu that it makes alone.
                let open = self.app.collectionViews.buttons["Open"]
                guard open.waitForExistence(timeout: 5) else { return }
                // The menu is still growing when its items can be found.
                Thread.sleep(forTimeInterval: 1)
                try ProbeTouch.send([self.touch(from: Self.middle(of: open), by: .zero, hold: Self.tapHold)])
            }),
        ]
        for (name, send) in ways where isPicked(name, required: true) {
            let before = (opened: read()["opened"]?.first ?? .nan, requests: server.requests.count)
            guard let after = step(name, expect: 0, { try send() }) else { continue }
            let opened = (after["opened"]?.first ?? .nan) - before.opened
            let asked = server.requests.dropFirst(before.requests)
            print("STEP \(name): handed on \(opened) times, \(asked.count) requests \(asked)")
            if opened != 1 { failures.append("\(name): handed on \(opened) times, not once") }
            if !asked.isEmpty { failures.append("\(name): the web was asked for \(asked.joined(separator: ", "))") }
        }
    }

    /// XCUIAutomation's own press waits a minute for the app to be idle, which it is not while a menu is open.
    private func hold(_ element: XCUIElement) throws {
        try ProbeTouch.send([touch(from: Self.middle(of: element), by: .zero, hold: 1.5)])
    }

    private static func middle(of element: XCUIElement) -> CGPoint {
        element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).screenPoint
    }

    /// The keys that scroll a web page. The tap before them makes the web page the one that is given keys.
    /// XCUIAutomation's keys always reach the app, but WebKit does not always scroll for them.
    func keys() {
        let name = "arrow keys and space, three times each"
        guard isPicked(name, required: false) else { return }
        at(0.5, 0.95).tap()
        step(name, expect: 0, required: false) {
            for key in [XCUIKeyboardKey.rightArrow, .leftArrow, .downArrow, .upArrow, .space] {
                for _ in 0..<3 { app.typeKey(key, modifierFlags: []) }
            }
        }
    }

    private func swipeForward() {
        let (start, end) = isVertical ? (0.2, 0.65) : (0.8, 0.35)
        swipe(from: at(start, 0.5), to: at(end, 0.5))
    }

    /// The app's state with the first block on the screen in it, nil when the web page does not name it within half
    /// a minute.
    private func look() -> State? {
        // An answer that was given at another page is not about this one.
        wait({ $0["lookedAt"] == $0["page"] }, telling: "look")
    }

    /// The app's state once it is as asked, nil when it is not within half a minute. `command` is given to the
    /// app before each look at its state.
    private func wait(_ isDone: (State) -> Bool, telling command: String? = nil) -> State? {
        let end = Date(timeIntervalSinceNow: 30)
        repeat {
            if let command { tell(command) }
            Thread.sleep(forTimeInterval: 0.25)
            let state = read()
            if isDone(state) { return state }
        } while Date() < end
        return nil
    }

    private func tell(_ command: String) { notify_post("dev.taiyaku.probe.\(command)") }

    func swipe(from start: XCUICoordinate, to end: XCUICoordinate, velocity: XCUIGestureVelocity = .fast) {
        start.press(forDuration: 0.02, thenDragTo: end, withVelocity: velocity, thenHoldForDuration: 0)
    }

    /// Fails the test with every failure of its steps. A step can fail before it is run, so a test with none run
    /// is skipped only when nothing failed.
    func finish() throws {
        print("STEP done at page \(String(format: "%.0f", read()["page"]?.first ?? .nan)) of probe-\(record).txt")
        if !failures.isEmpty {
            XCTFail(failures.joined(separator: "\n"))
        } else if stepsRun == 0 {
            throw XCTSkip(leftOut.isEmpty ? "PROBE_ONLY and PROBE_REQUIRED leave no step of this test" : leftOut.joined(separator: "\n"))
        }
    }

    /// The numbers the app publishes, by name. One that is missing reads as NaN in a step, which equals no
    /// number, so that the step fails.
    typealias State = [String: [Double]]

    private func read() -> State {
        var numbers: State = [:]
        for pair in state.label.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2 { numbers[String(parts[0])] = parts[1].split(separator: ",").compactMap { Double($0) } }
        }
        return numbers
    }

    /// A finger that lasts `hold` seconds, to the nearest sixtieth: the player works in those and rounds up,
    /// and what is taken off here is the moment `ProbeTouch` leaves before the next finger.
    private func touch(from start: CGPoint, by slide: CGVector, hold: Double) -> ProbeTouch {
        let touch = ProbeTouch()
        touch.start = start
        touch.end = CGPoint(x: start.x + slide.dx, y: start.y + slide.dy)
        touch.hold = (hold * 60).rounded() / 60 - 0.004
        return touch
    }

    /// Time between two touches of one event: a finger on the app's `PauseSpot`, which the reader is not told of.
    private func pause(_ time: Double) -> ProbeTouch {
        touch(from: at(0, 0.2).withOffset(CGVector(dx: 62, dy: 22)).screenPoint, by: .zero, hold: time)
    }
}

/// One finger that came down on the page, as the app recorded it, in milliseconds.
private struct Down {
    let made: Double
    /// How long the web view had been sliding by then; -1 when it was not.
    let intoSlide: Double
    /// How long ago the finger before it had lifted; -1 when the app was not told of that.
    let sinceLift: Double

    static func latest(_ count: Double, in state: [String: [Double]]) -> [Down] {
        guard count > 0, let made = state["made"], let intoSlide = state["intoSlide"], let sinceLift = state["sinceLift"] else { return [] }
        return zip(made, zip(intoSlide, sinceLift)).map { Down(made: $0, intoSlide: $1.0, sinceLift: $1.1) }.suffix(Int(count))
    }
}
