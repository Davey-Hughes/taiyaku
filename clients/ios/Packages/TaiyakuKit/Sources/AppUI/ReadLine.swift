import SwiftUI
import TaiyakuDesign

/// How far a part-read work is read, as a line at the foot of its cover (O132), the one the web draws.
/// Overlay it on the cover box with the cover's corner radius: it takes the whole box, clips itself to the
/// cover's shape and lies at the foot, so that every line in a row lies at one height. A grid's line is
/// `spoken`, an image saying "N% read"; a Continue card's is hidden, since its caption says the same.
struct ReadLine: View {
    let fraction: Double
    let spoken: Bool
    let cornerRadius: CGFloat

    var body: some View {
        GeometryReader { proxy in
            VStack(spacing: 0) {
                track.frame(height: TaiyakuTheme.readLineEdge)
                track.frame(height: TaiyakuTheme.readLineHeight)
                    .overlay(alignment: .leading) {
                        TaiyakuTheme.accent
                            .frame(width: Self.fillWidth(
                                fraction: fraction,
                                coverWidth: proxy.size.width,
                                cornerRadius: cornerRadius
                            ))
                    }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isImage)
            .accessibilityLabel(Self.spokenWords(fraction: fraction))
            .accessibilityIdentifier("read-line")
            .accessibilityHidden(!spoken)
            .frame(height: proxy.size.height, alignment: .bottom)
        }
        // The same shape the cover is clipped to, over the whole box. The layers are composed first, so that
        // a curved edge takes the clip's coverage once.
        .compositingGroup()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        // It fills from the left for every work and in every layout direction.
        .environment(\.layoutDirection, .leftToRight)
    }

    /// The page's colour, which keeps the accent apart from a cover of its own colour.
    private var track: some View {
        #if canImport(UIKit)
        let page = TaiyakuTheme.surfaceGrouped
        #else
        let page = BackgroundStyle.background
        #endif
        return Rectangle().fill(page.opacity(Double(TaiyakuTheme.readLineTrackMix) / 100))
    }

    /// The corner cuts off the start of the line, so the minimum is measured from where a circular corner
    /// of this radius crosses the fill's mid-height: a volume just begun still shows the minimum.
    static func fillWidth(fraction: Double, coverWidth: CGFloat, cornerRadius: CGFloat) -> CGFloat {
        let midHeight = TaiyakuTheme.readLineHeight / 2
        let rise = cornerRadius - midHeight
        let inset = rise > 0 ? cornerRadius - (cornerRadius * cornerRadius - rise * rise).squareRoot() : 0
        return min(max(coverWidth * share(fraction), inset + TaiyakuTheme.readLineMinFill), coverWidth)
    }

    static func spokenWords(fraction: Double) -> String {
        "\(Int((share(fraction) * 100).rounded()))% read"
    }

    private static func share(_ fraction: Double) -> Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : 0
    }
}
