#if canImport(UIKit)
import CoreModels
import SwiftUI
import TaiyakuDesign

/// Floating Liquid Glass notification pill shared by the manga and EPUB readers at volume boundaries.
@MainActor
public struct EndOfVolumeBannerView: View {
    private let state: EndOfVolumeBannerState
    private let onConfirmTransition: () -> Void

    public init(
        state: EndOfVolumeBannerState,
        onConfirmNextVolume: @escaping () -> Void
    ) {
        self.state = state
        self.onConfirmTransition = onConfirmNextVolume
    }

    public var body: some View {
        switch state {
        case .hidden:
            EmptyView()

        case let .armedNextVolume(hint, interaction):
            Button(action: onConfirmTransition) {
                pillContent(interactive: true) {
                    HStack(spacing: 6) {
                        HStack(spacing: 4) {
                            Text("End of \(hint.currentShortLabel)")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("· \(interaction.repeatActionLabel) for \(hint.nextShortLabel)")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(1)
                        }
                        Image(systemName: "chevron.forward")
                            .font(.caption.weight(.semibold))
                            .layoutPriority(2)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("End of \(hint.currentShortLabel). Next volume: \(hint.nextVolumeTitle)")
            .accessibilityHint("Double-tap to open next volume.")

        case let .armedPreviousVolume(hint, interaction):
            Button(action: onConfirmTransition) {
                pillContent(interactive: true) {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.backward")
                            .font(.caption.weight(.semibold))
                            .layoutPriority(2)
                        HStack(spacing: 4) {
                            Text("Start of \(hint.currentShortLabel)")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Text("· \(interaction.repeatActionLabel) for \(hint.nextShortLabel)")
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(1)
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start of \(hint.currentShortLabel). Previous volume: \(hint.nextVolumeTitle)")
            .accessibilityHint("Double-tap to open previous volume.")

        case .endOfSeries:
            pillContent(interactive: false) {
                Text(state.bannerMessage ?? "End of series")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityLabel("End of series")

        case .startOfSeries:
            pillContent(interactive: false) {
                Text(state.bannerMessage ?? "Start of series")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityLabel("Start of series")
        }
    }

    private func pillContent<Content: View>(
        interactive: Bool,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Capsule())
            .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: interactive)
    }
}

/// Full-stage overlay positioning `EndOfVolumeBannerView` near the active tap/drag anchor while
/// clamping clear of screen edges and open top/bottom HUD chrome.
@MainActor
struct VolumeBoundaryBannerOverlay: View {
    @Environment(\.layoutDirection) private var inheritedLayoutDirection

    let state: EndOfVolumeBannerState
    let anchor: VolumeBoundaryAnchor?
    let showHUD: Bool
    let topHUDHeight: CGFloat
    let bottomHUDHeight: CGFloat
    let bottomFloatMargin: CGFloat
    /// Height of a `ServerPositionOffer` under the top bar, or at the top of a page without bars.
    var offerHeight: CGFloat = 0
    let onConfirmTransition: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let safeTop = proxy.safeAreaInsets.top
            let safeBottom = proxy.safeAreaInsets.bottom
            let safeLeading = proxy.safeAreaInsets.leading
            let safeTrailing = proxy.safeAreaInsets.trailing
            let physicalLeftInset = inheritedLayoutDirection == .rightToLeft ? safeTrailing : safeLeading
            let physicalRightInset = inheritedLayoutDirection == .rightToLeft ? safeLeading : safeTrailing

            let totalWidth = proxy.size.width + physicalLeftInset + physicalRightInset
            let totalHeight = proxy.size.height + safeTop + safeBottom
            let horizontalMargin = Double(TaiyakuChromeMetrics.horizontalFloatMargin)
            let maxPillWidth = max(120.0, Double(proxy.size.width) - (horizontalMargin * 2.0))

            let offerClearance = offerHeight > 0 ? offerHeight + 2 * ServerPositionOfferRoom.gap : 0
            let topClearance: Double = showHUD
                ? Double(safeTop + max(topHUDHeight, 56) + 10 + offerClearance)
                : Double(max(safeTop + 12, 20) + offerClearance)
            let bottomClearance: Double = showHUD
                ? Double(max(bottomHUDHeight, 108) + 10)
                : Double(max(bottomFloatMargin, safeBottom + 12))

            VolumeBoundaryBannerPositionLayout(
                totalWidth: Double(totalWidth),
                totalHeight: Double(totalHeight),
                anchor: anchor,
                horizontalMargin: horizontalMargin,
                maxPillWidth: maxPillWidth,
                physicalLeftInset: Double(physicalLeftInset),
                physicalRightInset: Double(physicalRightInset),
                safeTopInset: Double(safeTop),
                topSafeClearance: topClearance,
                bottomSafeClearance: bottomClearance
            ) {
                ZStack {
                    if state != .hidden {
                        EndOfVolumeBannerView(
                            state: state,
                            onConfirmNextVolume: onConfirmTransition
                        )
                        .environment(\.layoutDirection, inheritedLayoutDirection)
                        .fixedSize(horizontal: false, vertical: true)
                        .transition(.scale(scale: 0.92).combined(with: .opacity))
                    }
                }
                .animation(.easeOut(duration: 0.18), value: state)
            }
            .environment(\.layoutDirection, .leftToRight)
            .animation(nil, value: state)
            .animation(nil, value: anchor)
            .animation(.easeOut(duration: 0.18), value: showHUD)
        }
        .allowsHitTesting(state.isInteractive)
    }
}

/// Synchronous SwiftUI `Layout` measuring the pill before frame 1 so it lands directly at its
/// side-anchored, finger-cleared position with zero initial-width snap.
private struct VolumeBoundaryBannerPositionLayout: Layout {
    let totalWidth: Double
    let totalHeight: Double
    let anchor: VolumeBoundaryAnchor?
    let horizontalMargin: Double
    let maxPillWidth: Double
    let physicalLeftInset: Double
    let physicalRightInset: Double
    let safeTopInset: Double
    let topSafeClearance: Double
    let bottomSafeClearance: Double

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        guard let subview = subviews.first else { return }
        let measured = subview.sizeThatFits(ProposedViewSize(width: CGFloat(maxPillWidth), height: nil))
        let effectiveWidth = min(max(Double(measured.width), 0.0), maxPillWidth)
        let effectiveHeight = max(28.0, Double(measured.height))

        let screenCenter = VolumeBoundaryBannerLayout.centerPoint(
            containerWidth: totalWidth,
            containerHeight: totalHeight,
            pillWidth: effectiveWidth,
            pillHeight: effectiveHeight,
            anchor: anchor,
            horizontalMargin: horizontalMargin,
            leadingInset: physicalLeftInset,
            trailingInset: physicalRightInset,
            topSafeClearance: topSafeClearance,
            bottomSafeClearance: bottomSafeClearance
        )

        let localPoint = CGPoint(
            x: bounds.minX + CGFloat(screenCenter.x - physicalLeftInset),
            y: bounds.minY + CGFloat(screenCenter.y - safeTopInset)
        )
        subview.place(
            at: localPoint,
            anchor: .center,
            proposal: ProposedViewSize(width: measured.width, height: measured.height)
        )
    }
}
#endif
