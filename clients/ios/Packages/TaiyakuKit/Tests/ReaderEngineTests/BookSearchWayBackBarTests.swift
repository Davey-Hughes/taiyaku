import CoreGraphics
import Testing
@testable import ReaderEngine

/// When the way back over the results shows, and on a screen that it covers and moves none of them.
@MainActor
@Suite(.timeLimit(.minutes(1)))
struct BookSearchWayBackBarTests {
    @Test func scrollingDownHidesIt() {
        var visibility = WayBackVisibility()
        for distance in [0, 5, 11] as [CGFloat] { visibility.listMoved(to: distance, byHand: true) }
        #expect(visibility.isShown)
        visibility.listMoved(to: 13, byHand: true)
        #expect(!visibility.isShown)
    }

    @Test func scrollingUpBringsItBack() {
        var visibility = WayBackVisibility()
        for distance in [0, 400, 389] as [CGFloat] { visibility.listMoved(to: distance, byHand: true) }
        #expect(!visibility.isShown)
        visibility.listMoved(to: 387, byHand: true)
        #expect(visibility.isShown)
    }

    @Test func aTurnStartsTheCountAgain() {
        var visibility = WayBackVisibility()
        for distance in [0, 400, 392, 396, 386] as [CGFloat] { visibility.listMoved(to: distance, byHand: true) }
        #expect(!visibility.isShown)
        visibility.listMoved(to: 383, byHand: true)
        #expect(visibility.isShown)
    }

    @Test func theListsOwnScrollChangesNothing() {
        var visibility = WayBackVisibility()
        visibility.listMoved(to: 0, byHand: true)
        visibility.listMoved(to: 500, byHand: false)
        #expect(visibility.isShown)
        // Counted from where the list stands now, not from where a finger left it.
        visibility.listMoved(to: 510, byHand: true)
        #expect(visibility.isShown)
        visibility.listMoved(to: 530, byHand: true)
        #expect(!visibility.isShown)
        visibility.listMoved(to: 200, byHand: false)
        #expect(!visibility.isShown)
    }

    @Test func theTopAlwaysShowsIt() {
        var visibility = WayBackVisibility()
        for distance in [0, 400] as [CGFloat] { visibility.listMoved(to: distance, byHand: true) }
        #expect(!visibility.isShown)
        visibility.listMoved(to: 0, byHand: false)
        #expect(visibility.isShown)
    }

    @Test func aChosenResultShowsIt() {
        var visibility = WayBackVisibility()
        for distance in [0, 400] as [CGFloat] { visibility.listMoved(to: distance, byHand: true) }
        #expect(!visibility.isShown)
        visibility.show()
        #expect(visibility.isShown)
        // What the finger travelled before does not count any more.
        visibility.listMoved(to: 405, byHand: true)
        #expect(visibility.isShown)
        visibility.listMoved(to: 413, byHand: true)
        #expect(!visibility.isShown)
    }
}

extension BookSearchWayBackBarTests {
    @Test("Hidden by scrolling, the button moves up, and with Reduce Motion it fades in its place",
          arguments: [false, true])
    func howItHides(reduceMotion: Bool) {
        let look = WayBackLook(
            isShownByScroll: false, isVoiceOverOn: false, isSwitchControlOn: false, reduceMotion: reduceMotion
        )
        #expect(!look.isShown)
        #expect(look.isMovedUp == !reduceMotion)
        #expect(look.isFaded == reduceMotion)
    }

    @Test("Shown by scrolling or for VoiceOver or Switch Control, the button stands in its place",
          arguments: [[true, false, false], [false, true, false], [false, false, true]], [false, true])
    func whenItShows(reasons: [Bool], reduceMotion: Bool) {
        let look = WayBackLook(
            isShownByScroll: reasons[0], isVoiceOverOn: reasons[1], isSwitchControlOn: reasons[2],
            reduceMotion: reduceMotion
        )
        #expect(look.isShown)
        #expect(!look.isMovedUp)
        #expect(!look.isFaded)
    }
}

#if canImport(UIKit)
import SwiftUI
import TestSupport
import UIKit

extension BookSearchWayBackBarTests {
    @Test("A fling to the end of the list and its bounce leave the button hidden")
    func theBounceAtTheEndDoesNotShowIt() async throws {
        let stage = try Stage()
        defer { stage.close() }
        // In steps, because the list learns the height of its rows, and so where its end is, only as they come.
        while stage.distance < stage.end {
            stage.moveByHand(to: min(stage.distance + 250, stage.end))
            await stage.letItSettle(briefly: true)
            #expect(!stage.scroll.isWayBackShown, "\(stage.distance) of \(stage.end)")
        }
        #expect(stage.distance > 1000)
        for past in [30, 80, 50, 20, 0] as [CGFloat] {
            stage.moveByHand(to: stage.end + past)
            await stage.letItSettle(briefly: true)
            #expect(!stage.scroll.isWayBackShown, "\(past) past the end")
        }
        // The rows from the top, which found the list, are long gone.
        stage.moveByHand(to: stage.end - 13)
        try await waitUntil("the button is back") { stage.scroll.isWayBackShown }
    }

    @Test func theRowsStandStill() async throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.move(to: 200)
        await stage.letItSettle()
        #expect(stage.wayBack != nil)
        let row = try stage.middleRow()
        let (before, inset) = (stage.frame(of: row), stage.list.adjustedContentInset)

        stage.moveByHand(to: 206)
        stage.moveByHand(to: 213)
        try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
        await stage.letItSettle()
        #expect(abs(stage.frame(of: row).minY - (before.minY - 13)) <= 0.5)
        #expect(stage.list.adjustedContentInset == inset)

        stage.moveByHand(to: 200)
        try await waitUntil("the button is back") { stage.scroll.isWayBackShown }
        await stage.letItSettle()
        #expect(abs(stage.frame(of: row).minY - before.minY) <= 0.5)
        #expect(stage.list.adjustedContentInset == inset)
    }

    @Test(arguments: textSizes)
    func theFirstRowIsFreeAtTheTop(textSize: DynamicTypeSize) async throws {
        let stage = try Stage(textSize: textSize)
        defer { stage.close() }
        await stage.letItSettle()
        let button = try #require(stage.wayBack).accessibilityFrame
        let row = try stage.firstRow()
        #expect(row.minY >= button.maxY - 0.5, "row=\(row) button=\(button)")
        #expect(button.height >= 44, "button=\(button)")
        #expect(abs(button.width - Stage.width) <= 0.5, "button=\(button)")

        let wholeLabel = UIHostingController(
            rootView: Label("Back to where you were", systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .environment(\.dynamicTypeSize, textSize)
        ).sizeThatFits(in: CGSize(width: Stage.width - 32, height: .infinity))
        #expect(button.height >= wholeLabel.height, "button=\(button) label=\(wholeLabel)")
        #expect(wholeLabel.width <= Stage.width - 32, "label=\(wholeLabel)")
    }

    @Test("Offered while the list rests at its top, the button moves the first row down by its height, and back",
          arguments: textSizes)
    func theFirstRowMakesRoom(textSize: DynamicTypeSize) async throws {
        let stage = try Stage(isOffered: false, textSize: textSize)
        defer { stage.close() }
        await stage.letItSettle()
        let before = try stage.firstRow()

        stage.content.isOffered = true
        stage.content.choiceCount = 1
        await stage.letItSettle()
        let button = try #require(stage.wayBack).accessibilityFrame
        let row = try stage.firstRow()
        #expect(abs(row.minY - before.minY - button.height) <= 0.5, "row=\(row) before=\(before) button=\(button)")
        #expect(row.minY >= button.maxY - 0.5, "row=\(row) button=\(button)")

        stage.content.isOffered = false
        await stage.letItSettle()
        #expect(stage.wayBack == nil)
        let after = try stage.firstRow()
        #expect(abs(after.minY - before.minY) <= 0.5, "after=\(after) before=\(before)")
    }

    @Test("Away from its top the list stands still when the button comes, and when it goes for good",
          arguments: textSizes, [false, true])
    func theRowsStayWhenItComesOrGoes(textSize: DynamicTypeSize, isHidden: Bool) async throws {
        let stage = try Stage(isOffered: false, textSize: textSize)
        defer { stage.close() }
        stage.move(to: 600)
        await stage.letItSettle()
        let row = try stage.middleRow()
        let before = stage.frame(of: row).minY

        stage.content.isOffered = true
        await stage.letItSettle()
        let height = try #require(stage.wayBack).accessibilityFrame.height
        #expect(abs(stage.frame(of: row).minY - before) <= 0.5)
        #expect(abs(stage.distance - 600 - height) <= 0.5)

        // The list's own move does not count as one by hand, so this is not enough to hide it.
        stage.moveByHand(to: stage.distance + 11)
        await stage.letItSettle()
        #expect(stage.scroll.isWayBackShown)
        if isHidden {
            stage.moveByHand(to: stage.distance + 2)
            try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
            await stage.letItSettle()
        }
        let (shown, distance) = (stage.frame(of: row).minY, stage.distance)
        stage.content.isOffered = false
        await stage.letItSettle()
        #expect(stage.wayBack == nil)
        #expect(abs(stage.frame(of: row).minY - shown) <= 0.5)
        #expect(abs(stage.distance - distance + height) <= 0.5)
    }

    @Test("Less than the button's height from its top, the list ends at the top when the button goes for good",
          arguments: textSizes)
    func noGapIsLeftAboveTheRows(textSize: DynamicTypeSize) async throws {
        let stage = try Stage(isOffered: false, textSize: textSize)
        defer { stage.close() }
        await stage.letItSettle()
        let atTheTop = try stage.firstRow().minY
        stage.move(to: 20)
        await stage.letItSettle()
        let row = try stage.middleRow()
        let before = stage.frame(of: row).minY

        stage.content.isOffered = true
        await stage.letItSettle()
        let height = try #require(stage.wayBack).accessibilityFrame.height
        #expect(abs(stage.frame(of: row).minY - before) <= 0.5)
        // What the button covers can be scrolled to.
        #expect(abs(stage.distance - 20 - height) <= 0.5)

        stage.move(to: 20)
        await stage.letItSettle()
        stage.content.isOffered = false
        await stage.letItSettle()
        #expect(abs(try stage.firstRow().minY - atTheTop) <= 0.5)
    }

    /// Of few rows, because in a test window a list forgets the heights of its rows when its inset changes far down.
    @Test("Near its end the list stands still when the button goes for good", arguments: textSizes, [0, 30])
    func theRowsStayNearTheEnd(textSize: DynamicTypeSize, aboveTheEnd: CGFloat) async throws {
        let stage = try Stage(textSize: textSize, rows: textSize == .large ? 18 : 8)
        defer { stage.close() }
        await stage.moveToTheEnd()
        stage.move(to: stage.end - aboveTheEnd)
        await stage.letItSettle()
        let height = try #require(stage.wayBack).accessibilityFrame.height
        try #require(stage.distance > height)
        let row = try stage.middleRow()
        let before = stage.frame(of: row).minY

        stage.content.isOffered = false
        await stage.letItSettle()
        #expect(stage.wayBack == nil)
        #expect(abs(stage.frame(of: row).minY - before) <= 0.5)
        #expect(abs(stage.end - stage.distance - aboveTheEnd) <= 0.5)
    }

    @Test("Rows that fit only without the button end at the top when it goes for good, and make room when it comes")
    func rowsThatFitWithoutTheButton() async throws {
        let stage = try Stage(isOffered: false, rows: 6)
        defer { stage.close() }
        await stage.letItSettle()
        stage.resize(to: CGSize(width: 1024, height: stage.heightThatFitsTheRows + 10))
        await stage.letItSettle()
        let before = try stage.firstRow()

        stage.content.isOffered = true
        await stage.letItSettle()
        let button = try #require(stage.wayBack).accessibilityFrame
        #expect(try stage.firstRow().minY >= button.maxY - 0.5)
        try #require(stage.end > 1)

        stage.move(to: stage.end)
        await stage.letItSettle()
        stage.content.isOffered = false
        await stage.letItSettle()
        #expect(stage.end == 0)
        #expect(abs(try stage.firstRow().minY - before.minY) <= 0.5)
    }

    @Test("The list stands still also when the button comes and goes inside an animation", arguments: [false, true])
    func theRowsStayInAnAnimation(isOffered: Bool) async throws {
        let stage = try Stage(isOffered: isOffered)
        defer { stage.close() }
        stage.move(to: 600)
        await stage.letItSettle()
        let row = try stage.middleRow()
        let before = stage.frame(of: row).minY
        withAnimation(.easeOut(duration: 0.3)) { stage.content.isOffered = !isOffered }
        for _ in 0..<10 {
            await stage.letItSettle(briefly: true)
            #expect(abs(stage.frame(of: row).minY - before) <= 0.5)
        }
        #expect((stage.wayBack == nil) == isOffered)
    }

    @Test("A move by hand in the update in which the button comes or goes has its way", arguments: [false, true])
    func aFingerHasItsWay(isOffered: Bool) async throws {
        let stage = try Stage(isOffered: isOffered)
        defer { stage.close() }
        stage.move(to: 600)
        await stage.letItSettle()
        let top = stage.list.adjustedContentInset.top
        stage.content.isOffered = !isOffered
        stage.layOut()
        try #require(stage.list.adjustedContentInset.top != top)
        stage.moveByHand(to: 700)
        #expect(abs(stage.distance - 700) <= 0.5)
        await stage.letItSettle()
        #expect(abs(stage.distance - 700) <= 0.5)
    }

    @Test("A finger that rests on the list does not hide the button that comes, whose room the list makes")
    func theRoomDoesNotCountAsByHand() async throws {
        let stage = try Stage(isOffered: false)
        defer { stage.close() }
        stage.moveByHand(to: 600)
        await stage.letItSettle()
        stage.putHandOnTheList()
        stage.content.isOffered = true
        await stage.letItSettle()
        stage.takeHandAway()
        #expect(stage.distance > 612)
        #expect(stage.scroll.isWayBackShown)
    }

    @Test("Once the button has come, another text size and another window move the list as they would without that")
    func nothingIsHeldAfterwards() async throws {
        var places: [[CGFloat]] = []
        for isOffered in [true, false] {
            let stage = try Stage(isOffered: isOffered)
            defer { stage.close() }
            stage.move(to: isOffered ? 644 : 600)
            await stage.letItSettle()
            stage.content.isOffered = true
            await stage.letItSettle()
            var offsets = [stage.list.contentOffset.y]
            stage.content.textSize = .accessibility5
            await stage.letItSettle()
            offsets.append(stage.list.contentOffset.y)
            stage.resize(to: CGSize(width: 768, height: 1024))
            await stage.letItSettle()
            offsets.append(stage.list.contentOffset.y)
            places.append(offsets)
        }
        for (one, other) in zip(places[0], places[1]) { #expect(abs(one - other) <= 0.5, "\(places)") }
    }

    @Test("A finger on the list, a drag and the run after it all count as by hand",
          arguments: HandOnAList.Motion.allCases)
    func eachMoveByHandCounts(motion: HandOnAList.Motion) async throws {
        let stage = try Stage()
        defer { stage.close() }
        await stage.letItSettle()
        stage.moveByHand(to: 300, as: motion)
        try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
    }

    @Test func aHiddenButtonIsGoneForGood() async throws {
        let stage = try Stage()
        defer { stage.close() }
        await stage.letItSettle()
        let button = try #require(stage.wayBack)
        let frame = button.accessibilityFrame
        let places = [frame.minX + 30, frame.midX, frame.maxX - 30].flatMap { x in
            [frame.minY + 1, frame.midY, frame.maxY - 1].map { CGPoint(x: x, y: $0) }
        }
        for place in places { #expect(try stage.touched(at: place) == .button, "\(place)") }
        #expect(button.accessibilityActivate())
        #expect(stage.content.taps == 1)

        stage.moveByHand(to: 300)
        try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
        await stage.letItSettle()
        #expect(stage.wayBack == nil)
        for place in places {
            #expect(try stage.touched(at: place) == .list, "\(place)")
            // It has moved up over the search field, unseen, and must not take the field's touches either.
            let above = CGPoint(x: place.x, y: place.y - frame.height)
            #expect(try stage.touched(at: above) == .other, "\(above)")
        }
    }

    @Test func itShowsWithoutResults() async throws {
        let stage = try Stage()
        defer { stage.close() }
        stage.moveByHand(to: 300)
        try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
        stage.content.hasResults = false
        try await waitUntil("the button is back") { stage.scroll.isWayBackShown }
        await stage.letItSettle()
        #expect(stage.wayBack != nil)
    }

    @Test("A result chosen while the button is hidden brings it back")
    func aChosenResultShowsItOnTheScreen() async throws {
        let stage = try Stage()
        defer { stage.close() }
        await stage.letItSettle()
        stage.moveByHand(to: 300)
        try await waitUntil("the button is hidden") { !stage.scroll.isWayBackShown }
        stage.content.choiceCount += 1
        try await waitUntil("the button is back") { stage.scroll.isWayBackShown }
    }

    @Test func notOfferedThereIsNone() async throws {
        let plain = try Stage(hasModifiers: false)
        await plain.letItSettle()
        let expected = try plain.firstRow()
        plain.close()

        let stage = try Stage(isOffered: false)
        defer { stage.close() }
        await stage.letItSettle()
        #expect(stage.wayBack == nil)
        #expect(try stage.firstRow() == expected)
    }

    private nonisolated static let textSizes: [DynamicTypeSize] = [.large, .accessibility5]
}

/// A list of results in a panel at the side of a window, with a search field's room above it.
@MainActor
private final class Stage {
    static let width: CGFloat = 340

    @Observable
    final class Content {
        var isOffered = true
        var hasResults = true
        var choiceCount = 0
        var textSize: DynamicTypeSize
        @ObservationIgnored var taps = 0

        init(textSize: DynamicTypeSize) { self.textSize = textSize }
    }

    struct Panel: View {
        let content: Content
        let scroll: SearchListScroll
        let hasModifiers: Bool
        let rows: Int

        var body: some View {
            VStack(spacing: 0) {
                Color.clear.frame(height: 80)
                if hasModifiers {
                    results.searchWayBack(
                        isOffered: content.isOffered, scroll: scroll, hasResults: content.hasResults,
                        choiceCount: content.choiceCount
                    ) { content.taps += 1 }
                } else {
                    results
                }
            }
            .frame(width: Stage.width)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .environment(\.dynamicTypeSize, content.textSize)
        }

        @ViewBuilder
        private var results: some View {
            if content.hasResults {
                List(Array(0..<rows), id: \.self) { number in
                    if hasModifiers {
                        row(number).tellsScroll(scroll)
                    } else {
                        row(number)
                    }
                }
                .listStyle(.insetGrouped)
            } else {
                Text("No results").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }

        /// Of one to three lines, as results are.
        private func row(_ number: Int) -> some View {
            Text("Row \(number)" + String(repeating: " with a few more words", count: number % 4))
                .font(.subheadline)
                .lineLimit(3)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    let content: Content
    let scroll = SearchListScroll()
    /// Comes in the place of what stands there without results, as in a panel that was opened for a search.
    let list: UICollectionView
    private let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
    private let automation: AccessibilityAutomation

    init(
        isOffered: Bool = true, hasModifiers: Bool = true, textSize: DynamicTypeSize = .large, rows: Int = 60
    ) throws {
        automation = try AccessibilityAutomation()
        content = Content(textSize: textSize)
        content.isOffered = isOffered
        content.hasResults = false
        window.rootViewController = UIHostingController(
            rootView: Panel(content: content, scroll: scroll, hasModifiers: hasModifiers, rows: rows)
        )
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        content.hasResults = true
        window.layoutIfNeeded()
        list = try #require(Self.firstList(in: window))
    }

    private static func firstList(in view: UIView) -> UICollectionView? {
        (view as? UICollectionView) ?? view.subviews.lazy.compactMap { firstList(in: $0) }.first
    }

    // MARK: Moves

    /// How far the list stands below its top.
    var distance: CGFloat { list.contentOffset.y + list.adjustedContentInset.top }

    /// The farthest the list can rest at.
    var end: CGFloat {
        let insets = list.adjustedContentInset
        return max(0, list.contentSize.height + insets.top + insets.bottom - list.bounds.height)
    }

    /// As the list scrolls itself.
    func move(to distance: CGFloat) {
        list.contentOffset.y = distance - list.adjustedContentInset.top
        window.layoutIfNeeded()
    }

    func moveByHand(to distance: CGFloat, as motion: HandOnAList.Motion = .dragging) {
        putHandOnTheList(as: motion)
        move(to: distance)
        takeHandAway()
    }

    func putHandOnTheList(as motion: HandOnAList.Motion = .dragging) { HandOnAList.put(on: list, as: motion) }

    func takeHandAway() { HandOnAList.takeAway() }

    /// In steps, because the list learns the height of its rows, and so where its end is, only as they come.
    func moveToTheEnd() async {
        while distance < end - 0.5 {
            move(to: min(distance + 250, end))
            await letItSettle(briefly: true)
        }
    }

    /// Of the window. The list keeps its rows clear of the safe area at the bottom, which an iPhone gives to every
    /// window.
    var heightThatFitsTheRows: CGFloat {
        let insets = list.adjustedContentInset
        return window.bounds.height - list.bounds.height + list.contentSize.height + insets.top + insets.bottom
    }

    func layOut() { window.layoutIfNeeded() }

    func resize(to size: CGSize) {
        window.frame.size = size
        window.layoutIfNeeded()
    }

    /// Gives SwiftUI the time to take in a change, and unless `briefly`, to end the movement of the button.
    func letItSettle(briefly: Bool = false) async {
        try? await Task.sleep(for: .milliseconds(briefly ? 50 : 400))
        window.layoutIfNeeded()
    }

    // MARK: What stands where, in the window

    var wayBack: NSObject? {
        AccessibilityAutomation.elements(in: window).first { $0.accessibilityLabel == "Back to where you were" }
    }

    func firstRow() throws -> CGRect {
        #expect(abs(distance) <= 0.5, "The list does not stand at its top but at \(distance)")
        return frame(of: try #require(list.cellForItem(at: IndexPath(item: 0, section: 0))))
    }

    func middleRow() throws -> UICollectionViewCell {
        let rows = list.indexPathsForVisibleItems.sorted()
        return try #require(list.cellForItem(at: rows[rows.count / 2]))
    }

    func frame(of row: UICollectionViewCell) -> CGRect { row.convert(row.bounds, to: nil) }

    enum Touched { case button, list, other }

    /// What a touch at `place` reaches. UIKit's `hitTest` finds views alone, and so the list also where a button of
    /// SwiftUI's stands over it, and where SwiftUI keeps the touch from the list. So SwiftUI is asked, as UIKit does for
    /// a touch: it answers with a view in it, with what takes the gestures there, or with its own view, and then the
    /// touch goes nowhere. No public call asks for that.
    func touched(at place: CGPoint) throws -> Touched {
        typealias MakeContext = @convention(c) (AnyClass, Selector, CGPoint, CGFloat) -> NSObject
        let makeContext = NSSelectorFromString("contextWithPoint:radius:")
        let hitTest = NSSelectorFromString("_hitTestWithContext:")
        let contextClass: AnyClass = try #require(NSClassFromString("_UIHitTestContext"))
        let method = try #require(class_getClassMethod(contextClass, makeContext))
        let context = unsafeBitCast(method_getImplementation(method), to: MakeContext.self)(
            contextClass, makeContext, place, 0
        )
        let root = try #require(window.rootViewController?.view)
        try #require(root.responds(to: hitTest))
        let answer = try #require(root.perform(hitTest, with: context)).takeUnretainedValue()
        guard answer !== root else { return .other }
        return (answer as? UIView)?.isDescendant(of: list) == true ? .list : .button
    }

    /// The window and its controller hold each other until then.
    func close() {
        automation.end()
        window.isHidden = true
        window.rootViewController = nil
    }
}
#endif
