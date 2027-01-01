import SwiftUI
import TaiyakuDesign

/// What the introduction and the section in Settings share.
extension View {
    /// Asks the App Store for the price when the view appears, and again when a question can have failed for a reason that is
    /// gone. All who ask at the same time share one question. A known price is not asked for again: a form's row appears each
    /// time it scrolls into sight, and a question that fails would take the price away.
    func asksForPrice(of lock: ReadingLock, offersTrial: Bool) -> some View {
        modifier(PriceQuestion(lock: lock, offersTrial: offersTrial))
    }
}

private struct PriceQuestion: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    let lock: ReadingLock
    let offersTrial: Bool

    private var hasPrice: Bool { if case .ready = lock.offer { true } else { false } }

    func body(content: Content) -> some View {
        content
            // Asked anew once the trial is used up, because the question before can have failed for the trial alone.
            .task(id: offersTrial) { if !hasPrice { await lock.loadOffer() } }
            // The person can have gone to turn on the connection.
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, !hasPrice else { return }
                // Read before the task, in which the question can already be the one that another view asks on this return.
                let isUnderWay = lock.isAskingForPrice
                Task { await askOnReturn(isUnderWay: isUnderWay) }
            }
    }

    /// A question that is still under way began without the connection and can fail for that, so there is one more after it.
    private func askOnReturn(isUnderWay: Bool) async {
        await lock.loadOffer()
        if isUnderWay, !hasPrice { await lock.loadOffer() }
    }
}

/// A line that is as high without the price as with it, so that nothing moves when the price comes.
struct ReadingLockPricedLine: View {
    let line: ReadingLockText.PricedLine
    let alignment: HorizontalAlignment

    var body: some View {
        ZStack(alignment: Alignment(horizontal: alignment, vertical: .top)) {
            Text(Self.unbroken(line.room)).hidden()
            Text(Self.unbroken(line.text))
                .accessibilityLabel(line.text)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Keeps "No subscription" on one line where it fits. On most phones its last word would otherwise stand alone.
    private static func unbroken(_ line: String) -> String {
        line.replacing("No subscription", with: "No\u{A0}subscription")
    }
}
