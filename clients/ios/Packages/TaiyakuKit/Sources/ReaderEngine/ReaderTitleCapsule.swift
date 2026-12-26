#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign

/// The book's title in an ebook reader's top bar, with the chapter on a line below it when there is one to
/// name. The glass is as high as its text.
struct ReaderTitleCapsule: View {
    let title: String
    let chapterTitle: String?
    /// Whether the bar keeps the height of a title with a chapter where there is no chapter to name. The bar
    /// centres its buttons on its tallest part, and what stands below it hangs from its end, so all of that
    /// would move when a chapter begins or the edition changes.
    let keepsChapterRoom: Bool
    let isCompact: Bool

    var body: some View {
        ZStack(alignment: .leading) {
            if keepsChapterRoom {
                // Outside the glass, so that it takes no touches. It repeats the title because the height of
                // a line can follow its script.
                text(chapter: " ")
                    .hidden()
                    .accessibilityHidden(true)
            }
            text(chapter: chapterTitle ?? "")
                .taiyakuGlassSurface(in: Capsule(), role: .regularChrome)
                .keepsTaps(in: Capsule())
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(key: ReaderTitleCapsuleFrameKey.self, value: proxy.frame(in: .global))
                    }
                }
        }
    }

    private func text(chapter: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if !chapter.isEmpty {
                Text(chapter)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, isCompact ? 12 : 14)
        .padding(.vertical, 7)
    }
}

/// Where the title's glass is drawn. Only tests read it, to see how tall the title stands.
struct ReaderTitleCapsuleFrameKey: PreferenceKey {
    static var defaultValue: CGRect? { nil }

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = value ?? nextValue()
    }
}
#endif
