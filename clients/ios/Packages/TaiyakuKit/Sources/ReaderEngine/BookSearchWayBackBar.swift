import CoreGraphics

/// When the way back over the results of a search shows. Scrolling down hides it and scrolling up brings it back, each
/// once the list has moved a little way, so that a finger that trembles does neither. Distances are from the top of the
/// list, held between 0 and the farthest the list can rest at, so that a bounce does not count as scrolling.
struct WayBackVisibility {
    static let leastTravel: CGFloat = 12
    /// A list can come to rest a fraction of a point below its top.
    static let farthestAtTop: CGFloat = 1

    private(set) var isShown = true
    private var last: CGFloat = 0
    /// Where the list last changed its direction, from which its way is counted.
    private var turn: CGFloat = 0

    mutating func listMoved(to distance: CGFloat, byHand: Bool) {
        if distance < Self.farthestAtTop { isShown = true }
        guard byHand, distance >= Self.farthestAtTop else {
            last = distance
            turn = distance
            return
        }
        if (distance - last) * (last - turn) < 0 { turn = last }
        last = distance
        if abs(distance - turn) >= Self.leastTravel { isShown = distance < turn }
    }

    /// Shows it wherever the list stands. The way there does not count any more, or the next small move would hide it.
    mutating func show() {
        isShown = true
        turn = last
    }
}

/// How the way back stands over the results.
struct WayBackLook {
    let isShown: Bool
    let isMovedUp: Bool
    let isFaded: Bool

    init(isShownByScroll: Bool, isVoiceOverOn: Bool, isSwitchControlOn: Bool, reduceMotion: Bool) {
        // Neither of the two scrolls with a finger on the list, so a hidden button could not be brought back.
        isShown = isShownByScroll || isVoiceOverOn || isSwitchControlOn
        isMovedUp = !isShown && !reduceMotion
        isFaded = !isShown && reduceMotion
    }
}

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign
import UIKit

/// Follows the list of results, and leaves that and its delegate, which is SwiftUI's, as they are.
@MainActor
@Observable
final class SearchListScroll {
    private(set) var isWayBackShown = true

    @ObservationIgnored private var visibility = WayBackVisibility()
    @ObservationIgnored fileprivate private(set) weak var scrollView: UIScrollView?
    @ObservationIgnored private var offsetChanges: NSKeyValueObservation?
    /// There while a change is still to be told.
    @ObservationIgnored private var telling: Task<Void, Never>?
    /// Where the list stood before the button came or went for good, until the list has taken that in.
    @ObservationIgnored private var kept: (offset: CGFloat, top: CGFloat)?
    @ObservationIgnored private var endOfKeeping: Task<Void, Never>?
    /// Laid out once the list has been, in the same frame.
    @ObservationIgnored fileprivate weak var layoutFollower: UIView?

    /// Each row that comes on the screen calls this. The list is followed from here and not from the row, because the
    /// row goes away when it is scrolled off.
    func attach(_ scrollView: UIScrollView) {
        guard scrollView !== self.scrollView else { return }
        self.scrollView = scrollView
        letGo()
        offsetChanges = scrollView.observe(\.contentOffset) { [weak self] scrollView, _ in
            MainActor.assumeIsolated { self?.offsetDidChange(of: scrollView) }
        }
        listMoved(scrollView, byHand: false)
    }

    func show() {
        visibility.show()
        if !isWayBackShown { isWayBackShown = true }
    }

    /// To be called when the button comes or goes for good, before the list's inset follows.
    ///
    /// The list keeps its distance from the top when its inset changes, so all its rows would jump by the height of the
    /// button. Only at the top is that right, where the first row makes room.
    func keepRows() {
        letGo()
        guard let scrollView else { return }
        let (offset, top) = (scrollView.contentOffset.y, scrollView.adjustedContentInset.top)
        if offset + top >= WayBackVisibility.farthestAtTop { kept = (offset, top) }
    }

    private func letGo() {
        kept = nil
        endOfKeeping?.cancel()
        endOfKeeping = nil
    }

    private func offsetDidChange(of scrollView: UIScrollView) {
        let (offset, top) = (scrollView.contentOffset.y, scrollView.adjustedContentInset.top)
        guard let kept, top != kept.top else {
            // A finger can move the list on before its inset follows.
            self.kept?.offset = offset
            return listMoved(scrollView, byHand: Self.isMovedByHand(scrollView))
        }
        letGoAfterUpdate()
        if offsetToKeep(in: scrollView) != nil {
            // Not here: the list is in the middle of its layout and would keep its distance once more, in a loop.
            layoutFollower?.setNeedsLayout()
        } else if abs(offset - max(kept.offset, -top)) <= 0.5 {
            listMoved(scrollView, byHand: false)
        } else {
            // A finger, a fling or the way to a chosen result, which must have its way.
            letGo()
            listMoved(scrollView, byHand: Self.isMovedByHand(scrollView))
        }
    }

    /// Where the list has to stand for its rows to be where they were. Nil when they are, and when the list has been
    /// moved by more than the button's coming or going.
    private func offsetToKeep(in scrollView: UIScrollView) -> CGFloat? {
        guard let kept else { return nil }
        let (offset, top) = (scrollView.contentOffset.y, scrollView.adjustedContentInset.top)
        let shifted = kept.offset + kept.top - top
        let end = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom - scrollView.bounds.height
        // Near its end the list is first shifted past that and then held to it.
        let isShifted = [shifted, min(shifted, max(end, -top))].contains { abs(offset - $0) <= 0.5 }
        guard top != kept.top, isShifted else { return nil }
        // As far up as the list can rest, or a gap would stay above the rows.
        let goal = max(kept.offset, -top)
        return abs(offset - goal) > 0.5 ? goal : nil
    }

    fileprivate func listWasLaidOut() {
        guard let scrollView, let offset = offsetToKeep(in: scrollView) else { return }
        scrollView.contentOffset.y = offset
    }

    /// Not at once, because SwiftUI sets the old distance several times in one update.
    private func letGoAfterUpdate() {
        guard endOfKeeping == nil else { return }
        endOfKeeping = Task { [weak self] in
            guard !Task.isCancelled else { return }
            self?.letGo()
        }
    }

    private func listMoved(_ scrollView: UIScrollView, byHand: Bool) {
        visibility.listMoved(to: Self.distance(of: scrollView), byHand: byHand)
        guard visibility.isShown != isWayBackShown, telling == nil else { return }
        // Not at once, because the list also moves while SwiftUI lays it out, and a change made then could be lost.
        telling = Task { [weak self] in
            guard let self else { return }
            telling = nil
            if isWayBackShown != visibility.isShown { isWayBackShown = visibility.isShown }
        }
    }

    /// Without the way that a bounce goes past either end. Results that fit have no way at all.
    private static func distance(of scrollView: UIScrollView) -> CGFloat {
        let insets = scrollView.adjustedContentInset
        let farthest = scrollView.contentSize.height + insets.top + insets.bottom - scrollView.bounds.height
        return min(max(0, scrollView.contentOffset.y + insets.top), max(0, farthest))
    }

    private static func isMovedByHand(_ scrollView: UIScrollView) -> Bool {
        scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating
    }
}

extension View {
    /// For each row of the results: finds the list's scroll view for `scroll`.
    func tellsScroll(_ scroll: SearchListScroll) -> some View {
        background {
            ListFinder(scroll: scroll)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// For the results or what stands in their place. Puts a button over them that leads back to the place from before
    /// the search, for as long as `isOffered` is true.
    ///
    /// - Parameter choiceCount: Goes up with every result chosen, also with the one that is current already.
    func searchWayBack(
        isOffered: Bool, scroll: SearchListScroll, hasResults: Bool, choiceCount: Int, action: @escaping () -> Void
    ) -> some View {
        // One view, so that the button, what follows the changes here and `LayoutFollower` are the same for the results
        // and for what stands in their place. For each of the two branches there would be another, and of two followers
        // the one that goes can be the last to name itself.
        ZStack { self }
        // The room stays while the button is hidden, because the results would jump under the finger if it went.
        .safeAreaInset(edge: .top, spacing: 0) {
            if isOffered {
                BookSearchWayBackBar(scroll: scroll, action: action)
            }
        }
        .background {
            LayoutFollower(scroll: scroll)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // In an animation the inset would change over many frames, and the rows can be kept in one alone.
        .transaction(value: isOffered) { $0.animation = nil }
        .onChange(of: isOffered) { _, isOffered in
            scroll.keepRows()
            if isOffered { scroll.show() }
        }
        .onChange(of: hasResults) { _, hasResults in
            if !hasResults { scroll.show() }
        }
        .onChange(of: choiceCount) { _, _ in scroll.show() }
    }
}

private struct BookSearchWayBackBar: View {
    let scroll: SearchListScroll
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn
    @Environment(\.accessibilitySwitchControlEnabled) private var isSwitchControlOn

    var body: some View {
        let look = WayBackLook(
            isShownByScroll: scroll.isWayBackShown, isVoiceOverOn: isVoiceOverOn, isSwitchControlOn: isSwitchControlOn,
            reduceMotion: reduceMotion
        )
        Button(action: action) {
            Label("Back to where you were", systemImage: "arrow.uturn.backward")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(TaiyakuTheme.accent)
                .multilineTextAlignment(.leading)
                // Whole at every text size, also where the panel is short.
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(TaiyakuTheme.surfaceGrouped)
        .overlay(alignment: .bottom) { Divider() }
        .visualEffect { content, geometry in
            content.offset(y: look.isMovedUp ? -geometry.size.height : 0)
        }
        .opacity(look.isFaded ? 0 : 1)
        // The search field is above.
        .clipped()
        .animation(.easeOut(duration: 0.2), value: look.isShown)
        .allowsHitTesting(look.isShown)
        .accessibilityHidden(!look.isShown)
        .background {
            TouchesForList(scroll: scroll)
                .accessibilityHidden(true)
        }
    }
}

/// Stands behind the button and gives the list the touches that the hidden button leaves. SwiftUI itself gives a list
/// no touch in the room that a safe area inset takes, though the rows show there.
private struct TouchesForList: UIViewRepresentable {
    let scroll: SearchListScroll

    func makeUIView(context: Context) -> Giver { Giver() }

    func updateUIView(_ uiView: Giver, context: Context) {
        uiView.scroll = scroll
    }

    final class Giver: UIView {
        var scroll: SearchListScroll?

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard self.point(inside: point, with: event), let list = scroll?.scrollView else { return nil }
            return list.hitTest(convert(point, to: list), with: event)
        }
    }
}

/// Hands the scroll view around it to `scroll`.
private struct ListFinder: UIViewRepresentable {
    let scroll: SearchListScroll

    func makeUIView(context: Context) -> Finder { Finder() }

    func updateUIView(_ uiView: Finder, context: Context) {
        uiView.scroll = scroll
    }

    final class Finder: UIView {
        var scroll: SearchListScroll?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            let list = sequence(first: self as UIView, next: \.superview).lazy.compactMap { $0 as? UIScrollView }.first
            if let list { scroll?.attach(list) }
        }
    }
}

/// Tells `scroll` when it is laid out, which `scroll` asks for.
private struct LayoutFollower: UIViewRepresentable {
    let scroll: SearchListScroll

    func makeUIView(context: Context) -> Follower { Follower() }

    func updateUIView(_ uiView: Follower, context: Context) {
        uiView.scroll = scroll
        scroll.layoutFollower = uiView
    }

    final class Follower: UIView {
        var scroll: SearchListScroll?

        override func layoutSubviews() {
            super.layoutSubviews()
            scroll?.listWasLaidOut()
        }
    }
}
#endif
