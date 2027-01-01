import StoreKit
import SwiftUI
import TaiyakuDesign

/// What the lock screen, its section in Settings and the introduction for a person without sources say.
struct ReadingLockText: Equatable {
    let title: String
    let body: String
    let offersTrial: Bool
    /// Neither button without a price, which has to be seen before anything is begun or bought.
    let trialButton: String?
    let unlockButton: String?
    /// What the section in Settings offers under `title`, until the unlock is owned. A copy that is not for sale has neither
    /// this nor `settingsPass`, and no section.
    let settingsOffer: SettingsOffer?
    let settingsPass: String?
    let settingsHeader: String
    /// Nil while there is nothing to begin or to buy: during the trial, and once the unlock is owned.
    let introduction: Introduction?

    /// What a person without sources is told of the trial and the price before adding one.
    struct Introduction: Equatable {
        let line: PricedLine
        let detail: String?
    }

    struct SettingsOffer: Equatable {
        let line: PricedLine
        let button: String
        /// The share of the trial's time that has passed, while it runs.
        let trialUsed: Double?
    }

    struct PricedLine: Equatable {
        let text: String
        /// The line with words where the price goes, longer than any but a very long price, so that its place can be kept as
        /// high.
        let room: String
    }

    init(access: ReadingAccess, offer: ReadingLock.Offer, now: Date) {
        let price: String? = if case .ready(let price) = offer { price } else { nil }
        let unlockOnce = "once" + (price.map { " for \($0)" } ?? "")
        offersTrial = access == .trialNotStarted
        trialButton = offersTrial && price != nil ? "Start 7-Day Trial" : nil
        var isForSale = true
        var introduction: Introduction?
        let settingsLine: PricedLine?
        switch access {
        case .trialNotStarted:
            title = "Try Taiyaku free for 7 days"
            body = "Every book, every feature. After 7 days, reading locks until you unlock it \(unlockOnce). "
                + "Your library, downloads and places stay."
            let purchase = price.map { "\($0) once" } ?? "a single purchase"
            settingsLine = PricedLine(
                text: "Then \(purchase). No subscription.", room: "Then a single purchase. No subscription."
            )
            introduction = Introduction(
                line: PricedLine(
                    text: "Free for 7 days, then \(purchase). No subscription.",
                    room: "Free for 7 days, then a single purchase. No subscription."
                ),
                detail: "The trial begins when you start it, not now."
            )
        case .trial, .trialEnded:
            // A trial can end between the lock's look at the clock and this one.
            if let days = access.daysLeft(at: now) {
                let daysLeft = days == 1 ? "1 day left" : "\(days) days left"
                title = "\(daysLeft) in your trial"
                body = "Unlock reading \(unlockOnce) and keep it for life."
                settingsLine = PricedLine(
                    text: "Unlock \(unlockOnce) to keep reading.",
                    // Never shown. Without a price the line is shorter than with one.
                    room: "Unlock once for the price to keep reading."
                )
            } else {
                title = "Your free trial has ended"
                body = "Unlock reading \(unlockOnce) and keep it for life. "
                    + "Your library, downloads and places are still here."
                let unlock = price.map { "Unlock reading once for \($0)." }
                let room = "Unlock reading with a single purchase."
                settingsLine = PricedLine(text: unlock ?? room, room: room)
                let ended = "Your free trial has ended. "
                let withoutPrice = ended + "Reading unlocks with a single purchase."
                introduction = Introduction(
                    line: PricedLine(text: unlock.map { ended + $0 } ?? withoutPrice, room: withoutPrice),
                    detail: nil
                )
            }
        case .unlocked, .notForSale:
            // Drawn only under the sheet for a code and while the screen is on its way out.
            title = "You have a lifetime pass"
            body = ""
            settingsLine = nil
            isForSale = false
        }
        let button = offersTrial ? "Try Free or Unlock" : "Unlock"
        let trialUsed = access.trialUsed(at: now)
        settingsOffer = settingsLine.map { SettingsOffer(line: $0, button: button, trialUsed: trialUsed) }
        settingsPass = access == .unlocked ? "You have a lifetime pass. Thank you!" : nil
        settingsHeader = isForSale ? "Trial and Unlock" : "Lifetime Pass"
        self.introduction = introduction
        unlockButton = isForSale ? price.map { "Unlock for \($0)" } : nil
    }
}

/// Draws what the lock says now, and again when the app comes back: the days of a trial pass without a change that a view
/// could observe.
struct CurrentReadingLockText<Content: View>: View {
    @Environment(\.scenePhase) private var scenePhase

    let lock: ReadingLock
    @ViewBuilder let content: (ReadingLockText) -> Content

    var body: some View {
        // Read for its changes alone.
        let _ = scenePhase
        content(ReadingLockText(access: lock.access, offer: lock.offer, now: lock.now()))
    }
}

/// Offers the trial and the unlock, in place of a book that may not open or from Settings.
struct ReadingLockView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// At this width the words on a phone don't end in a line of a single word. It grows with the text, so that the largest
    /// texts have all the room there is.
    @ScaledMetric private var wordsWidth: CGFloat = 310

    private var lock: ReadingLock { environment.readingLock }

    /// A phone in landscape, where all of it only just fits.
    private var isLow: Bool { verticalSizeClass == .compact }
    private var spacing: CGFloat { isLow ? 12 : 24 }

    var body: some View {
        @Bindable var environment = environment
        CurrentReadingLockText(lock: lock) { text in
            GeometryReader { screen in
                ScrollView {
                    // The space above the words is filled before the space below them, so that the words stay where they are
                    // when a price or a notice comes in underneath.
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)
                            .frame(maxHeight: screen.size.height / (isLow ? 16 : 5))
                            .layoutPriority(-1)
                        // Neither text gives up a line for the spaces.
                        words(text)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: screen.size.width < 500 ? wordsWidth : nil)
                        Spacer(minLength: spacing)
                            .layoutPriority(-2)
                        VStack(spacing: spacing) {
                            VStack(spacing: 12) {
                                ReadingLockNotice(lock: lock)
                                    .font(.callout)
                                    .multilineTextAlignment(.center)
                                purchaseButtons(text)
                            }
                            otherButtons
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 440)
                    .padding(spacing)
                    .frame(maxWidth: .infinity, minHeight: screen.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            // Outside the scroll view, so that no text runs through the drag indicator. A low screen has none.
            .padding(.top, isLow ? 0 : 20)
        }
        .tint(TaiyakuTheme.accent)
        .announcesNotice(of: lock)
        // Not on its button, which a rotation or another text size replaces while someone types a code.
        .redeemsCode(isPresented: $environment.isCodeSheetOverLockScreen, environment: environment)
        .presentationDragIndicator(.visible)
        // Two tasks, so that neither waits for the other. The purchases are asked for each time the person comes to the
        // screen: the store may have had no answer yet at the launch, and they can have paid on another device.
        .task { await lock.loadOffer() }
        .task { await lock.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await lock.refresh() } }
        }
    }

    private func words(_ text: ReadingLockText) -> some View {
        VStack(spacing: 12) {
            if !isLow {
                Image(systemName: "book")
                    .font(.largeTitle)
                    .foregroundStyle(TaiyakuTheme.accent)
                    .accessibilityHidden(true)
            }
            Text(text.title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            Text(text.body)
        }
        .multilineTextAlignment(.center)
    }

    @ViewBuilder
    private func purchaseButtons(_ text: ReadingLockText) -> some View {
        switch lock.offer {
        case .loading:
            // As high as the buttons to come.
            VStack(spacing: 12) {
                if text.offersTrial { wideButton(" ", isProminent: true) {} }
                wideButton(" ", isProminent: true) {}
            }
            .hidden()
            .overlay { ProgressView() }
        case .unreachable:
            VStack(spacing: 12) {
                Text(ReadingLock.unreachableNotice)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                wideButton("Try Again", isProminent: true) {
                    async let purchases: Void = lock.refresh()
                    await lock.loadOffer()
                    await purchases
                }
            }
        case .ready:
            VStack(spacing: 12) {
                if let title = text.trialButton {
                    purchaseButton(title, of: .trial, isProminent: true)
                }
                if let title = text.unlockButton {
                    purchaseButton(title, of: .unlock, isProminent: text.trialButton == nil)
                }
            }
            .disabled(lock.isBusy)
        }
    }

    /// Stays enabled while the purchase waits for approval, because the person may have to ask again: StoreKit doesn't tell
    /// of a refusal. Not quiet while it is disabled: its text has a fixed colour then, which would not turn grey.
    private func purchaseButton(_ title: String, of product: StoreProduct, isProminent: Bool) -> some View {
        wideButton(
            title, isProminent: isProminent, isQuiet: lock.isWaitingForApproval(of: product) && !lock.isBusy,
            isUnderWay: lock.activity == .buying(product)
        ) { await lock.buy(product) }
    }

    /// A quiet button is a prominent one in quiet colours. Another style would be another button for VoiceOver, whose focus
    /// is on it just then.
    private func wideButton(
        _ title: String, isProminent: Bool, isQuiet: Bool = false, isUnderWay: Bool = false,
        action: @escaping @MainActor () async -> Void
    ) -> some View {
        let isQuiet = isQuiet && isProminent
        return Button {
            Task { await action() }
        } label: {
            // Large text would otherwise break the line at the hyphen of "7-Day".
            Text(title.replacing("-", with: "\u{2011}"))
                .foregroundStyle(isQuiet ? AnyShapeStyle(TaiyakuTheme.accent) : AnyShapeStyle(.foreground))
                .turnsIntoSpinner(isUnderWay)
                .frame(maxWidth: .infinity)
        }
        .tellsActivity(title, isUnderWay: isUnderWay)
        .lockButtonStyle(isProminent: isProminent)
        .tint(isQuiet ? Color.primary.opacity(0.08) : TaiyakuTheme.accent)
        .controlSize(.large)
    }

    private var otherButtons: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 20) { otherButtonsInOrder.fixedSize() }
            VStack(spacing: 4) { otherButtonsInOrder }
        }
        .buttonStyle(.borderless)
        .font(.callout)
    }

    @ViewBuilder
    private var otherButtonsInOrder: some View {
        Group {
            Button { Task { await lock.restore() } } label: {
                otherLabel("Restore Purchases")
                    .turnsIntoSpinner(lock.activity == .restoring)
            }
            .tellsActivity("Restore Purchases", isUnderWay: lock.activity == .restoring)
            Button { environment.isCodeSheetOverLockScreen = true } label: { otherLabel("Redeem Code") }
        }
        .disabled(lock.isBusy)
        // Never disabled, so that a store that does not answer keeps nobody here.
        Button { environment.lockScreen = nil } label: { otherLabel("Not Now") }
    }

    private func otherLabel(_ title: String) -> some View {
        Text(title)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

extension ReadingLock {
    static let unreachableNotice = "The App Store can't be reached. Check your connection and try again."
    static let waitingNotice = "Waiting for approval. Reading unlocks by itself once the purchase is approved."

    /// One at a time. A message comes first, because it answers what the person has just done.
    var notice: String? {
        message ?? (isWaitingForApproval ? Self.waitingNotice : nil)
    }
}

/// What became of the last purchase or restore.
struct ReadingLockNotice: View {
    let lock: ReadingLock

    var body: some View {
        if let notice = lock.notice { Text(notice) }
    }
}

extension View {
    /// Tells VoiceOver, whose focus stays on the button that was pressed. `isSilent` is asked at each notice.
    func announcesNotice(of lock: ReadingLock, isSilent: @escaping () -> Bool = { false }) -> some View {
        onChange(of: lock.notice) { _, notice in
            guard let notice, !isSilent() else { return }
            AccessibilityNotification.Announcement(notice).post()
        }
    }

    /// Shows the system's sheet for a code. Put it only on what a copy for sale draws, because it reaches StoreKit. That
    /// has to stay while the sheet is open: the sheet closes with it.
    func redeemsCode(isPresented: Binding<Bool>, environment: AppEnvironment) -> some View {
        modifier(CodeRedemption(isPresented: isPresented, environment: environment))
    }

    /// Keeps the size of the text, so that nothing around it moves. The text is gone for VoiceOver meanwhile, so the button
    /// needs `tellsActivity`.
    func turnsIntoSpinner(_ isSpinning: Bool) -> some View {
        opacity(isSpinning ? 0 : 1)
            .overlay {
                if isSpinning { ProgressView().controlSize(.regular) }
            }
    }

    /// The label of a button whose text can turn into a spinner, and what VoiceOver says for the spinner.
    func tellsActivity(_ label: String, isUnderWay: Bool) -> some View {
        accessibilityLabel(label)
            .accessibilityValue(isUnderWay ? "In progress" : "")
    }

    @ViewBuilder
    func lockButtonStyle(isProminent: Bool) -> some View {
        #if canImport(UIKit)
        taiyakuGlassButtonStyle(prominent: isProminent)
        #else
        if isProminent {
            buttonStyle(.borderedProminent)
        } else {
            buttonStyle(.bordered)
        }
        #endif
    }
}

extension EnvironmentValues {
    /// Off in tests, where the system's sheet would reach the App Store. The app still counts it as open.
    @Entry var opensCodeSheet = true
}

private struct CodeRedemption: ViewModifier {
    @Binding var isPresented: Bool
    let environment: AppEnvironment

    @Environment(\.opensCodeSheet) private var opensCodeSheet
    @State private var modalID: UUID?

    func body(content: Content) -> some View {
        content
            #if canImport(UIKit)
            .offerCodeRedemption(isPresented: opensCodeSheet ? $isPresented : .constant(false)) { result in
                Task { await environment.readingLock.didRedeemCode(result.mapError(lockError)) }
            }
            #endif
            .coordinatedChildModal(isPresented: $isPresented, activeModalID: $modalID, environment: environment)
    }
}

#if canImport(UIKit)
extension View {
    /// Presents `AppEnvironment.lockScreen`. The environment learns when the screen has come and gone, because a book
    /// that waited opens only once nothing is in the way of its reader.
    func readingLockScreen(of environment: AppEnvironment) -> some View {
        modifier(ReadingLockScreen(environment: environment))
    }
}

private struct ReadingLockScreen: ViewModifier {
    @Bindable var environment: AppEnvironment
    @State private var modalID: UUID?

    func body(content: Content) -> some View {
        content.coordinatedChildSheet(
            item: $environment.lockScreen,
            activeModalID: $modalID,
            environment: environment,
            onDismiss: { environment.didDismissLockScreen() }
        ) { _ in
            ReadingLockView()
                .environment(environment)
                .onAppear { environment.didPresentLockScreen() }
        }
        // The screen is registered a moment before it appears. When it goes in between, SwiftUI tells of no dismissal, and
        // the registration would hold back every later alert and link.
        .onChange(of: environment.lockScreen == nil) { _, isGone in
            if isGone, !environment.isLockScreenUp {
                environment.unregisterChildModal(from: &modalID)
            }
        }
    }
}
#endif
