import SwiftUI
import TaiyakuDesign

/// Tells a person who has no sources yet of the trial and the price, so that neither is a surprise once a source is set up.
/// It stands apart from what is around it: as a card, or in a list as a section of its own. It is nothing while there is
/// nothing to begin or to buy, and then asks the App Store nothing.
struct ReadingLockIntroduction: View {
    @Environment(AppEnvironment.self) private var environment

    /// In a list the rows bring their own margins, and the text begins at the edge as theirs does.
    var isInList = false
    /// On an iPad and on a phone in landscape, every line stands on one row at this width. It grows with the text.
    @ScaledMetric private var cardWidth: CGFloat = 600

    private var lock: ReadingLock { environment.readingLock }
    private var alignment: HorizontalAlignment { isInList ? .leading : .center }

    var body: some View {
        CurrentReadingLockText(lock: lock) { text in
            if let introduction = text.introduction {
                if isInList {
                    Section { content(introduction, offersTrial: text.offersTrial) }
                        .listRowBackground(TaiyakuTheme.offerSurface)
                } else {
                    let shape = RoundedRectangle(cornerRadius: TaiyakuTheme.heroCornerRadius, style: .continuous)
                    VStack(spacing: 4) { content(introduction, offersTrial: text.offersTrial) }
                        .padding(.horizontal, 16)
                        .padding(.top, 16)
                        // The button brings the rest of the space with its height.
                        .padding(.bottom, 4)
                        // As wide without the price as with it.
                        .frame(maxWidth: cardWidth)
                        .background(TaiyakuTheme.offerSurface, in: shape)
                        .overlay { shape.strokeBorder(TaiyakuTheme.accent.opacity(0.25), lineWidth: 0.75) }
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ introduction: ReadingLockText.Introduction, offersTrial: Bool) -> some View {
        words(introduction)
            .asksForPrice(of: lock, offersTrial: offersTrial)
        Button { environment.showLockScreen() } label: {
            Text("Learn More")
                .frame(minHeight: isInList ? nil : 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .tint(TaiyakuTheme.offerLink)
    }

    private func words(_ introduction: ReadingLockText.Introduction) -> some View {
        VStack(alignment: alignment, spacing: 4) {
            ReadingLockPricedLine(line: introduction.line, alignment: alignment)
                .font(.headline)
                .foregroundStyle(Color.primary)
            if let detail = introduction.detail {
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(TaiyakuTheme.offerDetail)
            }
        }
        .multilineTextAlignment(isInList ? .leading : .center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.vertical, isInList ? 6 : 0)
    }
}
