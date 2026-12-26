import CoreModels
import Foundation

/// An offer to go to the position another device left on the server, instead of moving the page unasked.
public struct ServerPositionOffer {
    public let title: String
    let drawnIdentity: String
    let onAccept: @MainActor () -> Void
    let onDismiss: @MainActor () -> Void
    let onDrawn: (@MainActor () -> Void)?

    public init(
        position: ReadingProgress,
        editionLabel: String? = nil,
        onAccept: @escaping @MainActor () -> Void,
        onDismiss: @escaping @MainActor () -> Void,
        onDrawn: (@MainActor () -> Void)? = nil
    ) {
        let title = Self.title(for: position, editionLabel: editionLabel)
        self.title = title
        self.drawnIdentity = "\(position.volumeID)\0\(position.editionKey)\0\(position.pageIndex)\0\(position.isCompleted)\0\(position.updatedAt.timeIntervalSince1970)\0\(title)"
        self.onAccept = onAccept
        self.onDismiss = onDismiss
        self.onDrawn = onDrawn
    }

    /// A book's pages depend on the screen and type size, so its offer names the share read, as its
    /// reading line does. Cross-edition non-finish offers append the trimmed edition label when non-empty.
    static func title(for position: ReadingProgress, editionLabel: String? = nil) -> String {
        // A finished volume has nothing left to continue.
        guard !position.isCompleted else {
            return "Finished on another device. Go to the last page"
        }
        let base: String
        if let locator = position.bookLocator {
            let progress = locator.bookProgress.isFinite ? min(max(locator.bookProgress, 0.0), 1.0) : 0.0
            base = "Continue from \(Int((progress * 100.0).rounded()))%"
        } else {
            base = "Continue from page \(max(0, position.pageIndex) + 1)"
        }
        if let trimmed = editionLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return "\(base) (\(trimmed))"
        }
        return base
    }
}

/// Lets the code around a reader ask about the page on screen.
@MainActor
public final class ReaderPositionProbe {
    var check: ((ReadingProgress) -> Bool)?
    var checkScrolled: (() -> Bool)?

    public init() {}

    /// Whether `position` is already on screen.
    public func isShowing(_ position: ReadingProgress) -> Bool {
        check?(position) ?? false
    }

    /// Whether a gesture has moved the page since the reader appeared, even if it is still the same page.
    public var hasBeenScrolled: Bool {
        checkScrolled?() ?? false
    }
}

/// Finds room for the offer in a reader whose bars are showing.
///
/// With large text on a small screen held sideways, the bars leave nothing between them. The offer then
/// takes the place of the title in the top bar, which is the only part of either bar that is not a control.
struct ServerPositionOfferRoom: Equatable, Sendable {
    /// Space kept clear above and below the offer.
    static let gap: CGFloat = 8

    /// From the top of the safe area to the bottom of the screen, where the bottom bar ends.
    var stageHeight: CGFloat = .infinity
    /// How tall the offer is below the top bar, whether or not it is there now.
    var offerHeight: CGFloat = 44

    func fitsBetweenBars(top: CGFloat, bottom: CGFloat) -> Bool {
        top + bottom + offerHeight + 2 * Self.gap <= stageHeight
    }
}

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Stacks a `ServerPositionOffer`, and the reader's passing notices under it, below the top bar.
@MainActor
struct ServerPositionOfferOverlay<Notice: View>: View {
    let offer: ServerPositionOffer?
    let topInset: CGFloat
    let isOverMedia: Bool
    /// The offer is in the top bar, so only its size is wanted here.
    let isInTopBar: Bool
    @Binding var room: ServerPositionOfferRoom
    @ViewBuilder let notice: Notice

    var body: some View {
        GeometryReader { stage in
            VStack(spacing: ServerPositionOfferRoom.gap) {
                if let offer, !isInTopBar {
                    pill(offer, notifyDrawn: true)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                notice
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, topInset)
            .background(alignment: .top) {
                if let offer {
                    pill(offer, notifyDrawn: false)
                        .hidden()
                        .background {
                            GeometryReader { proxy in
                                Color.clear.onChange(of: proxy.size.height, initial: true) { _, height in
                                    room.offerHeight = height
                                }
                            }
                        }
                }
            }
            .onChange(of: stage.size.height + stage.safeAreaInsets.bottom, initial: true) { _, height in
                room.stageHeight = height
            }
        }
        .animation(.easeOut(duration: 0.18), value: offer?.title)
        .onChange(of: offer?.title, initial: true) { _, title in
            // The offer arrives while the reader is on the page, so VoiceOver has to be told of it.
            if let title {
                AccessibilityNotification.Announcement("\(title)? Offered at the top of the screen.").post()
            }
        }
    }

    private func pill(_ offer: ServerPositionOffer, notifyDrawn: Bool) -> some View {
        ServerPositionOfferPill(offer: offer, isOverMedia: isOverMedia, notifyDrawn: notifyDrawn)
            .padding(.horizontal, TaiyakuChromeMetrics.horizontalFloatMargin)
    }
}

@MainActor
struct ServerPositionOfferPill: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let offer: ServerPositionOffer
    let isOverMedia: Bool
    var notifyDrawn: Bool = true

    var body: some View {
        HStack(spacing: 0) {
            Button(action: offer.onAccept) {
                HStack(spacing: 8) {
                    // At the largest sizes the width belongs to the page number.
                    if !dynamicTypeSize.isAccessibilitySize {
                        Image(systemName: "bookmark")
                    }
                    Text(offer.title)
                        .multilineTextAlignment(.leading)
                }
                .font(.subheadline.weight(.semibold))
                .padding(.vertical, 6)
                .padding(.leading, 16)
                .padding(.trailing, 8)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(offer.title)
            .accessibilityHint("Goes to the place last read on another device.")
            .takesTaps()

            Button(action: offer.onDismiss) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Stay on This Page")
            .takesTaps()
        }
        // In a bar lower than the text, the surface would be cut to the bar and the text run out of it.
        .fixedSize(horizontal: false, vertical: true)
        // Larger than this, the offer alone would fill a small screen held sideways.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .buttonStyle(.plain)
        .foregroundStyle(isOverMedia ? Color.white : Color.primary)
        .shadow(color: .black.opacity(isOverMedia ? 0.55 : 0), radius: 1.5, y: 0.5)
        .taiyakuGlassSurface(
            in: RoundedRectangle(cornerRadius: 22, style: .continuous),
            role: isOverMedia ? .mediaOverlay() : .regularChrome,
            interactive: true
        )
        // A longer offer has two lines, and its glass then goes past the close button above and below,
        // where a tap can go to the page. Over a comic it still may (O1033).
        .keepsTaps(in: RoundedRectangle(cornerRadius: 22, style: .continuous), isOn: !isOverMedia)
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(1)
        .task(id: offer.drawnIdentity) {
            guard notifyDrawn else { return }
            offer.onDrawn?()
        }
    }
}

extension View {
    /// Puts the offer where this title is, and keeps the title's height so that the bar stays as it was.
    ///
    /// A third line would run off the top of a small screen, so the offer takes the width it needs for two
    /// before the edition picker beside it, whose label can be cut short.
    @ViewBuilder
    func replaced(by offer: ServerPositionOffer, isOverMedia: Bool) -> some View {
        hidden()
            .frame(maxWidth: 400, alignment: .leading)
            .overlay {
                ServerPositionOfferPill(offer: offer, isOverMedia: isOverMedia)
            }
            .layoutPriority(1)
        Spacer(minLength: 0)
            .layoutPriority(-1)
    }
}
#endif
