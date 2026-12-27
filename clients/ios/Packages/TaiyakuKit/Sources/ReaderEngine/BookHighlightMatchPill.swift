#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// Says that the highlight match mode is on, and ends it. It stands in the line of chapter and progress, between the
/// two. The page keeps no room for it alone, because the text would then move with the mode. In paged layout with
/// chapter and progress shown, its glass is low enough to stand in the room that the page keeps for those; in scroll
/// layout, or without them, text can lie under it. The ✕ takes taps in 44 pt all the same, above and below the glass.
struct BookHighlightMatchPill: View {
    /// Whether the pill has words. A symbol stands for them on a phone, where they would leave the chapter's name
    /// little room.
    let isPadLayout: Bool
    let onEnd: () -> Void

    /// What the ✕ adds to the height of the glass: less than the words or the symbol do at the default size, so that
    /// those alone give the glass its height.
    private static let markHeight: CGFloat = 20

    var body: some View {
        face
            .taiyakuGlassSurface(in: Capsule(), touches: HighlightMatchTouch(), role: .regularChrome)
            .keepsTaps(in: HighlightMatchTouch())
            .background {
                GeometryReader { proxy in
                    Color.clear.preference(key: BookHighlightMatchPillFrameKey.self, value: proxy.frame(in: .global))
                }
            }
            // The shape for touches has the ✕ on the right.
            .environment(\.layoutDirection, .leftToRight)
    }

    /// The pill without its glass, and as large. The reading line lays it out unseen to keep its room.
    var face: some View {
        HStack(spacing: 0) {
            Group {
                if isPadLayout {
                    Text(TaiyakuBookWebView.highlightMatchTitle)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                } else {
                    // Of a fixed size, as the ✕ is: beside large text a phone has no room for a larger one.
                    Image(systemName: "highlighter")
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityLabel(TaiyakuBookWebView.highlightMatchTitle)
                }
            }
            .foregroundStyle(.primary)
            .padding(.vertical, 7)
            .padding(.leading, 14)

            Button(action: onEnd) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: HighlightMatchTouch.side, height: HighlightMatchTouch.side)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .takesTaps()
            .accessibilityLabel("Turn Off Highlight Match")
            .padding(.vertical, (Self.markHeight - HighlightMatchTouch.side) / 2)
        }
        // The room that the page keeps for chapter and progress grows no further than this either.
        .dynamicTypeSize(...ReadingLine.largestTypeSize)
    }
}

/// Where the pill's glass is drawn. Only tests read it, to see that it covers neither chapter nor progress.
struct BookHighlightMatchPillFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}

/// Where the pill takes taps: on its glass, and as far above and below it as the ✕ at its right end reaches. A tap
/// past that is for the page.
private struct HighlightMatchTouch: Shape {
    /// The least that a finger needs.
    static let side: CGFloat = 44

    func path(in rect: CGRect) -> Path {
        let mark = CGRect(
            x: rect.maxX - Self.side,
            y: rect.midY - Self.side / 2,
            width: Self.side,
            height: Self.side
        )
        return Capsule().path(in: rect).union(Path(mark))
    }
}
#endif
