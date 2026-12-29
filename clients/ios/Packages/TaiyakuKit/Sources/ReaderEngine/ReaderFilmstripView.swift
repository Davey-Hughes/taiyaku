import CoreModels
import Foundation

/// Action emitted by the filmstrip context menu or bottom HUD regroup menu.
public enum FilmstripRegroupActionKind: Sendable, Equatable {
    case regroupFromPage(Int)
    case clearBreakpoint(Int)
    case resetAll
}

/// Concrete menu item presented for double-spread regrouping.
public struct FilmstripRegroupAction: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let systemImage: String
    public let isDestructive: Bool
    public let kind: FilmstripRegroupActionKind

    public init(
        id: String,
        title: String,
        systemImage: String,
        isDestructive: Bool = false,
        kind: FilmstripRegroupActionKind
    ) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
        self.isDestructive = isDestructive
        self.kind = kind
    }
}

/// Pure-Swift presentation model describing how a `PageSlot` renders in the thumbnail filmstrip.
public struct FilmstripSlotPresentation: Sendable, Equatable {
    public let slot: PageSlot
    /// Page indices ordered left-to-right as rendered inside the filmstrip card.
    public let visualPagesLeftToRight: [Int]
    /// 1-based reading-order page label (e.g. `"1"` or `"2–3"`).
    public let label: String
    /// `true` when the slot is a single landscape page and should render wider.
    public let isLandscapeSingle: Bool
    /// `true` when an active regroup breakpoint begins at this slot.
    public let hasBreakpoint: Bool
    /// `true` when this slot is affected by a regroup breakpoint (starts on one or was split solo by one)
    /// and should show a subtle visual indicator in the filmstrip.
    public let showsRegroupIndicator: Bool
    /// `true` when the filmstrip scrolls right-to-left (page 1 on the right edge).
    public let flowsRightToLeft: Bool
    /// Context menu actions available when long-pressing this slot.
    public let contextActions: [FilmstripRegroupAction]

    public init(
        slot: PageSlot,
        visualPagesLeftToRight: [Int],
        label: String,
        isLandscapeSingle: Bool,
        hasBreakpoint: Bool,
        showsRegroupIndicator: Bool? = nil,
        flowsRightToLeft: Bool,
        contextActions: [FilmstripRegroupAction]
    ) {
        self.slot = slot
        self.visualPagesLeftToRight = visualPagesLeftToRight
        self.label = label
        self.isLandscapeSingle = isLandscapeSingle
        self.hasBreakpoint = hasBreakpoint
        self.showsRegroupIndicator = showsRegroupIndicator ?? hasBreakpoint
        self.flowsRightToLeft = flowsRightToLeft
        self.contextActions = contextActions
    }
}

/// Pure-Swift helpers computing filmstrip card order, labels, badges, and regroup menu items.
public enum FilmstripPresentationBuilder: Sendable {
    public static func flowsRightToLeft(
        direction: ReadingDirection,
        mode: PageLayoutMode
    ) -> Bool {
        mode != .vertical && direction == .rtl
    }

    public static func label(for slot: PageSlot) -> String {
        switch slot {
        case let .single(page), let .compare(page, _):
            return "\(page + 1)"
        case let .pair(leading, trailing):
            return "\(leading + 1)–\(trailing + 1)"
        }
    }

    public static func visualPagesLeftToRight(
        for slot: PageSlot,
        direction: ReadingDirection
    ) -> [Int] {
        switch slot {
        case let .single(page), let .compare(page, _):
            return [page]
        case let .pair(leading, trailing):
            return direction == .rtl ? [trailing, leading] : [leading, trailing]
        }
    }

    public static func presentation(
        for slot: PageSlot,
        pageCount: Int,
        landscapePages: Set<Int>,
        regroupBreakpoints: Set<Int>,
        direction: ReadingDirection,
        mode: PageLayoutMode
    ) -> FilmstripSlotPresentation {
        let isLandscapeSingle: Bool
        switch slot {
        case let .single(page), let .compare(page, _):
            isLandscapeSingle = landscapePages.contains(page)
        case .pair:
            isLandscapeSingle = false
        }

        let hasBreakpoint = mode == .doubleSpread
            && SpreadLayoutCalculator.hasBreakpoint(in: slot, breakpoints: regroupBreakpoints)
        let isForcedSoloByBreakpoint: Bool
        if mode == .doubleSpread, case let .single(page) = slot {
            isForcedSoloByBreakpoint = regroupBreakpoints.contains(page + 1)
                && page + 1 < pageCount
                && !landscapePages.contains(page)
                && !landscapePages.contains(page + 1)
        } else {
            isForcedSoloByBreakpoint = false
        }

        return FilmstripSlotPresentation(
            slot: slot,
            visualPagesLeftToRight: visualPagesLeftToRight(for: slot, direction: direction),
            label: label(for: slot),
            isLandscapeSingle: isLandscapeSingle,
            hasBreakpoint: hasBreakpoint,
            showsRegroupIndicator: hasBreakpoint || isForcedSoloByBreakpoint,
            flowsRightToLeft: flowsRightToLeft(direction: direction, mode: mode),
            contextActions: contextActions(
                for: slot,
                pageCount: pageCount,
                landscapePages: landscapePages,
                regroupBreakpoints: regroupBreakpoints,
                mode: mode
            )
        )
    }

    public static func contextActions(
        for slot: PageSlot,
        pageCount: Int,
        landscapePages: Set<Int>,
        regroupBreakpoints: Set<Int>,
        mode: PageLayoutMode
    ) -> [FilmstripRegroupAction] {
        guard mode == .doubleSpread, pageCount > 0 else { return [] }

        var actions: [FilmstripRegroupAction] = []

        switch slot {
        case .compare:
            return []

        case let .pair(leading, trailing):
            if leading == 0 {
                if regroupBreakpoints.contains(0) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "clear-0",
                            title: "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(0)
                        )
                    )
                }
            } else {
                if regroupBreakpoints.contains(leading) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "clear-\(leading)",
                            title: "Un-regroup page \(leading + 1)",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(leading)
                        )
                    )
                }

                // In a `.pair(leading, trailing)` with `leading > 0`, `trailing` is guaranteed
                // to be an in-bounds portrait page paired with `leading`, so splitting before
                // `trailing` always creates a valid boundary in O(1).
                if trailing < pageCount {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "regroup-\(trailing)",
                            title: "Regroup from page \(trailing + 1)",
                            systemImage: "rectangle.split.2x1",
                            kind: .regroupFromPage(trailing)
                        )
                    )
                }
            }

        case let .single(page):
            if page == 0 {
                if regroupBreakpoints.contains(0) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "clear-0",
                            title: "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(0)
                        )
                    )
                } else if pageCount > 1,
                          !landscapePages.contains(0),
                          !landscapePages.contains(1)
                {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "regroup-0",
                            title: "Regroup from page 1",
                            systemImage: "rectangle.split.2x1",
                            kind: .regroupFromPage(0)
                        )
                    )
                }
            } else {
                let hasAtPage = regroupBreakpoints.contains(page)
                let hasAtNext = regroupBreakpoints.contains(page + 1)
                if hasAtPage {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "clear-\(page)",
                            title: hasAtNext ? "Un-regroup page \(page + 1)" : "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(page)
                        )
                    )
                }
                if hasAtNext {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "clear-\(page + 1)",
                            title: hasAtPage ? "Un-regroup page \(page + 2)" : "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(page + 1)
                        )
                    )
                }
            }
        }

        if !regroupBreakpoints.isEmpty {
            actions.append(
                FilmstripRegroupAction(
                    id: "reset-all",
                    title: "Reset all regrouping",
                    systemImage: "arrow.counterclockwise",
                    isDestructive: true,
                    kind: .resetAll
                )
            )
        }

        return actions
    }

    /// Computes all applicable regroup / un-regroup actions for the currently displayed slot in the
    /// bottom HUD menu in O(1) relative to layout building.
    public static func currentSlotRegroupActions(
        currentPageIndex: Int,
        slots: [PageSlot],
        pageCount: Int,
        landscapePages: Set<Int>,
        regroupBreakpoints: Set<Int>
    ) -> [FilmstripRegroupAction] {
        guard pageCount > 0 else { return [] }
        let slotIdx = SpreadLayoutCalculator.slotIndex(forPage: currentPageIndex, in: slots)
        let slot = slotIdx.map { slots[$0] } ?? .single(currentPageIndex)
        let previousSlot: PageSlot? = slotIdx.flatMap { $0 > 0 ? slots[$0 - 1] : nil }
        var actions: [FilmstripRegroupAction] = []

        switch slot {
        case .compare:
            return []

        case let .pair(leading, trailing):
            if leading == 0 {
                if regroupBreakpoints.contains(0) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "hud-clear-0",
                            title: "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(0)
                        )
                    )
                }
                return actions
            }

            if regroupBreakpoints.contains(leading),
               isEffectiveBreakpoint(
                   at: leading,
                   previousSlot: previousSlot,
                   landscapePages: landscapePages,
                   regroupBreakpoints: regroupBreakpoints
               )
            {
                actions.append(
                    FilmstripRegroupAction(
                        id: "hud-clear-\(leading)",
                        title: "Un-regroup this page",
                        systemImage: "arrow.uturn.backward",
                        kind: .clearBreakpoint(leading)
                    )
                )
                if trailing < pageCount {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "hud-split-\(trailing)",
                            title: "Regroup from page \(trailing + 1)",
                            systemImage: "rectangle.split.2x1",
                            kind: .regroupFromPage(trailing)
                        )
                    )
                }
                return actions
            }

            if trailing < pageCount {
                actions.append(
                    FilmstripRegroupAction(
                        id: "hud-regroup-\(leading)",
                        title: "Regroup from this page",
                        systemImage: "rectangle.split.2x1",
                        kind: .regroupFromPage(leading)
                    )
                )
            }
            return actions

        case let .single(page):
            if page == 0 {
                if pageCount > 1, !landscapePages.contains(0), !landscapePages.contains(1) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "hud-regroup-0",
                            title: "Regroup from this page",
                            systemImage: "rectangle.split.2x1",
                            kind: .regroupFromPage(0)
                        )
                    )
                } else if regroupBreakpoints.contains(0) {
                    actions.append(
                        FilmstripRegroupAction(
                            id: "hud-clear-0",
                            title: "Un-regroup this page",
                            systemImage: "arrow.uturn.backward",
                            kind: .clearBreakpoint(0)
                        )
                    )
                }
                return actions
            }

            if regroupBreakpoints.contains(page + 1),
               page + 1 < pageCount,
               !landscapePages.contains(page),
               !landscapePages.contains(page + 1)
            {
                actions.append(
                    FilmstripRegroupAction(
                        id: "hud-clear-\(page + 1)",
                        title: "Un-regroup this page",
                        systemImage: "arrow.uturn.backward",
                        kind: .clearBreakpoint(page + 1)
                    )
                )
            } else if regroupBreakpoints.contains(page),
                      isEffectiveBreakpoint(
                          at: page,
                          previousSlot: previousSlot,
                          landscapePages: landscapePages,
                          regroupBreakpoints: regroupBreakpoints
                      )
            {
                actions.append(
                    FilmstripRegroupAction(
                        id: "hud-clear-\(page)",
                        title: "Un-regroup this page",
                        systemImage: "arrow.uturn.backward",
                        kind: .clearBreakpoint(page)
                    )
                )
            }

            return actions
        }
    }

    /// Computes the primary regroup action for the currently displayed slot in the bottom HUD menu
    /// in O(1) relative to layout building, staying consistent with `SpreadLayoutCalculator.toggleRegroup`.
    public static func currentSlotRegroupAction(
        currentPageIndex: Int,
        slots: [PageSlot],
        pageCount: Int,
        landscapePages: Set<Int>,
        regroupBreakpoints: Set<Int>
    ) -> FilmstripRegroupAction? {
        currentSlotRegroupActions(
            currentPageIndex: currentPageIndex,
            slots: slots,
            pageCount: pageCount,
            landscapePages: landscapePages,
            regroupBreakpoints: regroupBreakpoints
        ).first
    }

    /// O(1) check whether a breakpoint at `page > 0` actually prevents `(page - 1, page)` from pairing.
    private static func isEffectiveBreakpoint(
        at page: Int,
        previousSlot: PageSlot?,
        landscapePages: Set<Int>,
        regroupBreakpoints: Set<Int>
    ) -> Bool {
        guard page > 0, !landscapePages.contains(page) else { return false }
        guard case let .single(prevPage) = previousSlot, prevPage == page - 1 else {
            return false
        }
        guard !landscapePages.contains(prevPage) else { return false }
        return prevPage > 0 || regroupBreakpoints.contains(0)
    }
}

#if canImport(UIKit)
import ArchiveReader
import SwiftUI
import TaiyakuDesign
import UIKit

/// Visual horizontal thumbnail filmstrip scrubber displayed inside the reader bottom HUD.
///
/// Renders single pages and side-by-side double-spread pairs respecting reading direction,
/// highlights the active slot, marks regroup breakpoints, and offers long-press regroup actions.
@MainActor
struct ReaderFilmstripView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    let slots: [PageSlot]
    let activeSlot: PageSlot?
    let editionKey: String
    let pageCount: Int
    let landscapePages: Set<Int>
    let regroupBreakpoints: Set<Int>
    let readingDirection: ReadingDirection
    let layoutMode: PageLayoutMode
    let pageProvider: (any PageProvider)?
    let thumbnailCache: PageThumbnailCache
    var prefetchCache: PagePrefetchCache? = nil
    /// `began` is the system uptime at which the finger went down on the card.
    let onSelectSlot: (_ slot: PageSlot, _ began: TimeInterval) -> Void
    let onRegroupAction: (FilmstripRegroupActionKind) -> Void

    private var metrics: FilmstripMetrics {
        FilmstripMetrics(
            isRegularWidth: TaiyakuChromeMetrics.usesPadLayout(
                isRegularWidth: horizontalSizeClass == .regular,
                isRegularHeight: verticalSizeClass == .regular
            )
        )
    }

    private var flowsRightToLeft: Bool {
        FilmstripPresentationBuilder.flowsRightToLeft(
            direction: readingDirection,
            mode: layoutMode
        )
    }

    private var displayedSlots: [PageSlot] {
        flowsRightToLeft ? Array(slots.reversed()) : slots
    }

    var body: some View {
        let currentMetrics = metrics
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: currentMetrics.cardSpacing) {
                    ForEach(mainActor: displayedSlots, id: \.self) { slot in
                        let presentation = FilmstripPresentationBuilder.presentation(
                            for: slot,
                            pageCount: pageCount,
                            landscapePages: landscapePages,
                            regroupBreakpoints: regroupBreakpoints,
                            direction: readingDirection,
                            mode: layoutMode
                        )
                        FilmstripSlotCard(
                            presentation: presentation,
                            metrics: currentMetrics,
                            isActive: slot == activeSlot,
                            editionKey: editionKey,
                            pageProvider: pageProvider,
                            thumbnailCache: thumbnailCache,
                            prefetchCache: prefetchCache,
                            onSelect: { began in onSelectSlot(slot, began) },
                            onRegroupAction: onRegroupAction
                        )
                        .id(slot)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .environment(\.layoutDirection, .leftToRight)
            .defaultScrollAnchor(flowsRightToLeft ? .trailing : .leading)
            .frame(height: currentMetrics.stripHeight)
            .onAppear {
                scrollToActive(using: proxy, animated: false)
            }
            .onChange(of: activeSlot) { _, _ in
                scrollToActive(using: proxy, animated: true)
            }
            .onChange(of: slots) { _, _ in
                scrollToActive(using: proxy, animated: false)
            }
            .onChange(of: editionKey) { _, _ in
                scrollToActive(using: proxy, animated: false)
            }
            .onChange(of: flowsRightToLeft) { _, _ in
                scrollToActive(using: proxy, animated: false)
            }
        }
    }

    private func scrollToActive(using proxy: ScrollViewProxy, animated: Bool) {
        guard let target = activeSlot else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.18)) {
                proxy.scrollTo(target, anchor: .center)
            }
        } else {
            proxy.scrollTo(target, anchor: .center)
        }
    }
}

private struct FilmstripMetrics: Equatable {
    let thumbHeight: CGFloat
    let singlePortraitWidth: CGFloat
    let singleLandscapeWidth: CGFloat
    let cardSpacing: CGFloat
    let cornerRadius: CGFloat
    let stripHeight: CGFloat

    init(isRegularWidth: Bool) {
        if isRegularWidth {
            self.thumbHeight = 112
            self.singlePortraitWidth = 78
            self.singleLandscapeWidth = 148
            self.cardSpacing = 10
            self.cornerRadius = 8
            self.stripHeight = 140
        } else {
            self.thumbHeight = 84
            self.singlePortraitWidth = 58
            self.singleLandscapeWidth = 110
            self.cardSpacing = 8
            self.cornerRadius = 7
            self.stripHeight = 112
        }
    }
}

@MainActor
private struct FilmstripSlotCard: View {
    let presentation: FilmstripSlotPresentation
    let metrics: FilmstripMetrics
    let isActive: Bool
    let editionKey: String
    let pageProvider: (any PageProvider)?
    let thumbnailCache: PageThumbnailCache
    let prefetchCache: PagePrefetchCache?
    let onSelect: (_ began: TimeInterval) -> Void
    let onRegroupAction: (FilmstripRegroupActionKind) -> Void

    @State private var showingRegroupPopover = false

    private var cardWidth: CGFloat {
        switch presentation.slot {
        case .pair:
            return metrics.singlePortraitWidth * 2 + 0.5
        case .single, .compare:
            return presentation.isLandscapeSingle
                ? metrics.singleLandscapeWidth
                : metrics.singlePortraitWidth
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            thumbnailStrip
                .frame(width: cardWidth, height: metrics.thumbHeight)
                .background(Color.white.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: metrics.cornerRadius, style: .continuous)
                        .stroke(borderColor, lineWidth: borderLineWidth)
                )
                .shadow(color: activeGlowColor, radius: 5)

            Text(presentation.label)
                .font(.caption2.monospacedDigit().weight(isActive ? .bold : .medium))
                .foregroundStyle(labelColor)
                .shadow(color: .black.opacity(0.6), radius: 1.5, y: 0.5)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
        .scaleEffect(isActive ? 1.03 : 1.0)
        .animation(.easeOut(duration: 0.14), value: isActive)
        .overlay {
            FilmstripFastPressOverlay(
                enablesLongPress: !presentation.contextActions.isEmpty,
                onTap: onSelect,
                onLongPress: {
                    let generator = UIImpactFeedbackGenerator(style: .medium)
                    generator.impactOccurred()
                    showingRegroupPopover = true
                }
            )
        }
        .popover(isPresented: $showingRegroupPopover, arrowEdge: .bottom) {
            FilmstripRegroupPopoverContent(
                actions: presentation.contextActions,
                onSelectAction: { kind in
                    showingRegroupPopover = false
                    onRegroupAction(kind)
                }
            )
            .presentationCompactAdaptation(.popover)
        }
        .onChange(of: presentation.contextActions.isEmpty) { _, isEmpty in
            if isEmpty {
                showingRegroupPopover = false
            }
        }
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityAddTraits(isActive ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction {
            onSelect(ProcessInfo.processInfo.systemUptime)
        }
        .accessibilityActions {
            ForEach(presentation.contextActions) { action in
                Button(action.title) {
                    onRegroupAction(action.kind)
                }
            }
        }
    }

    @ViewBuilder
    private var thumbnailStrip: some View {
        switch presentation.slot {
        case .single, .compare:
            if let page = presentation.visualPagesLeftToRight.first {
                FilmstripPageThumbnailView(
                    editionKey: editionKey,
                    pageIndex: page,
                    pageProvider: pageProvider,
                    thumbnailCache: thumbnailCache,
                    prefetchCache: prefetchCache
                )
            }

        case .pair:
            HStack(spacing: 0) {
                if presentation.visualPagesLeftToRight.count == 2 {
                    FilmstripPageThumbnailView(
                        editionKey: editionKey,
                        pageIndex: presentation.visualPagesLeftToRight[0],
                        pageProvider: pageProvider,
                        thumbnailCache: thumbnailCache,
                        prefetchCache: prefetchCache
                    )
                    .frame(width: metrics.singlePortraitWidth, height: metrics.thumbHeight)

                    Rectangle()
                        .fill(Color.white.opacity(0.25))
                        .frame(width: 0.5, height: metrics.thumbHeight)

                    FilmstripPageThumbnailView(
                        editionKey: editionKey,
                        pageIndex: presentation.visualPagesLeftToRight[1],
                        pageProvider: pageProvider,
                        thumbnailCache: thumbnailCache,
                        prefetchCache: prefetchCache
                    )
                    .frame(width: metrics.singlePortraitWidth, height: metrics.thumbHeight)
                }
            }
        }
    }

    private var borderColor: Color {
        if presentation.showsRegroupIndicator {
            return TaiyakuPalette.readerAccent
        }
        if isActive {
            return TaiyakuPalette.text
        }
        return Color.white.opacity(0.32)
    }

    private var borderLineWidth: CGFloat {
        if isActive {
            return 2.5
        }
        if presentation.showsRegroupIndicator {
            return 2.0
        }
        return 1
    }

    private var activeGlowColor: Color {
        guard isActive else { return Color.black.opacity(0.35) }
        return presentation.showsRegroupIndicator
            ? TaiyakuPalette.readerAccent.opacity(0.45)
            : Color.white.opacity(0.28)
    }

    private var labelColor: Color {
        if isActive {
            return presentation.showsRegroupIndicator
                ? TaiyakuPalette.readerAccent
                : TaiyakuPalette.text
        }
        if presentation.showsRegroupIndicator {
            return TaiyakuPalette.readerAccent
        }
        return TaiyakuPalette.text.opacity(0.82)
    }

    private var accessibilityTitle: String {
        let base: String
        switch presentation.slot {
        case .single, .compare:
            base = "Page \(presentation.label)"
        case .pair:
            base = "Spread pages \(presentation.label)"
        }
        return presentation.showsRegroupIndicator ? "\(base), regrouped" : base
    }
}

/// Fast UIKit tap + 0.20s press-and-hold recognizer that coexists cleanly with horizontal
/// `ScrollView` panning without SwiftUI `.contextMenu`'s sluggish hold/lift animation.
private struct FilmstripFastPressOverlay: UIViewRepresentable {
    let enablesLongPress: Bool
    let onTap: (_ began: TimeInterval) -> Void
    let onLongPress: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap, onLongPress: onLongPress)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.backgroundColor = .clear

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.20
        longPress.allowableMovement = 10
        longPress.cancelsTouchesInView = false
        longPress.isEnabled = enablesLongPress

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tap.cancelsTouchesInView = false
        tap.require(toFail: longPress)

        view.addGestureRecognizer(longPress)
        view.addGestureRecognizer(tap)
        view.addGestureRecognizer(context.coordinator.touchDownRecorder)
        context.coordinator.longPressRecognizer = longPress
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        context.coordinator.onLongPress = onLongPress
        context.coordinator.longPressRecognizer?.isEnabled = enablesLongPress
    }

    @MainActor
    final class Coordinator: NSObject {
        var onTap: (TimeInterval) -> Void
        var onLongPress: () -> Void
        let touchDownRecorder = TouchDownRecorder()
        weak var longPressRecognizer: UILongPressGestureRecognizer?

        init(onTap: @escaping (TimeInterval) -> Void, onLongPress: @escaping () -> Void) {
            self.onTap = onTap
            self.onLongPress = onLongPress
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended else { return }
            onTap(touchDownRecorder.tapBegan)
        }

        @objc func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began else { return }
            onLongPress()
        }
    }
}

/// Compact popover menu presented immediately on a fast 0.20s press-and-hold of a filmstrip card.
@MainActor
private struct FilmstripRegroupPopoverContent: View {
    let actions: [FilmstripRegroupAction]
    let onSelectAction: (FilmstripRegroupActionKind) -> Void

    var body: some View {
        let primaryActions = actions.filter { $0.kind != .resetAll }
        let resetAction = actions.first { $0.kind == .resetAll }

        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(primaryActions.enumerated()), id: \.element.id) { index, action in
                if index > 0 {
                    Divider()
                }
                actionRow(action)
            }

            if let resetAction {
                if !primaryActions.isEmpty {
                    Divider()
                }
                actionRow(resetAction)
            }
        }
        .fixedSize(horizontal: true, vertical: true)
        .padding(.vertical, 4)
        .preferredColorScheme(.dark)
    }

    private func actionRow(_ action: FilmstripRegroupAction) -> some View {
        Button(role: action.isDestructive ? .destructive : nil) {
            onSelectAction(action.kind)
        } label: {
            HStack(spacing: 12) {
                Text(action.title)
                    .font(.subheadline.weight(.medium))
                Spacer(minLength: 16)
                Image(systemName: action.systemImage)
                    .font(.subheadline)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .foregroundStyle(action.isDestructive ? Color.red : TaiyakuPalette.text)
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

@MainActor
private struct FilmstripPageThumbnailView: View {
    private struct LoadKey: Hashable {
        let editionKey: String
        let pageIndex: Int
        let hasProvider: Bool
    }

    let editionKey: String
    let pageIndex: Int
    let pageProvider: (any PageProvider)?
    let thumbnailCache: PageThumbnailCache
    let prefetchCache: PagePrefetchCache?

    @State private var image: UIImage?

    private var loadKey: LoadKey {
        LoadKey(
            editionKey: editionKey,
            pageIndex: pageIndex,
            hasProvider: pageProvider != nil
        )
    }

    init(
        editionKey: String,
        pageIndex: Int,
        pageProvider: (any PageProvider)?,
        thumbnailCache: PageThumbnailCache,
        prefetchCache: PagePrefetchCache? = nil
    ) {
        self.editionKey = editionKey
        self.pageIndex = pageIndex
        self.pageProvider = pageProvider
        self.thumbnailCache = thumbnailCache
        self.prefetchCache = prefetchCache
        _image = State(initialValue: thumbnailCache.cachedThumbnail(editionKey: editionKey, pageIndex: pageIndex))
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(Color.white.opacity(0.06))
            }
        }
        .clipped()
        .onChange(of: loadKey) { _, newKey in
            image = thumbnailCache.cachedThumbnail(editionKey: newKey.editionKey, pageIndex: newKey.pageIndex)
        }
        .task(id: loadKey, priority: .utility) {
            if let cached = thumbnailCache.cachedThumbnail(editionKey: editionKey, pageIndex: pageIndex) {
                image = cached
                return
            }
            guard let pageProvider else { return }
            do {
                let decoded = try await thumbnailCache.thumbnail(
                    for: pageIndex,
                    editionKey: editionKey,
                    provider: pageProvider,
                    prefetchCache: prefetchCache
                )
                guard !Task.isCancelled else { return }
                image = decoded
            } catch {
                // Cancellation and transient thumbnail failures leave the lightweight placeholder in place.
            }
        }
    }
}
#endif
