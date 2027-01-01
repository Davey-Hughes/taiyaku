import SwiftUI
import TaiyakuDesign

/// Where Settings tells of the trial and the unlock, or of the lifetime pass once the unlock is owned. A copy that is not
/// for sale has no such section. The form around it needs `servesReadingLockSection`.
struct ReadingLockSettingsSection: View {
    @Environment(AppEnvironment.self) private var environment
    @Binding var isRedeemingCode: Bool

    private var lock: ReadingLock { environment.readingLock }

    var body: some View {
        CurrentReadingLockText(lock: lock) { text in
            if text.settingsOffer != nil || text.settingsPass != nil {
                Section {
                    if let pass = text.settingsPass {
                        Label {
                            Text(pass)
                        } icon: {
                            Image(systemName: "checkmark.seal.fill")
                                .foregroundStyle(TaiyakuTheme.accent)
                                .accessibilityHidden(true)
                        }
                    } else if let offer = text.settingsOffer {
                        Group {
                            card(offer, of: text)
                                .asksForPrice(of: lock, offersTrial: text.offersTrial)
                            Button { Task { await lock.restore() } } label: {
                                Text("Restore Purchases")
                                    .turnsIntoSpinner(lock.activity == .restoring)
                            }
                            .tellsActivity("Restore Purchases", isUnderWay: lock.activity == .restoring)
                            .disabled(lock.isBusy)
                            Button("Redeem Code") {
                                isRedeemingCode = true
                            }
                            .disabled(lock.isBusy)
                            ReadingLockNotice(lock: lock)
                                .foregroundStyle(TaiyakuTheme.offerDetail)
                        }
                        .tint(TaiyakuTheme.offerLink)
                        .listRowBackground(TaiyakuTheme.offerSurface)
                    }
                } header: {
                    Text(text.settingsHeader)
                }
            }
        }
    }

    private func card(_ offer: ReadingLockText.SettingsOffer, of text: ReadingLockText) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(text.title)
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                if let used = offer.trialUsed {
                    ProgressView(value: used)
                        .tint(TaiyakuTheme.accent)
                        .padding(.vertical, 4)
                }
                ReadingLockPricedLine(line: offer.line, alignment: .leading)
                    .font(.subheadline)
                    .foregroundStyle(TaiyakuTheme.offerDetail)
            }
            // One stop for VoiceOver. The title says what the bar shows.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(text.title). \(offer.line.text)")
            .accessibilityAddTraits(.isStaticText)
            Button { environment.showLockScreen() } label: {
                Text(offer.button)
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity)
            }
            .lockButtonStyle(isProminent: true)
            .tint(TaiyakuTheme.accent)
            .controlSize(.large)
        }
        .padding(.vertical, 6)
    }
}

extension View {
    /// Does for `ReadingLockSettingsSection` what has to outlast its rows, which a form drops when they scroll away. Behind
    /// the form, so that the form is the same in a copy that is not for sale. Such a copy has nothing there.
    func servesReadingLockSection(isRedeemingCode: Binding<Bool>, environment: AppEnvironment) -> some View {
        background {
            if environment.readingLock.access != .notForSale {
                Color.clear
                    // The lock screen tells of them itself while it is over Settings.
                    .announcesNotice(of: environment.readingLock, isSilent: { environment.lockScreen != nil })
                    .redeemsCode(isPresented: isRedeemingCode, environment: environment)
                    .onDisappear {
                        // The lock screen can be up by then, and the message is its own.
                        if environment.lockScreen == nil { environment.readingLock.clearMessage() }
                    }
            }
        }
    }
}
