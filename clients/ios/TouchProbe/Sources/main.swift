import CoreModels
import ReaderEngine
import TaiyakuAPI
import UIKit
import WebKit
import notify

/// Hosts the /book reader alone over a generated book. It tells the UI test which page the reader is at,
/// which page the scroll view stands at and how far it is from a page's place, and writes down every touch
/// UIKit delivers, with where the scroll view stood, so that a step's touches can be read against the pages
/// they turned.
@MainActor
final class Probe: NSObject {
    static var shared: Probe?
    /// How many blocks the book has: a few hundred pages of them, or the number the test asks for.
    private static let blockCount = ProcessInfo.processInfo.environment["PROBE_BLOCKS"].flatMap(Int.init) ?? 6496
    /// The block the book opens at, far enough in to turn pages both ways.
    private static let openingBlock = blockCount * 19 / 100
    let window: UIWindow
    let edition: String
    /// The edition shown beside it in Compare editions; without one the book opens in a single edition.
    private static let companion = ProcessInfo.processInfo.environment["PROBE_COMPARE"]
    /// One file a book, so that a run of all the tests keeps the lines of each.
    let out: FileHandle?
    /// Lines written to `out`. The test quotes the ones a failing step wrote.
    var lines = 0
    /// Fingers that came down on the page, also where UIKit gave the app no touch for them.
    var downs: [Down] = []
    /// Touches the app was given. UIKit withholds the ones made during an animation that does not allow them.
    var touchesBegan = 0
    var doubleTaps = 0
    /// Times the reader asked for the next or the previous volume for a swipe, and for either in another way.
    var asks = (next: 0, previous: 0, otherwise: 0)
    /// Links to the web that the reader asked to have opened.
    var opened = 0
    let watcher = ScrollWatcher()
    /// Keys of a hardware keyboard that the app was given.
    var keys = 0
    /// The view's width at the last frame.
    var width: CGFloat = 0
    /// When the view got another width that the book is not laid out for yet.
    var resizedAt: TimeInterval?
    /// How many such layouts there were, how long the latest took, in milliseconds, and the page the reader was
    /// at when it was done.
    var laidOut = (count: 0, time: 0, page: 0)
    /// The first block on the screen, and the page the reader was at when the web page named it. The reader's own
    /// block is the one it remembers, which a layout leaves as it is, so that a page lost to one does not show
    /// in it. Nil from a change of width until the test asks for it again.
    var looked: (block: Int, page: Int)?
    var controller: TaiyakuBookReaderViewController!
    var web: WKWebView!
    var ready = false
    var contentReady = false
    var t0: TimeInterval = 0
    var last = ""
    var restSubviews = 0
    var unrestSince: TimeInterval?
    /// The first frame with the web view slid aside, while it is.
    var slideSince: TimeInterval?
    var lastSlide: ClosedRange<TimeInterval>?
    var lastTouch: TimeInterval = 0
    /// When the last finger on the page lifted; nil when the app was not given its touch.
    var lastLift: TimeInterval?
    var saidStuck = false

    init(window: UIWindow) {
        self.window = window
        edition = ProcessInfo.processInfo.environment["PROBE_EDITION"] ?? "en"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("probe-\(ProcessInfo.processInfo.environment["PROBE_RECORD"] ?? edition).txt")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        out = try? FileHandle(forWritingTo: url)
        super.init()
    }

    func say(_ line: String) {
        out?.write(Data((String(format: "%7ld ", Int((now - t0) * 1000)) + line + "\n").utf8))
        lines += 1
    }

    var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// The same made-up book in two editions: English, whose pages go left to right, and Japanese, which
    /// the reader sets vertically because its pages go right to left.
    static func book() -> (TaiyakuBookDocument, [Edition]) {
        if let links { return bookOfLinks(to: links) }
        let english = blocks(of: ["the", "wizard", "looked", "across", "a", "crowded", "hall", "and", "said", "nothing", "for", "some", "time", "while", "candles", "burned", "low"], between: " ", end: ".", gap: " ")
        let japanese = blocks(of: ["魔法使いは", "静かに", "広間を", "見渡し", "長い", "机の", "上で", "ろうそくが", "燃える", "あいだ", "何も", "言わずに", "窓の", "外の", "雪を", "見て", "いた"], between: "", end: "。", gap: "")
        let document = TaiyakuBookDocument(title: "Probe", hub: "en", editions: [
            "en": TaiyakuBookEdition(label: "en", language: "en", blocks: english, documentStarts: [0]),
            "ja": TaiyakuBookEdition(label: "ja", language: "ja", pageProgressionDirection: "rtl", blocks: japanese, documentStarts: [0]),
        ], alignments: [alignment(of: english)])
        let editions = ["en", "ja"].map { key in
            Edition(id: "v1:\(key)", key: key, label: key, pageCount: blockCount, isDefault: key == "en", mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/\(key).epub", byteSize: 10), volumeID: "v1")
        }
        return (document, editions)
    }

    /// The web address the links of the book of links lead to; without one the book has no links.
    private static let links = ProcessInfo.processInfo.environment["PROBE_LINKS"]

    /// One page with words that lead to the web, and with three pictures: one that is no link, one that leads to the
    /// web and one that leads to a place in the book. The test finds them by what they are called.
    private static func bookOfLinks(to web: String) -> (TaiyakuBookDocument, [Edition]) {
        let words = "Words that lead to the web"
        func figure(_ image: Int, _ alt: String, _ link: TaiyakuBookLinkTarget?) -> TaiyakuBookFigure {
            TaiyakuBookFigure(before: image + 1, image: image, alt: alt, link: link, width: 200, height: 120)
        }
        let edition = TaiyakuBookEdition(label: "en", language: "en", blocks: [
            TaiyakuBookBlock(text: words, heading: false, sentences: [[0, words.utf16.count]],
                             marks: [.link(start: 0, end: words.utf16.count, target: TaiyakuBookLinkTarget(note: false, url: web + "/words"))]),
        ] + (1...3).map { TaiyakuBookBlock(text: "Text \($0).", heading: false, sentences: [[0, 7]]) }, documentStarts: [0], figures: [
            figure(0, "A picture that is no link", nil),
            figure(1, "A picture that leads to the web", TaiyakuBookLinkTarget(note: false, url: web + "/picture")),
            figure(2, "A picture that leads into the book", TaiyakuBookLinkTarget(note: false, block: 0)),
        ])
        return (TaiyakuBookDocument(title: "Probe", hub: "en", editions: ["en": edition], alignments: []), [
            Edition(id: "v1:en", key: "en", label: "en", pageCount: edition.blocks.count, isDefault: true, mediaKind: .epub,
                    downloadState: .completed(localPath: "/tmp/en.epub", byteSize: 10), volumeID: "v1"),
        ])
    }

    private static func picture() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 200, height: 120)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        }
    }

    /// Block to block and sentence to sentence: both editions are cut alike.
    private static func alignment(of blocks: [TaiyakuBookBlock]) -> TaiyakuBookAlignment {
        func oneToOne(_ count: Int) -> [[Int]] { (0..<count).map { [$0, $0 + 1, $0, $0 + 1] } }
        return TaiyakuBookAlignment(to: "ja", links: oneToOne(blocks.count), sentences: oneToOne(blocks.map(\.sentences.count).reduce(0, +)))
    }

    /// `gap` is what stands between two sentences and, as in the server's books, belongs to neither.
    private static func blocks(of words: [String], between: String, end: String, gap: String) -> [TaiyakuBookBlock] {
        (0..<blockCount).map { i in
            var text = ""
            var sentences: [[Int]] = []
            for s in 0..<(1 + (i * 7) % 6) {
                text += s == 0 ? "" : gap
                let start = text.utf16.count
                text += (0..<(8 + (i + s * 3) % 14)).map { words[(i + s + $0 * 5) % words.count] }.joined(separator: between) + end
                sentences.append([start, text.utf16.count])
            }
            return TaiyakuBookBlock(text: text, heading: i % 180 == 0, sentences: sentences)
        }
    }

    /// One finger's coming down on the page, in milliseconds on the probe's clock.
    struct Down {
        let made: Int
        /// How long the web view had been sliding by then; -1 when it was not.
        let intoSlide: Int
        /// How long ago the finger before it had lifted; -1 for the first, and when the app was not given
        /// the touch of the one before, and so not told of its lift.
        let sinceLift: Int
    }

    /// How far the scroll view is from the nearest page's place, in points. The content's end is such a place, as it
    /// is for the reader, also where the content is not a whole number of pages wide.
    var offPage: CGFloat {
        let s = web.scrollView
        let x = Double(s.contentOffset.x)
        return CGFloat(x - BookPagedRest.nearestPlace(toOffsetX: x, viewportWidth: Double(s.bounds.width), contentWidth: Double(s.contentSize.width)))
    }

    /// The page the scroll view stands at, which the reader's own count can differ from.
    var pageOnScreen: Int {
        let s = web.scrollView
        return BookChapterBoundaryDetector.pageIndex(
            forOffsetX: Double(s.contentOffset.x),
            viewportWidth: Double(s.bounds.width),
            contentWidth: Double(s.contentSize.width),
            pageCount: controller.currentSnapshot.pageCount,
            isRTL: controller.currentSnapshot.isRTL)
    }

    /// Whether the content is as many pages of the view's width as the reader counts.
    private var isLaidOutForItsWidth: Bool {
        let s = web.scrollView
        return abs(s.contentSize.width / max(1, s.bounds.width) - CGFloat(controller.currentSnapshot.pageCount)) < 0.001
    }

    private func resize(to width: CGFloat) {
        window.frame.size.width = width
        resizedAt = now
        looked = nil
        say("window \(width) points wide \(state)")
    }

    /// Has the web page name the first block on the screen. Only when the test asks: the answer costs WebKit a
    /// walk over the book's blocks, which a step that times touches would feel.
    private func look() {
        // The reader's own bridge, in the content world the reader gave it.
        web.evaluateJavaScript("window.__taiyakuBookBridge.computeAnchor().blockIndex", in: nil, in: .world(name: "taiyaku-book-reader")) { [weak self] answer in
            guard let self, let block = try? answer.get() as? Int else { return }
            self.looked = (block, self.controller.currentSnapshot.pageIndex)
        }
    }

    /// How far a transform holds the web view aside, in points.
    var slid: CGFloat { web.layer.presentation()?.affineTransform().tx ?? 0 }

    /// Views the reader has laid over the page.
    var covers: Int { controller.view.subviews.count - restSubviews }

    /// What the test reads, as `name=number` pairs; the last three are lists, of the latest fingers.
    var published: String {
        let snapshot = controller.currentSnapshot
        let latest = downs.suffix(24)
        func list(_ part: (Down) -> Int) -> String { latest.map { String(part($0)) }.joined(separator: ",") }
        return [
            "page=\(snapshot.pageIndex) onScreen=\(pageOnScreen) off=\(String(format: "%.2f", offPage)) slid=\(String(format: "%.2f", slid)) covers=\(covers)",
            "pages=\(snapshot.pageCount) block=\(snapshot.blockIndex) lit=\(snapshot.hasHighlightedSentencePair ? 1 : 0) mode=\(snapshot.isHighlightMatchModeOn ? 1 : 0) resizing=\(resizedAt == nil ? 0 : 1) layouts=\(laidOut.count) layoutTime=\(laidOut.time) laidOutAt=\(laidOut.page)",
            "firstBlock=\(looked.map { String($0.block) } ?? "") lookedAt=\(looked.map { String($0.page) } ?? "")",
            "next=\(asks.next) previous=\(asks.previous) otherAsks=\(asks.otherwise) pastEnd=\(String(format: "%.1f", watcher.pastEnd)) letGoAt=\(String(format: "%.3f", watcher.letGoAt))",
            "reduceMotion=\(UIAccessibility.isReduceMotionEnabled ? 1 : 0) strays=\(watcher.strays) keys=\(keys) opened=\(opened) downs=\(downs.count) touches=\(touchesBegan) doubleTaps=\(doubleTaps) lines=\(lines)",
            "made=\(list(\.made)) intoSlide=\(list(\.intoSlide)) sinceLift=\(list(\.sinceLift))",
        ].joined(separator: " ")
    }

    var state: String {
        let s = web.scrollView
        return "page=\(controller.currentSnapshot.pageIndex) x=\(String(format: "%.1f", s.contentOffset.x)) y=\(String(format: "%.1f", s.contentOffset.y)) decel=\(s.isDecelerating ? 1 : 0) drag=\(s.isDragging ? 1 : 0) track=\(s.isTracking ? 1 : 0)"
    }

    /// A finger came down at `stamp`. UIKit asks more than once where one touch landed.
    func down(at point: CGPoint, stamp: TimeInterval) {
        let made = milliseconds(stamp)
        guard ready, made != downs.last?.made else { return }
        downs.append(Down(made: made, intoSlide: intoSlide(at: stamp).map { Int($0 * 1000) } ?? -1,
                          sinceLift: lastLift.map { Int((stamp - $0) * 1000) } ?? -1))
        lastLift = nil
        notify_post("dev.taiyaku.probe.finger-down")
        say("finger down sent=\(made) at=\(Int(point.x)),\(Int(point.y)) \(state)")
    }

    /// How long the web view had been sliding at `time`, nil when it was not. A turn lays its cover first and
    /// waits for WebKit to paint, and the slide has not begun until that is over.
    func intoSlide(at time: TimeInterval) -> TimeInterval? {
        if let since = slideSince, time >= since { return time - since }
        if let slide = lastSlide, slide.contains(time) { return time - slide.lowerBound }
        return nil
    }

    func milliseconds(_ time: TimeInterval) -> Int { Int((time - t0) * 1000) }

    func touch(_ phase: String, at point: CGPoint, stamp: TimeInterval) {
        guard ready, web != nil else { return }
        lastTouch = now
        if phase == "began" { touchesBegan += 1 } else { lastLift = stamp }
        // `sent` is when the touch was made, on the clock of the line's own time, which is when it arrived.
        say("touch \(phase) sent=\(milliseconds(stamp)) at=\(Int(point.x)),\(Int(point.y)) \(state)")
    }

    @objc func tick() {
        guard ready, web != nil else { return }
        let s = web.scrollView
        let key = "page=\(controller.currentSnapshot.pageIndex) decel=\(s.isDecelerating ? 1 : 0) drag=\(s.isDragging ? 1 : 0)"
        if key != last {
            last = key
            say("now \(state)")
        }
        watchTwoTaps(under: web)
        if s.bounds.width != width {
            width = s.bounds.width
            resizedAt = resizedAt ?? now
            looked = nil
        }
        if let since = resizedAt, isLaidOutForItsWidth {
            resizedAt = nil
            laidOut = (laidOut.count + 1, Int((now - since) * 1000), controller.currentSnapshot.pageIndex)
            say("laid out \(laidOut.time) ms after the resize, \(controller.currentSnapshot.pageCount) pages \(state)")
        }
        // What the eye sees: the scroll view off a page's place, the web view slid aside by its
        // transform, or a cover over it. A line a frame while any of them holds.
        let off = offPage
        let tx = slid
        let covers = self.covers
        if abs(tx) > 0.5 {
            if slideSince == nil { slideSince = now }
        } else if let since = slideSince {
            slideSince = nil
            lastSlide = since...now
        }
        if abs(off) > 0.5 || abs(tx) > 0.5 || covers != 0 {
            if unrestSince == nil { unrestSince = now; saidStuck = false }
            say("vis off=\(String(format: "%.1f", off)) tx=\(String(format: "%.1f", tx)) covers=\(covers) \(state)")
            if !saidStuck, now - max(lastTouch, unrestSince!) > 1.0 {
                saidStuck = true
                say("STUCK 1 s after the last touch: off=\(String(format: "%.1f", off)) tx=\(String(format: "%.1f", tx)) covers=\(covers) \(state)")
            }
        } else if let since = unrestSince {
            unrestSince = nil
            say("rest after \(Int((now - since) * 1000)) ms, \(Int((now - lastTouch) * 1000)) ms after the last touch \(state)")
        }
    }

    /// Weak, because WebKit lets go of recognisers and a new one can come at an old one's address.
    let watched = NSHashTable<UITapGestureRecognizer>.weakObjects()

    /// Listens to every recogniser under `view` that wants two taps. WebKit makes new ones as it goes.
    func watchTwoTaps(under view: UIView) {
        for g in view.gestureRecognizers ?? [] {
            if let tap = g as? UITapGestureRecognizer, tap.numberOfTapsRequired >= 2, !watched.contains(tap) {
                watched.add(tap)
                tap.addTarget(self, action: #selector(twoTaps(_:)))
            }
        }
        for sub in view.subviews { watchTwoTaps(under: sub) }
    }

    @objc func twoTaps(_ g: UITapGestureRecognizer) {
        doubleTaps += 1
        say("TWO TAPS \(type(of: g)) touches=\(g.numberOfTouchesRequired) state=\(g.state.rawValue) \(state)")
    }

    func run() async {
        t0 = now
        let asked = ProcessInfo.processInfo.environment["PROBE_TRANSITION"] ?? "slide"
        guard let transition = BookPageTransition(rawValue: asked) else { fatalError("PROBE_TRANSITION is \(asked)") }
        let (doc, editions) = Self.book()
        let picture = Self.picture()
        let c = TaiyakuBookReaderViewController(
            volumeID: "v1", book: doc, editions: editions, activeEditionKey: edition,
            companionEditionKey: Self.companion, isOffline: false, initialLocator: nil,
            preferences: BookReaderPreferences(theme: .warmPaper, fontFamily: .baskerville, fontSize: 18,
                                               pageTransition: transition, layoutMode: .paged,
                                               twoColumnOnWideScreens: true, editionViewMode: Self.companion == nil ? .oneEdition : .compare),
            imageLoader: { _, _, _ in (picture, "image/png") })
        controller = c
        c.onFirstContentReady = { [weak self] in self?.contentReady = true }
        c.onOpenExternalURL = { [weak self] _ in self?.opened += 1 }
        c.onReachVolumeBoundary = { [weak self] direction, _, interaction in
            guard let self else { return }
            switch (interaction, direction) {
            case (.swipe, .next): self.asks.next += 1
            case (.swipe, .previous): self.asks.previous += 1
            default: self.asks.otherwise += 1
            }
            self.say("ASKED for the \(direction) volume, \(interaction) \(self.state)")
        }
        window.rootViewController = c
        window.makeKeyAndVisible()
        while !contentReady { try? await Task.sleep(nanoseconds: 10_000_000) }
        web = c.view.subviews.compactMap { $0 as? WKWebView }.first!
        watcher.watch(web.scrollView)
        c.navigateToBlock(Self.openingBlock, charOffset: 0, recordBackStack: false, highlight: false)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let s = web.scrollView
        say("settled \(edition) \(transition.rawValue) vertical=\(c.currentSnapshot.isVertical) pages=\(c.currentSnapshot.pageCount) bounds=\(s.bounds.size) content=\(s.contentSize) paging=\(s.isPagingEnabled) scroll=\(s.isScrollEnabled) reduceMotion=\(UIAccessibility.isReduceMotionEnabled)")
        restSubviews = c.view.subviews.count
        width = s.bounds.width
        ready = true
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        say("READY \(state)")
        window.addSubview(PauseSpot(frame: CGRect(x: 40, y: window.bounds.height * 0.2, width: 44, height: 44)))
        listen()
        window.addSubview(StateElement(frame: CGRect(x: 0, y: 0, width: 160, height: 14)))
    }

    /// Does what the test asks for by a Darwin notification, which reaches the app while a finger is down, too.
    private func listen() {
        let size = window.bounds.size
        func on(_ name: String, _ action: @escaping @MainActor () -> Void) {
            var token: Int32 = 0
            notify_register_dispatch("dev.taiyaku.probe.\(name)", &token, .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.say("told \(name) \(self.state)")
                    action()
                }
            }
        }
        for (name, block) in [("first-page", 0), ("last-page", Self.blockCount - 1), ("opening-page", Self.openingBlock)] {
            on(name) { [weak self] in self?.controller.navigateToBlock(block) }
        }
        // As a followed link does, which starts no highlight match mode.
        on("lit-landing") { [weak self] in self?.controller.navigateToBlock(Self.openingBlock, highlight: true) }
        on("end-mode") { [weak self] in self?.controller.endHighlightMatchMode() }
        on("look") { [weak self] in self?.look() }
        for (name, less) in [("full-width", 0.0), ("narrower-by-200", 200), ("narrower-by-360", 360)] {
            on(name) { [weak self] in self?.resize(to: size.width - less) }
        }
    }
}

/// Stands between the reader and its scroll view to see what UIKit tells the reader, and passes all of it on.
final class ScrollWatcher: NSObject, UIScrollViewDelegate {
    private weak var reader: (any UIScrollViewDelegate)?
    /// Moves that left the scroll view off a page's place while no finger dragged it and it was not
    /// running on after one. The reader's own do not, so these are WebKit's, or a change of size.
    private(set) var strays = 0
    /// How far past an end of the book the latest drag let go, in points: below zero past the left end.
    private(set) var pastEnd: CGFloat = 0
    /// The velocity UIKit gave for that, in points a millisecond, which the reader tells a flick by.
    private(set) var letGoAt: CGFloat = 0

    func watch(_ scrollView: UIScrollView) {
        reader = scrollView.delegate
        scrollView.delegate = self
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        if let probe = Probe.shared, probe.ready, abs(probe.offPage) > 0.5, !scrollView.isDragging, !scrollView.isDecelerating {
            strays += 1
            probe.say("STRAY off=\(String(format: "%.1f", probe.offPage)) \(probe.state)")
        }
        reader?.scrollViewDidScroll?(scrollView)
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        let x = scrollView.contentOffset.x
        pastEnd = min(x, 0) + max(x - max(0, scrollView.contentSize.width - scrollView.bounds.width), 0)
        letGoAt = velocity.x
        Probe.shared?.say(String(format: "let go velocity=%.3f target=%.1f past=%.1f ", velocity.x, targetContentOffset.pointee.x, pastEnd) + (Probe.shared?.state ?? ""))
        reader?.scrollViewWillEndDragging?(scrollView, withVelocity: velocity, targetContentOffset: targetContentOffset)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || reader?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { reader }
}

/// The element the UI test finds the probe's state in. The state is put together when the test asks, so
/// that it is never a frame old and costs nothing while a page is moving.
final class StateElement: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .staticText
        accessibilityIdentifier = "probe-state"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not made from a nib") }

    override var accessibilityLabel: String? {
        get { Probe.shared?.published }
        set {}
    }
}

/// Where the test rests a finger to let time pass between two touches of one event. The reader is not given
/// its touches, and the probe does not count them. It is off the top of the screen, where iPadOS keeps a
/// window's own controls.
final class PauseSpot: UIView {}

final class TouchWindow: UIWindow {
    /// UIKit asks where a finger landed before it decides whether the app is given the touch.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        if let event, event.type == .touches, !(hit is PauseSpot) {
            Probe.shared?.down(at: point, stamp: event.timestamp)
        }
        return hit
    }

    override func sendEvent(_ event: UIEvent) {
        for press in (event as? UIPressesEvent)?.allPresses ?? [] where press.phase == .began {
            Probe.shared?.keys += 1
            let listens = Probe.shared?.web?.scrollView.subviews.contains { $0.isFirstResponder } == true
            Probe.shared?.say("key \(press.key?.keyCode.rawValue ?? 0), web page listens=\(listens ? 1 : 0) \(Probe.shared?.state ?? "")")
        }
        if event.type == .touches, let touches = event.allTouches {
            for touch in touches where !(touch.view is PauseSpot) && (touch.phase == .began || touch.phase == .ended || touch.phase == .cancelled) {
                let phase = touch.phase == .began ? "began" : (touch.phase == .ended ? "ended" : "cancelled")
                Probe.shared?.touch(phase, at: touch.location(in: self), stamp: touch.timestamp)
            }
        }
        super.sendEvent(event)
    }
}

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let window = TouchWindow(windowScene: scene)
        self.window = window
        let probe = Probe(window: window)
        Probe.shared = probe
        Task { @MainActor in await probe.run() }
    }
}

final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, configurationForConnecting session: UISceneSession,
                     options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = SceneDelegate.self
        return configuration
    }
}

UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
