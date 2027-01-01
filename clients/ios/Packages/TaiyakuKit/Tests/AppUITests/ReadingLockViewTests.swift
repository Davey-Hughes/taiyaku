import CoreModels
import Storage
import SwiftUI
import TaiyakuDesign
import TestSupport
import Testing
@testable import AppUI

private let began = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 24 * 60 * 60

@Suite("The lock screen and its section in Settings", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ReadingLockViewTests {
    enum State: CaseIterable, Sendable {
        case notStarted, sevenDays, lastDay, ended, unlocked

        var trialBegan: Date? { self == .notStarted ? nil : began }

        var now: Date {
            switch self {
            case .notStarted, .sevenDays, .unlocked: began
            case .lastDay: began + 6 * day
            case .ended: began + 7 * day
            }
        }

        var access: ReadingAccess {
            .of(Purchases(trialBegan: trialBegan, ownsUnlock: self == .unlocked), now: now)
        }

        var title: String {
            switch self {
            case .notStarted: "Try Taiyaku free for 7 days"
            case .sevenDays: "7 days left in your trial"
            case .lastDay: "1 day left in your trial"
            case .ended: "Your free trial has ended"
            case .unlocked: "You have a lifetime pass"
            }
        }

        /// What a person without sources is told. Nothing once the trial has begun or the unlock is owned.
        func introduction(price: String?) -> [String] {
            switch self {
            case .notStarted:
                [
                    price.map { "Free for 7 days, then \($0) once. No subscription." }
                        ?? "Free for 7 days, then a single purchase. No subscription.",
                    "The trial begins when you start it, not now.",
                ]
            case .ended:
                [
                    "Your free trial has ended. "
                        + (price.map { "Unlock reading once for \($0)." } ?? "Reading unlocks with a single purchase."),
                ]
            case .sevenDays, .lastDay, .unlocked: []
            }
        }

        func body(price: String?) -> String {
            let once = price.map { "once for \($0)" } ?? "once"
            return switch self {
            case .notStarted:
                "Every book, every feature. After 7 days, reading locks until you unlock it \(once). "
                    + "Your library, downloads and places stay."
            case .sevenDays, .lastDay: "Unlock reading \(once) and keep it for life."
            case .ended:
                "Unlock reading \(once) and keep it for life. Your library, downloads and places are still here."
            case .unlocked: ""
            }
        }

        var purchaseButtons: [String] {
            switch self {
            case .notStarted: ["Start 7-Day Trial", "Unlock for $1.23"]
            case .sevenDays, .lastDay, .ended: ["Unlock for $1.23"]
            case .unlocked: []
            }
        }

        /// What stands under the title in Settings. Nothing once the unlock is owned.
        func settingsOffer(price: String?) -> String? {
            switch self {
            case .notStarted: price.map { "Then \($0) once. No subscription." } ?? "Then a single purchase. No subscription."
            case .sevenDays, .lastDay:
                price.map { "Unlock once for \($0) to keep reading." } ?? "Unlock once to keep reading."
            case .ended: price.map { "Unlock reading once for \($0)." } ?? "Unlock reading with a single purchase."
            case .unlocked: nil
            }
        }

        var settingsButton: String { self == .notStarted ? "Try Free or Unlock" : "Unlock" }

        /// The title and the line are read as one.
        var settingsLines: [String] {
            guard let offer = settingsOffer(price: "$1.23") else { return ["You have a lifetime pass. Thank you!"] }
            return ["\(title). \(offer)", settingsButton, "Restore Purchases", "Redeem Code"]
        }

        var settingsHeader: String { self == .unlocked ? "Lifetime Pass" : "Trial and Unlock" }
    }

    private static let volume = Volume(id: "v", sourceID: "s", seriesID: "series", title: "Volume 1")
    private static let otherButtons = ["Restore Purchases", "Redeem Code", "Not Now"]

    // MARK: The words

    @Test(arguments: State.allCases, [ReadingLock.Offer.ready(price: "$1.23"), .loading, .unreachable])
    func words(state: State, offer: ReadingLock.Offer) {
        let text = ReadingLockText(access: state.access, offer: offer, now: state.now)
        let price: String? = offer == .ready(price: "$1.23") ? "$1.23" : nil
        #expect(text.title == state.title)
        #expect(text.body == state.body(price: price))
        #expect(text.offersTrial == (state == .notStarted))
        #expect([text.trialButton, text.unlockButton].compactMap { $0 } == (price == nil ? [] : state.purchaseButtons))
        #expect(text.settingsOffer?.line.text == state.settingsOffer(price: price))
        #expect(text.settingsOffer?.button == (state == .unlocked ? nil : state.settingsButton))
        #expect((text.settingsOffer?.trialUsed != nil) == [.sevenDays, .lastDay].contains(state))
        #expect(text.settingsPass == (state == .unlocked ? "You have a lifetime pass. Thank you!" : nil))
        #expect(text.settingsHeader == state.settingsHeader)
        let introduction = text.introduction
        #expect([introduction?.line.text, introduction?.detail].compactMap { $0 } == state.introduction(price: price))
    }

    @Test
    func aTrialThatEndsMeanwhileHasEnded() {
        let text = ReadingLockText(access: .trial(endsAt: began), offer: .loading, now: began)
        #expect(text.title == State.ended.title)
        #expect(text.settingsOffer?.line.text == State.ended.settingsOffer(price: nil))
        #expect(text.settingsOffer?.trialUsed == nil)
    }

    @Test
    func aCopyThatIsNotForSaleHasNoWords() {
        let text = ReadingLockText(access: .notForSale, offer: .ready(price: "$1.23"), now: began)
        #expect(text.settingsOffer == nil)
        #expect(text.settingsPass == nil)
        #expect(text.introduction == nil)
        #expect(text.trialButton == nil)
        #expect(text.unlockButton == nil)
    }

    // MARK: The screen

    @Test(arguments: [State.notStarted, .sevenDays, .lastDay, .ended])
    func theScreenSaysWhatItOffers(state: State) async throws {
        let stage = try await LockStage(state)
        defer { stage.close() }
        try await stage.eventuallyShows([state.title, state.body(price: "$1.23")] + state.purchaseButtons + Self.otherButtons)
    }

    @Test
    func eachButtonDoesItsOwnThing() async throws {
        let stage = try await LockStage(.notStarted)
        defer { stage.close() }
        stage.store.outcome = .success(.cancelled)
        try await stage.press("Start 7-Day Trial")
        try await eventually("The trial is not asked for") { stage.store.bought == [.trial] && !stage.lock.isBusy }
        try await stage.press("Unlock for $1.23")
        try await eventually("The unlock is not asked for") { stage.store.bought == [.trial, .unlock] && !stage.lock.isBusy }
        try await stage.press("Restore Purchases")
        try await eventually("Nothing is restored") { stage.store.restores == 1 && !stage.lock.isBusy }
        try await stage.eventuallyShows("No unlock was found for this Apple Account.")

        stage.environment.showLockScreen()
        try await stage.press("Not Now")
        #expect(stage.environment.lockScreen == nil)
    }

    @Test
    func withoutAPriceNothingCanBeBought() async throws {
        let stage = try await LockStage(.notStarted, price: nil)
        defer { stage.close() }
        try await stage.eventuallyShows([
            State.notStarted.title, State.notStarted.body(price: nil),
            "The App Store can't be reached. Check your connection and try again.", "Try Again",
        ] + Self.otherButtons)

        stage.store.price = "$1.23"
        try await stage.press("Try Again")
        try await stage.eventuallyShows("Unlock for $1.23")
        #expect(!stage.labels.contains("Try Again"))
    }

    /// Either question can take long, and neither waits for the other.
    @Test(arguments: [false, true])
    func theScreenAsksForThePurchasesWhenItAppears(isPriceSlow: Bool) async throws {
        let stage = try await LockStage(
            .ended, holdsPrices: isPriceSlow, isBoughtElsewhere: true, holdsNextAnswer: !isPriceSlow, waiting: Self.volume
        )
        defer { stage.close() }
        if !isPriceSlow {
            try await stage.eventuallyShows("Unlock for $1.23")
            try await eventually("The purchases are not asked for") { stage.store.isHoldingAnAnswer }
            #expect(stage.lock.access == .trialEnded)
            stage.store.finishReading()
        }
        try await eventually("The purchase is not found") { !stage.labels.isEmpty && stage.lock.access == .unlocked }
        #expect(stage.lock.offer == (isPriceSlow ? .loading : .ready(price: "$1.23")))
        #expect(stage.environment.lockScreen == nil)
        stage.environment.didDismissLockScreen()
        #expect(stage.environment.activeReaderSession?.volume.id == Self.volume.id)
        stage.store.finishPricing()
    }

    @Test(arguments: [false, true])
    func thePurchasesAreAskedForAgain(isByTryAgain: Bool) async throws {
        let stage = try await LockStage(.ended, price: nil)
        defer { stage.close() }
        try await stage.eventuallyShows("Try Again")
        try await eventually("The screen does not ask when it appears") { stage.store.answers == 2 }
        stage.store.held.unlock = .owned
        if isByTryAgain {
            try await stage.press("Try Again")
        } else {
            try await stage.leaveAndComeBack(at: began + 7 * day)
        }
        try await eventually("The purchase is not found") { !stage.labels.isEmpty && stage.lock.access == .unlocked }
    }

    @Test
    func duringAPurchaseOnlyNotNowCanBePressed() async throws {
        let stage = try await LockStage(.notStarted)
        defer { stage.close() }
        stage.store.holdsPurchases = true
        stage.store.outcome = .success(.pending)
        try await stage.press("Unlock for $1.23")
        try await eventually("The buttons can still be pressed") { stage.enabledButtons == ["Not Now"] }

        stage.store.finishBuying()
        try await stage.eventuallyShows(
            "Waiting for approval. Reading unlocks by itself once the purchase is approved."
        )
        try await eventually("The buttons stay disabled") {
            stage.enabledButtons == State.notStarted.purchaseButtons + Self.otherButtons
        }
    }

    @Test(arguments: StoreProduct.allCases)
    func whatWaitsForApprovalCanBeAskedForAgain(product: StoreProduct) async throws {
        let stage = try await LockStage(.notStarted)
        defer { stage.close() }
        let titles = State.notStarted.purchaseButtons
        let title = titles[product == .trial ? 0 : 1]
        stage.store.outcome = .success(.pending)
        for requests in 1...2 {
            try await stage.press(title)
            try await eventually("It is not asked for") {
                stage.store.bought == Array(repeating: product, count: requests)
            }
            try await stage.eventuallyShows(ReadingLock.waitingNotice)
            try await eventually("A button stays disabled") { stage.enabledButtons == titles + Self.otherButtons }
        }
    }

    /// Another button in its place would lose VoiceOver's focus.
    @Test
    func theButtonThatWaitsIsTheOneThatWasPressed() async throws {
        let stage = try await LockStage(.ended)
        defer { stage.close() }
        let title = "Unlock for $1.23"
        try await stage.eventuallyShows(title)
        let pressed = try #require(stage.window.elements.first { $0.label == title }).object
        stage.store.outcome = .success(.pending)
        try await stage.press(title)
        try await stage.eventuallyShows(ReadingLock.waitingNotice)
        #expect(try #require(stage.window.elements.first { $0.label == title }).object === pressed)
    }

    @Test(arguments: [LockStage.Content.screen, .section])
    fileprivate func aMessageAndTheWaitingNoticeNeverStandTogether(view: LockStage.Content) async throws {
        let stage = try await LockStage(.ended, view: view)
        defer { stage.close() }
        try await stage.eventuallyShows("Restore Purchases")
        stage.store.outcome = .success(.pending)
        await stage.lock.buy(.unlock)
        try await stage.eventuallyShows(ReadingLock.waitingNotice)

        stage.store.restoreFails = true
        try await stage.press("Restore Purchases")
        try await stage.eventuallyShows("Purchases couldn't be restored. Try again.")
        #expect(!stage.labels.contains(ReadingLock.waitingNotice))

        stage.lock.clearMessage()
        try await stage.eventuallyShows(ReadingLock.waitingNotice)
        #expect(!stage.labels.contains("Purchases couldn't be restored. Try again."))
    }

    @Test
    func aMessageStandsRightAboveTheButtons() async throws {
        let stage = try await LockStage(.ended)
        defer { stage.close() }
        stage.store.outcome = .failure(StubStore.Failure())
        try await stage.press("Unlock for $1.23")
        try await stage.eventuallyShows("The purchase didn't go through. Try again.")
        func middle(of label: String) throws -> CGFloat {
            try #require(stage.window.elements.first { $0.label == label }).frame.midY
        }
        let message = try middle(of: "The purchase didn't go through. Try again.")
        let words = try middle(of: State.ended.body(price: "$1.23"))
        let button = try middle(of: "Unlock for $1.23")
        #expect(abs(message - button) < 60)
        #expect(abs(message - words) > 60)
    }

    /// A phone 402 points wide has 381 points of height over its home indicator in landscape. A test's window there has the
    /// safe area of the phone in portrait as well, which takes 96.
    private nonisolated static let phoneInLandscape = CGSize(width: 874, height: 381 + 96)

    /// The sizes of the screen on a phone, on a phone in landscape and on a tablet.
    @Test(arguments: [State.notStarted, .ended], [
        CGSize(width: 402, height: 874), phoneInLandscape, CGSize(width: 704, height: 700),
    ])
    func theTitleStaysWhenThePriceComes(state: State, size: CGSize) async throws {
        let stage = try await LockStage(
            state, size: size, heightClass: size == Self.phoneInLandscape ? .compact : .regular, holdsPrices: true
        )
        defer { stage.close() }
        func titleTop() throws -> CGFloat {
            try #require(stage.window.elements.first { $0.label == state.title }).frame.minY.rounded()
        }
        try await eventually("Something can be bought without a price") {
            stage.enabledButtons == Self.otherButtons && stage.store.prices == 1
        }
        #expect(!stage.labels.contains(" "))
        let place = try titleTop()

        stage.store.finishPricing()
        try await stage.eventuallyShows("Unlock for $1.23")
        #expect(try titleTop() == place)

        stage.store.price = nil
        let failing = Task { await stage.lock.loadOffer() }
        try await eventually("The price is not asked for again") { stage.store.prices == 2 }
        #expect(stage.enabledButtons == state.purchaseButtons + Self.otherButtons)
        stage.store.finishPricing()
        await failing.value
        try await stage.eventuallyShows("Try Again")
        #expect(try titleTop() == place)

        try await stage.press("Try Again")
        try await eventually("The price is not asked for a third time") {
            stage.enabledButtons == Self.otherButtons && stage.store.prices == 3
        }
        #expect(try titleTop() == place)
        stage.store.finishPricing()
    }

    // MARK: The introduction

    @Test(arguments: [State.notStarted, .ended])
    func theIntroductionLeadsToTheScreen(state: State) async throws {
        let stage = try await LockStage(state, view: .introduction)
        defer { stage.close() }
        try await stage.eventuallyShows(state.introduction(price: "$1.23") + ["Learn More"])
        #expect(stage.enabledButtons == ["Learn More"])
        #expect(stage.store.prices == 1)
        try await stage.press("Learn More")
        #expect(stage.environment.lockScreen != nil)
        #expect(stage.environment.lockScreen?.book == nil)
    }

    @Test(arguments: [State.notStarted, .ended])
    func theIntroductionNamesNoPriceWithoutOne(state: State) async throws {
        let stage = try await LockStage(state, view: .introduction, price: nil)
        defer { stage.close() }
        try await stage.eventuallyShows(state.introduction(price: nil) + ["Learn More"])
        try await eventually("The price is not asked for") { stage.lock.offer == .unreachable }
        try await stage.eventuallyShows(state.introduction(price: nil) + ["Learn More"])

        stage.store.price = "$1.23"
        await stage.lock.loadOffer()
        try await stage.eventuallyShows(state.introduction(price: "$1.23") + ["Learn More"])
    }

    @Test
    func theIntroductionGoesWhenTheTrialBegins() async throws {
        let stage = try await LockStage(.notStarted, view: .introduction)
        defer { stage.close() }
        try await stage.eventuallyShows("Learn More")
        stage.store.held.trialBegan = began
        await stage.lock.refresh()
        try await stage.eventuallyShows([LockStage.rowBelow])
    }

    @Test(arguments: [nil, State.sevenDays, .lastDay, .unlocked])
    func thereIsNoIntroductionWithoutAnOffer(state: State?) async throws {
        let stage = try await LockStage(state, view: .introduction)
        defer { stage.close() }
        try await stage.eventuallyShows([LockStage.rowBelow])
        try await Task.sleep(for: .milliseconds(100))
        #expect(stage.labels == [LockStage.rowBelow])
        // A copy that is not for sale has no store to ask.
        if state != nil { #expect(stage.store.prices == 0) }
    }

    @Test(arguments: [nil, "$1.23"])
    func theIntroductionAsksForAMissingPriceWhenTheAppComesBack(price: String?) async throws {
        let stage = try await LockStage(.notStarted, view: .introduction, price: price)
        defer { stage.close() }
        let first: ReadingLock.Offer = price.map { .ready(price: $0) } ?? .unreachable
        try await eventually("The price is not asked for") { !stage.labels.isEmpty && stage.lock.offer == first }
        stage.store.price = "$1.23"
        try await stage.leaveAndComeBack(at: began)
        try await stage.eventuallyShows(State.notStarted.introduction(price: "$1.23") + ["Learn More"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(!stage.labels.isEmpty && stage.store.prices == (price == nil ? 2 : 1))
    }

    /// The question from before the return can fail for the connection that was missing then.
    @Test(arguments: [nil, "$1.23"])
    func aReturnDuringAQuestionThatFailsAsksOnceMore(price: String?) async throws {
        let stage = try await LockStage(.notStarted, view: .introduction, price: nil, holdsPrices: true)
        defer { stage.close() }
        try await eventually("The price is not asked for") { !stage.labels.isEmpty && stage.store.prices == 1 }
        try await stage.leaveAndComeBack(at: began)
        for _ in 0..<5 {
            #expect(!stage.labels.isEmpty && stage.store.prices == 1)
            try await Task.sleep(for: .milliseconds(20))
        }
        stage.store.finishPricing()
        try await eventually("The price is not asked for again") { !stage.labels.isEmpty && stage.store.prices == 2 }
        stage.store.price = price
        stage.store.finishPricing()
        let last: ReadingLock.Offer = price.map { .ready(price: $0) } ?? .unreachable
        try await eventually("The second question has no answer") { stage.lock.offer == last }
        try await stage.eventuallyShows(State.notStarted.introduction(price: price) + ["Learn More"])
        try await Task.sleep(for: .milliseconds(100))
        #expect(!stage.labels.isEmpty && stage.store.prices == 2)
    }

    /// On the iPhone the empty Library and Settings are both there, each in its tab.
    @Test
    func twoPlacesAskOnlyOnceOnAReturn() async throws {
        let stage = try await LockStage(.notStarted, view: .introductionAndSection, price: nil, holdsPrices: true)
        defer { stage.close() }
        let section = "\(State.notStarted.title). \(try #require(State.notStarted.settingsOffer(price: nil)))"
        try await eventually("Not both are there") {
            stage.labels.contains("Learn More") && stage.labels.contains(section) && stage.store.prices == 1
        }
        // For the second to join the question.
        try await Task.sleep(for: .milliseconds(100))
        stage.store.finishPricing()
        try await eventually("The question does not fail") { stage.lock.offer == .unreachable }
        #expect(stage.store.prices == 1)

        try await stage.leaveAndComeBack(at: began)
        try await eventually("The price is not asked for again") { !stage.labels.isEmpty && stage.store.prices == 2 }
        try await Task.sleep(for: .milliseconds(100))
        stage.store.finishPricing()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!stage.labels.isEmpty && stage.store.prices == 2)
        #expect(stage.lock.offer == .unreachable)
    }

    /// A row of Settings or Sources comes back each time it scrolls into sight.
    @Test(arguments: [LockStage.Content.introduction, .section])
    fileprivate func aKnownPriceStaysWithoutAConnection(view: LockStage.Content) async throws {
        let stage = try await LockStage(.notStarted, view: view)
        defer { stage.close() }
        let line = view == .section ? State.notStarted.settingsLines[0] : State.notStarted.introduction(price: "$1.23")[0]
        try await stage.eventuallyShows(line)
        stage.store.price = nil
        stage.shown.isContentGone = true
        try await stage.eventuallyShows([LockStage.elsewhere])
        stage.shown.isContentGone = false
        try await stage.eventuallyShows(line)
        try await Task.sleep(for: .milliseconds(100))
        #expect(stage.labels.contains(line))
        #expect(stage.store.prices == 1)
    }

    /// The App Store leaves the trial out, and only then do the purchases show that it is used up.
    @Test
    func theIntroductionAsksAnewOnceTheTrialIsUsedUp() async throws {
        let stage = try await LockStage(.notStarted, view: .introduction, holdsPrices: true)
        defer { stage.close() }
        try await eventually("The price is not asked for") { !stage.labels.isEmpty && stage.store.prices == 1 }
        stage.store.isTrialMissing = true
        stage.store.holdsPrices = false
        stage.store.finishPricing()
        try await eventually("The question for the trial does not fail") { stage.lock.offer == .unreachable }
        stage.store.held.trialBegan = began - 8 * day
        await stage.lock.refresh()
        try await stage.eventuallyShows(State.ended.introduction(price: "$1.23") + ["Learn More"])
        #expect(stage.store.prices == 2)
    }

    // MARK: The section

    @Test(arguments: State.allCases)
    func theSectionSaysHowItStands(state: State) async throws {
        let stage = try await LockStage(state, view: .section)
        defer { stage.close() }
        try await stage.eventuallyShows([state.settingsHeader] + state.settingsLines)
        #expect(stage.store.prices == (state == .unlocked ? 0 : 1))
    }

    @Test(arguments: [State.notStarted, .lastDay, .ended])
    func theSectionAsksAgainForAPriceThatWasMissed(state: State) async throws {
        let stage = try await LockStage(state, view: .section, price: nil)
        defer { stage.close() }
        let offer = try #require(state.settingsOffer(price: nil))
        try await stage.eventuallyShows("\(state.title). \(offer)")
        try await eventually("The price is not asked for") { stage.lock.offer == .unreachable }
        stage.store.price = "$1.23"
        try await stage.leaveAndComeBack(at: state.now)
        try await stage.eventuallyShows([state.settingsHeader] + state.settingsLines)
    }

    @Test
    func theSectionLeadsToTheScreenAndRestores() async throws {
        let stage = try await LockStage(.ended, view: .section)
        defer { stage.close() }
        try await stage.press("Restore Purchases")
        try await stage.eventuallyShows("No unlock was found for this Apple Account.")
        try await stage.press("Unlock")
        #expect(stage.environment.lockScreen != nil)
        #expect(stage.environment.lockScreen?.book == nil)
    }

    @Test
    func aCopyThatIsNotForSaleHasNoSection() async throws {
        let stage = try await LockStage(nil, view: .section)
        defer { stage.close() }
        // The row that the stage puts under the section.
        try await stage.eventuallyShows([LockStage.rowBelow])
        #expect(stage.store.prices == 0)
    }

    @Test(arguments: [false, true])
    func theMessageGoesWithSettingsButNotFromUnderTheScreen(isScreenUp: Bool) async throws {
        let stage = try await LockStage(.ended, view: .section)
        defer { stage.close() }
        if isScreenUp { stage.environment.showLockScreen() }
        try await stage.press("Restore Purchases")
        let message = "No unlock was found for this Apple Account."
        try await stage.eventuallyShows(message)
        stage.shown.isContentGone = true
        try await stage.eventuallyShows([LockStage.elsewhere])
        if isScreenUp {
            try await Task.sleep(for: .milliseconds(200))
            #expect(stage.lock.message == message)
        } else {
            try await eventually("The message stays") { !stage.labels.isEmpty && stage.lock.message == nil }
        }
    }

    // MARK: The sheet for a code

    @Test
    func theScreenStaysUnderItsSheetForACode() async throws {
        let stage = try await LockStage(.ended)
        defer { stage.close() }
        stage.environment.showLockScreen()
        stage.environment.didPresentLockScreen()
        try await stage.press("Redeem Code")
        try await eventually("The sheet is not registered") { stage.isModalOpen }
        stage.store.held.unlock = .owned
        await stage.lock.refresh()
        try await stage.eventuallyShows(State.unlocked.title)
        try await stage.expectModalStaysOpen()
        #expect(stage.environment.lockScreen != nil)

        stage.environment.isCodeSheetOverLockScreen = false
        #expect(stage.environment.lockScreen == nil)
    }

    /// The sheet is registered as long as it is open. It closes when the view that it hangs on goes.
    @Test
    func theSheetForACodeStaysWhenTheButtonsStandAnew() async throws {
        let stage = try await LockStage(.ended)
        defer { stage.close() }
        try await stage.press("Redeem Code")
        try await eventually("The sheet is not registered") { stage.isModalOpen }
        #expect(try stage.top(of: "Redeem Code") == stage.top(of: "Not Now"))
        stage.window.setWidth(250)
        try await eventually("The buttons stay beside one another") {
            try stage.top(of: "Redeem Code") != stage.top(of: "Not Now")
        }
        try await stage.expectModalStaysOpen()
    }

    @Test
    func theSheetForACodeOfSettingsStaysWhenReadingIsUnlocked() async throws {
        let stage = try await LockStage(.ended, view: .section)
        defer { stage.close() }
        try await stage.press("Redeem Code")
        try await eventually("The sheet is not registered") { stage.isModalOpen }
        stage.store.held.unlock = .owned
        await stage.lock.refresh()
        try await stage.eventuallyShows([State.unlocked.settingsHeader] + State.unlocked.settingsLines)
        try await stage.expectModalStaysOpen()
    }

    @Test(arguments: [nil, State.ended, .unlocked])
    func onlyACopyForSaleHasTheSheetForACode(state: State?) async throws {
        let stage = try await LockStage(state, view: .section)
        defer { stage.close() }
        try await stage.eventuallyShows(LockStage.rowBelow)
        stage.redemption.isPresented = true
        if state == nil {
            for _ in 0..<20 {
                #expect(!stage.isModalOpen)
                try await Task.sleep(for: .milliseconds(20))
            }
        } else {
            try await eventually("The sheet is not registered") { stage.isModalOpen }
        }
    }

    // MARK: The time

    @Test(arguments: [LockStage.Content.screen, .section])
    fileprivate func theDaysLeftAreCountedAnewWhenTheAppComesBack(view: LockStage.Content) async throws {
        let stage = try await LockStage(.sevenDays, view: view)
        defer { stage.close() }
        let offer = view == .screen ? "" : ". Unlock once for $1.23 to keep reading."
        try await stage.eventuallyShows("7 days left in your trial" + offer)
        try await stage.leaveAndComeBack(at: began + 5 * day)
        try await stage.eventuallyShows("2 days left in your trial" + offer)
        try await stage.leaveAndComeBack(at: began + 7 * day)
        try await stage.eventuallyShows(view == .screen ? State.ended.title : State.ended.settingsLines[0])
    }
}

#if canImport(UIKit)
/// What only UIKit can show: the sizes of a phone, Settings, and which sheet stands where.
extension ReadingLockViewTests {
    @Test(arguments: [State.notStarted, .ended], [String?.none, "$1.23"])
    func atTheLargestTextEveryButtonCanBeReached(state: State, price: String?) async throws {
        let stage = try await LockStage(
            state, price: price, size: CGSize(width: 375, height: 667), textSize: .accessibility5
        )
        defer { stage.close() }
        let titles = (price == nil ? ["Try Again"] : state.purchaseButtons) + Self.otherButtons
        try await eventually("Not all the buttons are there") { stage.enabledButtons == titles }
        let scroll = try #require(stage.window.first(UIScrollView.self))
        let screen = stage.window.window.bounds
        #expect(scroll.contentSize.width <= screen.width)
        // The drag indicator is there.
        #expect(scroll.convert(scroll.bounds, to: nil).minY >= stage.window.window.safeAreaInsets.top + 20)
        for title in titles {
            func frame() throws -> CGRect {
                try #require(stage.window.elements.first { $0.isButton && $0.label == title }).frame
            }
            scroll.scrollRectToVisible(scroll.convert(try frame(), from: nil), animated: false)
            stage.window.window.layoutIfNeeded()
            let place = try frame()
            #expect(screen.contains(place), "\(title): \(place)")
        }
    }

    enum Trouble: CaseIterable, Sendable { case none, noPrice, waiting, failed, failedDuringAWait, nothingToRestore }

    @Test(arguments: [State.notStarted, .lastDay, .ended], Trouble.allCases)
    func aPhoneInLandscapeHasRoomForAllOfIt(state: State, trouble: Trouble) async throws {
        // Lower than any phone, so that the content is as high as it has to be.
        let stage = try await LockStage(
            state, price: trouble == .noPrice ? nil : "$1.23", size: CGSize(width: 874, height: 200), heightClass: .compact
        )
        defer { stage.close() }
        switch trouble {
        case .none: try await stage.eventuallyShows("Unlock for $1.23")
        case .noPrice: try await stage.eventuallyShows("Try Again")
        case .waiting:
            stage.store.outcome = .success(.pending)
            try await stage.press("Unlock for $1.23")
            try await stage.eventuallyShows(ReadingLock.waitingNotice)
        case .failed:
            stage.store.outcome = .failure(StubStore.Failure())
            try await stage.press("Unlock for $1.23")
            try await stage.eventuallyShows("The purchase didn't go through. Try again.")
        case .failedDuringAWait:
            stage.store.outcome = .success(.pending)
            try await stage.press("Unlock for $1.23")
            try await stage.eventuallyShows(ReadingLock.waitingNotice)
            stage.store.outcome = .failure(StubStore.Failure())
            try await stage.press("Unlock for $1.23")
            try await stage.eventuallyShows("The purchase didn't go through. Try again.")
        case .nothingToRestore:
            try await stage.press("Restore Purchases")
            try await stage.eventuallyShows("No unlock was found for this Apple Account.")
        }
        let scroll = try #require(stage.window.first(UIScrollView.self))
        #expect(scroll.contentSize.height <= 381)
    }

    @Test
    func aNoticeInLandscapeKeepsAllItsLines() async throws {
        var heights: [CGFloat] = []
        for size in [Self.phoneInLandscape, CGSize(width: 874, height: 1000)] {
            let stage = try await LockStage(.notStarted, size: size, heightClass: .compact)
            defer { stage.close() }
            stage.store.outcome = .success(.pending)
            try await stage.press("Unlock for $1.23")
            try await stage.eventuallyShows(ReadingLock.waitingNotice)
            heights.append(try #require(stage.window.elements.first { $0.label == ReadingLock.waitingNotice }).frame.height.rounded())
        }
        #expect(heights[0] == heights[1])
    }

    @Test(arguments: [
        ("Start 7-Day Trial", .screen), ("Unlock for $1.23", .screen), ("Restore Purchases", .screen),
        ("Restore Purchases", .section),
    ] as [(String, LockStage.Content)])
    fileprivate func whatIsUnderWayTurnsAndMovesNothing(button: String, view: LockStage.Content) async throws {
        let stage = try await LockStage(.notStarted, view: view)
        defer { stage.close() }
        try await stage.eventuallyShows(button)
        func places() -> [[CGFloat]] {
            stage.window.elements.map { [$0.frame.minX.rounded(), $0.frame.minY.rounded(), $0.frame.maxY.rounded()] }
        }
        if view == .screen { try await stage.eventuallyShows("Unlock for $1.23") }
        let before = places()
        #expect(stage.window.first(UIActivityIndicatorView.self) == nil)
        stage.store.holdsPurchases = true
        stage.store.outcome = .success(.cancelled)
        stage.store.holdsRestores = true
        stage.store.restoreCancels = true
        try await stage.press(button)
        try await eventually("Nothing turns") { stage.window.first(UIActivityIndicatorView.self) != nil }
        #expect(stage.value(of: button) == "In progress")
        #expect(places() == before)
        stage.store.finishBuying()
        stage.store.finishRestoring()
        try await eventually("It goes on turning") { stage.window.first(UIActivityIndicatorView.self) == nil }
        #expect(stage.value(of: button) == "")
    }

    @Test(arguments: [nil, State.ended, .unlocked])
    func settingsHasTheSectionOnlyInACopyForSale(state: State?) async throws {
        // Taller than a phone: a form makes only the rows that fit.
        let stage = try await LockStage(state, view: .settings, size: CGSize(width: 402, height: 2400))
        defer { stage.close() }
        try await stage.eventuallyShows("Sources Connected, 0")
        // Changes once the price has come.
        if let state { try await stage.eventuallyShows(state.settingsLines[0]) }
        let headers = ["Trial and Unlock", "Lifetime Pass"]
        let lines = (state ?? .ended).settingsLines + headers
        // UIKit lists a section's heading after the rows of all of them.
        #expect(stage.labels.filter(lines.contains) == (state.map { $0.settingsLines + [$0.settingsHeader] } ?? []))
    }

    /// VoiceOver does not read the bar, so this looks for the view itself.
    @Test(arguments: State.allCases)
    func theSectionHasABarOfTheTimeUsedDuringTheTrial(state: State) async throws {
        let stage = try await LockStage(state, view: .section)
        defer { stage.close() }
        try await stage.eventuallyShows([state.settingsHeader] + state.settingsLines)
        let bar = stage.window.first(UIProgressView.self)
        switch state {
        case .sevenDays: #expect(try #require(bar).progress == 0)
        case .lastDay: #expect(try abs(#require(bar).progress - 6 / 7) < 0.001)
        case .notStarted, .ended, .unlocked: #expect(bar == nil)
        }
    }

    /// A color that is set on a row alone leaves the others plain.
    @Test(arguments: [LockStage.Content.settings, .sources])
    fileprivate func everyRowOfTheOfferHasItsTint(view: LockStage.Content) async throws {
        let stage = try await LockStage(.notStarted, view: view, size: Self.tallScreen)
        defer { stage.close() }
        var rows = State.notStarted.introduction(price: "$1.23") + ["Learn More"]
        if view == .settings {
            try await stage.press("Restore Purchases")
            // Not the row of the card: its button of glass leaves it black in a picture that no screen draws.
            rows = ["Restore Purchases", "Redeem Code", "No unlock was found for this Apple Account."]
        }
        try await stage.eventuallyShows(rows[0])
        try await stage.eventuallyShows(try #require(rows.last))
        func channels(_ color: UIColor) -> [CGFloat] {
            var (red, green, blue): (CGFloat, CGFloat, CGFloat) = (0, 0, 0)
            color.resolvedColor(with: stage.window.window.traitCollection).getRed(&red, green: &green, blue: &blue, alpha: nil)
            return [red, green, blue]
        }
        let tint = channels(UIColor(TaiyakuTheme.offerSurface))
        for row in rows {
            let frame = try Self.frame(of: row, on: stage)
            // Beside the words and the button, and inside the section.
            let color = channels(try #require(stage.window.color(at: CGPoint(x: 24, y: frame.midY))))
            #expect(zip(color, tint).allSatisfy { abs($0 - $1) < 0.02 }, "\(row): \(color), not \(tint)")
        }
    }

    @Test(arguments: [State.notStarted, .lastDay, .ended], ["$1.23", "1,23 €"])
    func nothingMovesInSettingsWhenThePriceComes(state: State, price: String) async throws {
        // At some of these widths the line with the price takes another number of lines.
        for width in stride(from: 240, through: 480, by: 20) {
            let stage = try await LockStage(
                state, view: .settings, price: price, size: CGSize(width: width, height: 1200), holdsPrices: true
            )
            defer { stage.close() }
            try await stage.eventuallyShows("\(state.title). \(try #require(state.settingsOffer(price: nil)))")
            try await eventually("The price is not asked for") { stage.store.prices == 1 }
            func places() throws -> [CGFloat] {
                // Not the words, whose frame is only as high as what they show.
                try [state.settingsButton, "Restore Purchases"].map { try Self.frame(of: $0, on: stage).maxY.rounded() }
            }
            let before = try places()
            stage.store.finishPricing()
            try await stage.eventuallyShows("\(state.title). \(try #require(state.settingsOffer(price: price)))")
            let after = try places()
            #expect(after == before, "At a width of \(width): \(before), then \(after)")
        }
    }

    /// On the tint of the card, of the section in Sources and of the one in Settings, also where the system raises a surface.
    @Test(arguments: [UIUserInterfaceStyle.light, .dark], [UIUserInterfaceLevel.base, .elevated])
    func theWordsOfAnOfferStandOutFromTheirTint(style: UIUserInterfaceStyle, level: UIUserInterfaceLevel) {
        let traits = UITraitCollection { $0.userInterfaceStyle = style; $0.userInterfaceLevel = level }
        func channels(_ color: Color) -> (color: [CGFloat], alpha: CGFloat) {
            var (red, green, blue, alpha): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
            UIColor(color).resolvedColor(with: traits).getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return ([red, green, blue], alpha)
        }
        func luminance(_ color: [CGFloat]) -> CGFloat {
            zip(color, [0.2126, 0.7152, 0.0722]).reduce(0) { sum, part in
                sum + part.1 * (part.0 <= 0.04045 ? part.0 / 12.92 : pow((part.0 + 0.055) / 1.055, 2.4))
            }
        }
        let tint = channels(TaiyakuTheme.offerSurface).color
        for text in [Color.primary, TaiyakuTheme.offerDetail, TaiyakuTheme.offerLink] {
            let (color, alpha) = channels(text)
            let seen = zip(color, tint).map { $0 * alpha + $1 * (1 - alpha) }
            let lights = [luminance(seen), luminance(tint)].sorted()
            let contrast = (lights[1] + 0.05) / (lights[0] + 0.05)
            #expect(contrast >= 4.5, "\(text) has \(contrast)")
        }
    }

    /// The headings that are on screen, from top to bottom.
    private static func headings(on stage: LockStage) -> [String] {
        let all = ["Trial and Unlock", "Lifetime Pass", "Reader Defaults", "Storage & Cache", "About"]
        return stage.window.elements.filter { all.contains($0.label) }.sorted { $0.frame.minY < $1.frame.minY }.map(\.label)
    }

    private static func headings(_ section: String, isNearEnd: Bool) -> [String] {
        isNearEnd
            ? ["Reader Defaults", "Storage & Cache", section, "About"]
            : [section, "Reader Defaults", "Storage & Cache", "About"]
    }

    private static let tallScreen = CGSize(width: 402, height: 2400)

    @Test(arguments: State.allCases)
    func theSectionIsTheFirstUntilTheUnlockIsOwned(state: State) async throws {
        let stage = try await LockStage(state, view: .settings, size: Self.tallScreen)
        defer { stage.close() }
        let expected = Self.headings(state.settingsHeader, isNearEnd: state == .unlocked)
        try await eventually("The headings are others") { Self.headings(on: stage) == expected }
    }

    /// Whoever pays, restores or redeems in Settings reads the outcome where they are looking. The tab view of the iPhone
    /// keeps Settings while another tab is shown.
    @Test(arguments: [false, true])
    func theSectionMovesOnlyWhileSettingsIsAway(isRefund: Bool) async throws {
        // Without a screen to draw on, the change of tabs would never end its animation.
        UIView.setAnimationsEnabled(false)
        defer { UIView.setAnimationsEnabled(true) }
        let stage = try await LockStage(isRefund ? .unlocked : .ended, view: .settingsTab, size: Self.tallScreen)
        defer { stage.close() }
        let (before, after) = isRefund ? ("Lifetime Pass", "Trial and Unlock") : ("Trial and Unlock", "Lifetime Pass")
        try await eventually("The section is not where it belongs") {
            Self.headings(on: stage) == Self.headings(before, isNearEnd: isRefund)
        }
        stage.store.held.unlock = isRefund ? .revoked : .owned
        await stage.lock.refresh()
        try await eventually("The section does not change in its place") {
            Self.headings(on: stage) == Self.headings(after, isNearEnd: isRefund)
        }
        if !isRefund { try await stage.eventuallyShows(State.unlocked.settingsLines[0]) }

        stage.shown.isContentGone = true
        try await eventually("Settings stays") {
            Self.headings(on: stage).isEmpty && stage.labels.contains(LockStage.elsewhere)
        }
        stage.shown.isContentGone = false
        try await eventually("The section is where it was") {
            Self.headings(on: stage) == Self.headings(after, isNearEnd: !isRefund)
        }
    }

    /// The sheet and the message hang behind the form, not on the rows, which change with the state.
    @Test
    func theSheetForACodeAndTheMessageOfSettingsOutlastAPurchaseAndARefund() async throws {
        let stage = try await LockStage(.ended, view: .settings, size: Self.tallScreen)
        defer { stage.close() }
        try await stage.press("Redeem Code")
        try await eventually("The sheet is not registered") { stage.isModalOpen }
        stage.store.held.unlock = .owned
        await stage.lock.refresh()
        try await stage.eventuallyShows("Lifetime Pass")
        try await stage.expectModalStaysOpen()

        await stage.lock.didRedeemCode(.failure(StubStore.Failure()))
        let message = "The code couldn't be redeemed. Try again."
        #expect(stage.lock.message == message)
        stage.store.held.unlock = .revoked
        await stage.lock.refresh()
        try await stage.eventuallyShows("Trial and Unlock")
        try await stage.eventuallyShows(message)
        try await stage.expectModalStaysOpen()
        #expect(stage.lock.message == message)
    }

    // MARK: The screens of a person without sources

    private static func invitation(_ view: LockStage.Content) -> (explanation: String, button: String) {
        view == .library
            ? (
                "Connect a Taiyaku server, Komga/Stump OPDS catalog, or import local CBZ & EPUB files to start reading.",
                "Add a Source"
            )
            : (
                "Add your Taiyaku server, connect a Komga or Stump OPDS catalog, or import local CBZ or EPUB archives.",
                "Add Taiyaku Server"
            )
    }

    private static func frame(of label: String, on stage: LockStage) throws -> CGRect {
        try #require(stage.window.elements.first { $0.label.hasPrefix(label) }, "No \(label)").frame
    }

    @Test(arguments: [LockStage.Content.library, .sources], [State.notStarted, .ended])
    fileprivate func theIntroductionStandsBeforeTheWayToAddASource(view: LockStage.Content, state: State) async throws {
        let stage = try await LockStage(state, view: view)
        defer { stage.close() }
        let lines = state.introduction(price: "$1.23")
        try await stage.eventuallyShows(lines[0])
        let (explanation, button) = Self.invitation(view)
        // The Library's message has a title of its own, which the card stands before too.
        let title = view == .library ? ["Your Library is Empty"] : []
        let order = lines + ["Learn More"] + title + [explanation, button]
        let places = try order.map { try Self.frame(of: $0, on: stage) }
        for (above, below) in zip(places, places.dropFirst()) {
            #expect(above.maxY <= below.minY + 1)
        }
        // VoiceOver can go another way than from top to bottom.
        let labels = stage.labels
        let turns = try order.map { part in try #require(labels.firstIndex { $0.hasPrefix(part) }, "No \(part)") }
        #expect(turns == turns.sorted(), "\(labels)")
        // In Sources it is a section by itself, before the one that explains and the one that adds.
        if view == .sources { #expect(stage.window.first(UICollectionView.self)?.numberOfSections == 3) }
        try await stage.press("Learn More")
        #expect(stage.environment.lockScreen != nil)
    }

    /// The two are one group in the middle of the Library, however high the screen is.
    @Test(arguments: [State.notStarted, .ended])
    func theIntroductionStandsJustAboveTheMessageOfTheLibrary(state: State) async throws {
        var heights: [CGFloat] = []
        // Both are higher than a phone's screen. Neither is higher than a large iPad's: a window that reaches past
        // the screen can have another safe area, which would move the middle.
        for height in [1000, 1200] as [CGFloat] {
            let stage = try await LockStage(state, view: .library, size: CGSize(width: 402, height: height))
            defer { stage.close() }
            try await stage.eventuallyShows(state.introduction(price: "$1.23")[0])
            // The picture belongs to the title. The gap has the system's own space above that picture in it, so the
            // upper bound is wide: a card apart from the message leaves several hundred points.
            let message = try Self.frame(of: "Your Library is Empty", on: stage)
            let gap = try message.minY - Self.frame(of: "Learn More", on: stage).maxY
            #expect((20...150).contains(gap), "\(gap)")
            heights.append(message.minY)
        }
        #expect(abs(heights[1] - heights[0] - 100) < 1, "\(heights)")
    }

    /// The message of an empty Library is for its first page, and so is the introduction above it.
    @Test(arguments: [State.notStarted, .ended])
    func theSavedSeriesOfASourceHaveNoIntroduction(state: State) async throws {
        let stage = try await LockStage(state, view: .savedSeries)
        defer { stage.close() }
        let library = "Your Library is Empty"
        try await eventually("The page is not drawn") {
            stage.labels.contains("No Items Yet") || stage.labels.contains(library)
        }
        #expect(!stage.labels.contains(library))
        #expect(!stage.labels.contains("Learn More"))
        // The price may not have come yet.
        for price in [nil, "$1.23"] {
            #expect(!stage.labels.contains(state.introduction(price: price)[0]))
        }
    }

    @Test(arguments: [LockStage.Content.library, .sources], [State.notStarted, .ended])
    fileprivate func nothingMovesWhenThePriceComes(view: LockStage.Content, state: State) async throws {
        // At some of these widths the line with the price is shorter by a line of text.
        for width in stride(from: 320, through: 640, by: 20) {
            let stage = try await LockStage(
                state, view: view, size: CGSize(width: width, height: 1200), holdsPrices: true
            )
            defer { stage.close() }
            try await stage.eventuallyShows(state.introduction(price: nil)[0])
            try await eventually("The price is not asked for") { stage.store.prices == 1 }
            let (explanation, button) = Self.invitation(view)
            func places() throws -> [CGFloat] {
                try [explanation, "Learn More", button].map { try Self.frame(of: $0, on: stage).minY.rounded() }
            }
            let before = try places()
            stage.store.finishPricing()
            try await stage.eventuallyShows(state.introduction(price: "$1.23")[0])
            #expect(try places() == before, "At a width of \(width)")
        }
    }

    @Test(arguments: [LockStage.Content.library, .sources], [nil, State.sevenDays, .unlocked])
    fileprivate func withoutAnOfferTheScreenOnlyInvites(view: LockStage.Content, state: State?) async throws {
        let stage = try await LockStage(state, view: view, size: CGSize(width: 402, height: 1200))
        defer { stage.close() }
        let (explanation, button) = Self.invitation(view)
        try await stage.eventuallyShows(explanation)
        #expect(stage.labels.contains { $0.hasPrefix(button) })
        #expect(!stage.labels.contains("Learn More"))
        #expect(!stage.labels.contains { $0.contains("trial") || $0.contains("Free for") })
        // A copy that is not for sale has no store to ask.
        if state != nil { #expect(stage.store.prices == 0) }
        if view == .library {
            #expect(stage.window.first(UIScrollView.self) == nil)
        } else {
            #expect(stage.window.first(UICollectionView.self)?.numberOfSections == 2)
        }
    }

    @Test(arguments: [LockStage.Content.library, .sources])
    fileprivate func aPersonWithASourceHasNoIntroduction(view: LockStage.Content) async throws {
        let stage = try await LockStage(.notStarted, view: view)
        defer { stage.close() }
        try await stage.eventuallyShows("Learn More")
        try stage.environment.catalogStore.upsertSources([
            Source(id: "s", kind: .taiyaku, name: "Shelf", baseURL: try #require(URL(string: "https://shelf.example.com"))),
        ])
        stage.environment.reloadFromStore()
        try await eventually("The introduction stays") {
            !stage.labels.isEmpty && !stage.labels.contains("Learn More")
        }
    }

    private nonisolated static let smallPhoneInLandscape = CGSize(width: 667, height: 375)

    /// A small phone with the largest text, and a phone in landscape.
    @Test(arguments: [State.notStarted, .ended], [
        (CGSize(width: 375, height: 667), DynamicTypeSize.accessibility5),
        (smallPhoneInLandscape, .large),
        (smallPhoneInLandscape, .accessibility5),
    ])
    func theLibraryScrollsToItsButton(state: State, screen: (size: CGSize, text: DynamicTypeSize)) async throws {
        let heightClass: UserInterfaceSizeClass = screen.size == Self.smallPhoneInLandscape ? .compact : .regular
        let stage = try await LockStage(
            state, view: .library, size: screen.size, textSize: screen.text, heightClass: heightClass
        )
        defer { stage.close() }
        // Of the same width, and high enough for every line of text.
        let tall = try await LockStage(
            state, view: .library, size: CGSize(width: screen.size.width, height: 4000), textSize: screen.text,
            heightClass: heightClass
        )
        defer { tall.close() }
        let (explanation, button) = Self.invitation(.library)
        let texts = ["Your Library is Empty", explanation] + state.introduction(price: "$1.23")
        try await stage.eventuallyShows(texts[2])
        try await tall.eventuallyShows(texts[2])
        // There is none where everything fits, as the shortest text does on an iPad.
        let scroll = stage.window.first(UIScrollView.self)
        #expect((scroll?.contentSize.width ?? 0) <= screen.size.width)
        // A frame can miss a whole number by the last digit.
        let bounds = stage.window.window.bounds.insetBy(dx: -1, dy: -1)
        for label in texts + ["Learn More", button] {
            let height = try Self.frame(of: label, on: stage).height
            #expect(try abs(height - Self.frame(of: label, on: tall).height) < 1, "\(label) gives up lines")
            if let scroll {
                let frame = scroll.convert(try Self.frame(of: label, on: stage), from: nil)
                scroll.scrollRectToVisible(frame, animated: false)
                stage.window.window.layoutIfNeeded()
            }
            let place = try Self.frame(of: label, on: stage)
            let bars = scroll.map { $0.adjustedContentInset.top + $0.adjustedContentInset.bottom } ?? 0
            let isHigherThanItsRoom = texts.contains(label) && height > bounds.height - bars
            #expect(isHigherThanItsRoom || bounds.contains(place), "\(label): \(place), bars of \(bars)")
        }
    }

    private static func libraryWindow(
        _ environment: AppEnvironment, height: CGFloat, textSize: UIContentSizeCategory
    ) async throws -> TestWindow {
        let window = try TestWindow(
            RootNavigationView(environment: environment), size: CGSize(width: 375, height: height), textSize: textSize
        )
        try await eventually("No button at a height of \(height)") { addASource(in: window) != nil }
        return window
    }

    private static func addASource(in window: TestWindow) -> CGRect? {
        window.elements.first { $0.isButton && $0.label == "Add a Source" }?.frame
    }

    /// The highest of all windows, to 5 points, in which the empty Library scrolls.
    private static func highestThatScrolls(_ environment: AppEnvironment, textSize: UIContentSizeCategory) async throws -> CGFloat {
        var (scrolls, fits): (CGFloat, CGFloat) = (500, 1140)
        while fits - scrolls > 5 {
            let height = (scrolls + fits) / 2
            let window = try await libraryWindow(environment, height: height, textSize: textSize)
            if window.first(UIScrollView.self) == nil { fits = height } else { scrolls = height }
            window.close()
        }
        return scrolls
    }

    /// Pulls past the end by more than the title of the screen gives up, as a finger can, and lets go.
    private static func pull(_ scroll: UIScrollView, in window: TestWindow) async throws {
        let largeTitle = scroll.adjustedContentInset.top
        var isTitleSmall = false
        for distance in Array(stride(from: 0, through: 120, by: 10)) + [0, 0] {
            let end = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height
            scroll.contentOffset.y = max(end, -scroll.adjustedContentInset.top) + CGFloat(distance)
            window.window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(5))
            isTitleSmall = isTitleSmall || scroll.adjustedContentInset.top < largeTitle - 30
        }
        #expect(isTitleSmall, "The pull does nothing")
    }

    /// A pull makes the title of the screen small, which gives the content more room. If the scroll view went when the
    /// content then fits, the title could grow back and leave the button under the tab bar. So this goes through the heights
    /// at which that is possible, in the whole app, with the bars that it has.
    @Test(arguments: [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityMedium])
    func aPullNeverTakesTheScrollViewOfTheLibraryAway(textSize: UIContentSizeCategory) async throws {
        let environment = try Self.lockedApp()
        await environment.readingLock.loadOffer()
        let highest = try await Self.highestThatScrolls(environment, textSize: textSize)
        for lower in stride(from: 0, through: 60, by: 10) {
            let height = highest - CGFloat(lower)
            let window = try await Self.libraryWindow(environment, height: height, textSize: textSize)
            defer { window.close() }
            let scroll = try #require(window.first(UIScrollView.self))
            try await Self.pull(scroll, in: window)
            #expect(window.first(UIScrollView.self) === scroll, "Another one at a height of \(height)")
            let bottom = height - scroll.adjustedContentInset.bottom
            #expect(try #require(Self.addASource(in: window)).maxY <= bottom + 1, "Under the bar at a height of \(height)")
        }
    }

    /// The scroll view that a pull must not take away goes when another size of text makes it needless, and is as steady as
    /// before when it is still needed.
    @Test
    func theLibraryScrollsAnewForAnotherSizeOfText() async throws {
        let environment = try Self.lockedApp()
        await environment.readingLock.loadOffer()
        let height = try await Self.highestThatScrolls(environment, textSize: .medium)
        let window = try await Self.libraryWindow(environment, height: height, textSize: .accessibilityLarge)
        defer { window.close() }
        #expect(window.first(UIScrollView.self) != nil)

        window.window.traitOverrides.preferredContentSizeCategory = .medium
        try await eventually("The text keeps its size") { (Self.addASource(in: window)?.height ?? 100) < 50 }
        let scroll = try #require(window.first(UIScrollView.self))
        try await Self.pull(scroll, in: window)
        #expect(window.first(UIScrollView.self) === scroll)

        window.window.traitOverrides.preferredContentSizeCategory = .extraSmall
        try await eventually("The scroll view stays") {
            Self.addASource(in: window) != nil && window.first(UIScrollView.self) == nil
        }
    }

    /// As on a phone that is turned, or in a window of the iPad.
    @Test
    func theLibraryStopsScrollingWhereItIsWideEnough() async throws {
        let environment = try Self.lockedApp()
        await environment.readingLock.loadOffer()
        let height = try await Self.highestThatScrolls(environment, textSize: .large)
        let window = try await Self.libraryWindow(environment, height: height, textSize: .large)
        defer { window.close() }
        #expect(window.first(UIScrollView.self) != nil)
        window.setWidth(700)
        try await eventually("The scroll view stays") {
            Self.addASource(in: window) != nil && window.first(UIScrollView.self) == nil
        }
    }

    /// As when the keyboard goes, or when a window of the iPad is made higher again.
    @Test
    func theLibraryStopsScrollingWhereItIsHighEnoughAgain() async throws {
        let environment = try Self.lockedApp()
        await environment.readingLock.loadOffer()
        let highest = try await Self.highestThatScrolls(environment, textSize: .large)
        let window = try await Self.libraryWindow(environment, height: highest + 60, textSize: .large)
        defer { window.close() }
        #expect(window.first(UIScrollView.self) == nil)
        window.setHeight(highest - 60)
        try await eventually("No scroll view") { window.first(UIScrollView.self) != nil }
        window.setHeight(highest + 60)
        try await eventually("The scroll view stays") {
            Self.addASource(in: window) != nil && window.first(UIScrollView.self) == nil
        }
    }

    /// While a search closes, the keyboard is gone and the title is still small: the content fits, but not for long.
    @Test
    func theLibraryKeepsItsScrollViewWhileItsTitleIsSmall() async throws {
        let environment = try Self.lockedApp()
        await environment.readingLock.loadOffer()
        let height = try await Self.highestThatScrolls(environment, textSize: .large) - 30
        let window = try await Self.libraryWindow(environment, height: height - 10, textSize: .large)
        defer { window.close() }
        let scroll = try #require(window.first(UIScrollView.self))
        let largeTitle = scroll.adjustedContentInset.top
        scroll.contentOffset.y = scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height + 80
        try await eventually("The title stays large") { scroll.adjustedContentInset.top < largeTitle - 30 }
        window.setHeight(height)
        window.window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))
        #expect(window.first(UIScrollView.self) === scroll)
    }

    /// A form drops the rows that are out of sight, and the sheet must not go with them.
    @Test
    func theSheetForACodeOfSettingsNeedsNoRowInSight() async throws {
        let stage = try await LockStage(
            .ended, view: .settings, size: CGSize(width: 667, height: 375), textSize: .accessibility5
        )
        defer { stage.close() }
        // With the price, which is part of what is looked for below.
        try await stage.eventuallyShows(State.ended.settingsLines[0])
        let form = try #require(stage.window.first(UICollectionView.self))
        func isInSight(_ label: String) -> Bool {
            stage.window.elements.contains { $0.label == label && $0.frame.intersects(stage.window.window.bounds) }
        }
        func scroll(to y: CGFloat) {
            form.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            stage.window.window.layoutIfNeeded()
        }
        try await eventually("The button does not come into sight without the status") {
            if isInSight("Redeem Code"), !isInSight(State.ended.settingsLines[0]) { return true }
            scroll(to: min(form.contentOffset.y + 60, form.contentSize.height - form.bounds.height))
            return false
        }
        try await stage.press("Redeem Code")
        try await eventually("The sheet is not registered") { stage.isModalOpen }

        // Every row of the section comes and goes.
        let place = form.contentOffset.y
        for y in [0, place, form.contentSize.height - form.bounds.height] {
            scroll(to: y)
            try await stage.expectModalStaysOpen()
        }
        #expect(!isInSight("Redeem Code"))
    }

    private static func lockedApp(store: StubStore = StubStore()) throws -> AppEnvironment {
        let defaults = EphemeralUserDefaults().defaults
        return AppEnvironment(
            database: try DatabaseManager.inMemory(), userDefaults: defaults,
            readingLock: ReadingLock(store: store, userDefaults: defaults)
        )
    }

    @Test
    func theRootShowsTheScreenInPlaceOfALockedBook() async throws {
        let environment = try Self.lockedApp()
        environment.openReader(volume: Self.volume)
        let window = try TestWindow(RootNavigationView(environment: environment))
        defer { window.close() }
        try await eventually("The screen does not come") {
            window.presentedElements.contains { $0.label == State.notStarted.title }
        }
    }

    /// Without an app UIKit never brings a sheet all the way up, so a test here cannot follow it further.
    @Test
    func theRootWaitsForTheEditionPickerAndThenRegistersTheScreen() async throws {
        let environment = try Self.lockedApp()
        let window = try TestWindow(RootNavigationView(environment: environment))
        defer { window.close() }
        try await eventually("The app does not come up") { !window.elements.isEmpty }
        let picker = UUID()
        environment.registerChildModal(picker)
        environment.openReader(volume: Self.volume)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!window.isAnythingPresented)

        environment.unregisterChildModal(picker)
        try await eventually("The screen does not come") { window.isAnythingPresented }
        #expect(environment.activeChildModalIDs.count == 1)
    }

    @Test(arguments: [false, true])
    func aScreenThatGoesBeforeItAppearedLeavesNothingRegistered(isLink: Bool) async throws {
        let store = StubStore()
        let environment = try Self.lockedApp(store: store)
        let window = try TestWindow(RootNavigationView(environment: environment))
        defer { window.close() }
        try await eventually("The app does not come up") { !window.elements.isEmpty }
        environment.openReader(volume: Self.volume)
        try await eventually("The screen is not registered") { environment.activeChildModalIDs.count == 1 }
        try await Task.sleep(for: .milliseconds(100))
        // Whether the screen has appeared by now differs from run to run. This takes it back.
        environment.didDismissLockScreen()
        if isLink {
            let link = "taiyaku://connect?url=https%3A%2F%2Ftaiyaku.example.com&key=tyk_secret123"
            #expect(environment.handleIncomingURL(try #require(URL(string: link))))
        } else {
            store.held.unlock = .owned
            await environment.readingLock.refresh()
        }
        try await eventually("The screen stays registered") { environment.activeChildModalIDs.isEmpty }
        #expect((environment.pendingConnectRequest != nil) == isLink)
        #expect((environment.activeReaderSession != nil) == !isLink)
    }
}
#endif

/// The lock screen or the section of Settings in a window, over a store and a clock that a test sets.
@MainActor
private final class LockStage {
    enum Content: Sendable { case screen, section, settings, settingsTab, introduction, introductionAndSection, library, savedSeries, sources }

    final class Clock {
        var now: Date
        init(_ now: Date) { self.now = now }
    }

    @Observable
    final class Phase {
        var now = ScenePhase.active
        /// What the views have been told last.
        @ObservationIgnored var drawn = ScenePhase.active
    }

    /// Whether Settings asks for the sheet for a code.
    @Observable
    final class Redemption {
        var isPresented = false
    }

    @Observable
    final class Shown {
        var isContentGone = false
    }

    private struct Root: View {
        let content: Content
        let shown: Shown
        let phase: Phase
        let textSize: DynamicTypeSize
        let heightClass: UserInterfaceSizeClass?
        let environment: AppEnvironment
        @Bindable var redemption: Redemption

        var body: some View {
            // Not in `onChange`, whose actions wait for a window that somebody sees.
            let _ = phase.drawn = phase.now
            Group {
                switch content {
                case .settingsTab:
                    #if canImport(UIKit)
                    TabView(selection: Bindable(shown).isContentGone) {
                        NavigationStack { SettingsView() }.tag(false)
                        Text(LockStage.elsewhere).tag(true)
                    }
                    #else
                    EmptyView()
                    #endif
                case _ where shown.isContentGone: Text(LockStage.elsewhere)
                case .screen: ReadingLockView()
                case .section:
                    Form {
                        ReadingLockSettingsSection(isRedeemingCode: $redemption.isPresented)
                        Text(LockStage.rowBelow)
                    }
                    .formStyle(.grouped)
                    .servesReadingLockSection(isRedeemingCode: $redemption.isPresented, environment: environment)
                case .introduction:
                    VStack {
                        ReadingLockIntroduction()
                        Text(LockStage.rowBelow)
                    }
                case .introductionAndSection:
                    VStack {
                        ReadingLockIntroduction()
                        Form { ReadingLockSettingsSection(isRedeemingCode: $redemption.isPresented) }
                            .formStyle(.grouped)
                    }
                case .settings, .library, .savedSeries, .sources:
                    #if canImport(UIKit)
                    NavigationStack {
                        switch content {
                        case .library: LibraryView()
                        case .savedSeries: LibraryView(savedSeriesOf: "server")
                        case .sources: SourcesView()
                        default: SettingsView()
                        }
                    }
                    #else
                    EmptyView()
                    #endif
                }
            }
            .environment(\.dynamicTypeSize, textSize)
            .transformEnvironment(\.verticalSizeClass) { if let heightClass { $0 = heightClass } }
            .environment(\.scenePhase, phase.now)
            .environment(\.opensCodeSheet, false)
            .environment(environment)
        }
    }

    static let rowBelow = "About"
    private static let hasRowBelow: [Content] = [.section, .introduction]
    static let elsewhere = "Library"

    let store = StubStore()
    private let clock: Clock
    private let phase = Phase()
    let redemption = Redemption()
    let shown = Shown()
    let lock: ReadingLock
    let environment: AppEnvironment
    private let content: Content
    private let defaults = EphemeralUserDefaults()
    let window: TestWindow

    /// Without a state, the copy is not for sale. Without a `heightClass`, the window decides. What `isBoughtElsewhere` is
    /// known to the store alone when the view appears, and the book `waiting` was tapped before that.
    init(
        _ state: ReadingLockViewTests.State?, view: Content = .screen, price: String? = "$1.23",
        size: CGSize = TestWindow.size, textSize: DynamicTypeSize = .large,
        heightClass: UserInterfaceSizeClass? = nil, holdsPrices: Bool = false, isBoughtElsewhere: Bool = false,
        holdsNextAnswer: Bool = false, waiting: Volume? = nil
    ) async throws {
        let clock = Clock(state?.now ?? began)
        self.clock = clock
        content = view
        store.price = price
        store.holdsPrices = holdsPrices
        lock = state == nil
            ? .open : ReadingLock(store: store, userDefaults: defaults.defaults, now: { clock.now })
        store.held = StoreAnswer(trialBegan: state?.trialBegan, unlock: state == .unlocked ? .owned : .absent)
        await lock.refresh()
        environment = AppEnvironment(
            database: try DatabaseManager.inMemory(), userDefaults: defaults.defaults, readingLock: lock
        )
        if isBoughtElsewhere { store.held.unlock = .owned }
        store.holdsNextAnswer = holdsNextAnswer
        if let waiting {
            environment.openReader(volume: waiting)
            environment.didPresentLockScreen()
        }
        window = try TestWindow(
            Root(
                content: view, shown: shown, phase: phase, textSize: textSize, heightClass: heightClass, environment: environment,
                redemption: redemption
            ),
            size: size
        )
    }

    func close() { window.close() }

    var labels: [String] { window.elements.map(\.label).filter { !$0.isEmpty } }
    var enabledButtons: [String] { window.elements.filter { $0.isButton && $0.isEnabled }.map(\.label) }

    /// What VoiceOver says after the label.
    func value(of label: String) -> String? {
        window.elements.first { $0.label == label }?.value
    }

    /// These and nothing else, but for the row under the section or the introduction.
    func eventuallyShows(_ expected: [String], sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let expected = Set(expected + (Self.hasRowBelow.contains(content) && !shown.isContentGone ? [Self.rowBelow] : []))
        do {
            try await eventually("Something else is shown", sourceLocation: sourceLocation) { Set(labels) == expected }
        } catch {
            Issue.record("Shown: \(labels)", sourceLocation: sourceLocation)
            throw error
        }
    }

    func eventuallyShows(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("No \(label)", sourceLocation: sourceLocation) { labels.contains(label) }
    }

    /// Looks at the elements first, because nothing else draws a window on macOS that nobody sees.
    var isModalOpen: Bool { !labels.isEmpty && environment.activeChildModalIDs.count == 1 }

    func top(of label: String) throws -> CGFloat {
        try #require(window.elements.first { $0.isButton && $0.label == label }).frame.minY.rounded()
    }

    /// For longer than it takes to unregister a sheet that has closed.
    func expectModalStaysOpen(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let end = ContinuousClock.now + .milliseconds(600)
        while ContinuousClock.now < end, isModalOpen { try await Task.sleep(for: .milliseconds(20)) }
        #expect(isModalOpen, "The sheet has closed", sourceLocation: sourceLocation)
    }

    /// The app goes to the background, and the time there is `now` when it is back.
    func leaveAndComeBack(at now: Date) async throws {
        phase.now = .background
        // Nothing draws a window on macOS that nobody sees, but for a look at its elements.
        try await eventually("The app does not leave") { !labels.isEmpty && phase.drawn == .background }
        clock.now = now
        phase.now = .active
        try await eventually("The app does not come back") { !labels.isEmpty && phase.drawn == .active }
    }

    func press(_ label: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually("No button \(label)", sourceLocation: sourceLocation) { enabledButtons.contains(label) }
        try #require(window.elements.first { $0.isButton && $0.label == label }).press()
    }
}

/// A window whose content is read as VoiceOver reads it.
@MainActor
private final class TestWindow {
    static let size = CGSize(width: 402, height: 874)

    #if canImport(UIKit)
    let window: UIWindow

    /// Without a `textSize`, the device decides.
    init(_ root: some View, size: CGSize = TestWindow.size, textSize: UIContentSizeCategory? = nil) throws {
        automation = try AccessibilityAutomation()
        window = UIWindow(frame: CGRect(origin: .zero, size: size))
        if let textSize { window.traitOverrides.preferredContentSizeCategory = textSize }
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
    }

    var elements: [Element] {
        window.layoutIfNeeded()
        return Self.elements(in: window)
    }

    /// What is drawn there.
    func color(at point: CGPoint) -> UIColor? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.preferredRange = .standard
        window.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image {
            $0.cgContext.translateBy(x: -point.x, y: -point.y)
            window.layer.render(in: $0.cgContext)
        }
        guard let data = image.cgImage?.dataProvider?.data as Data?, data.count >= 4, let order = image.cgImage?.bitmapInfo else {
            return nil
        }
        let bytes = data.prefix(3).map { CGFloat($0) / 255 }
        return order.contains(.byteOrder32Little)
            ? UIColor(red: bytes[2], green: bytes[1], blue: bytes[0], alpha: 1)
            : UIColor(red: bytes[0], green: bytes[1], blue: bytes[2], alpha: 1)
    }

    /// SwiftUI's nodes, by the lists that they hold themselves. To UIKit the node of a `ScrollView` names a view in place
    /// of its content, and in a test without an app that view names nothing. A test that finds no element here fails,
    /// because each waits for one.
    private static func elements(in view: UIView) -> [Element] {
        // A form keeps the cells of rows that are gone, hidden, to use them again.
        func views(in view: UIView) -> [UIView] { view.isHidden ? [] : [view] + view.subviews.flatMap(views) }
        func elements(in node: NSObject) -> [NSObject] {
            guard !node.isAccessibilityElement else { return [node] }
            let mirrors = sequence(first: Mirror(reflecting: node), next: \.superclassMirror)
            return mirrors.lazy.compactMap { $0.descendant("children") as? [NSObject] }.first?.flatMap(elements) ?? []
        }
        return views(in: view).flatMap { $0.automationElements ?? [] }.compactMap { $0 as? NSObject }
            .flatMap(elements).map(Element.init)
    }

    /// Those of the sheet or cover over the window's own view.
    var presentedElements: [Element] {
        window.rootViewController?.presentedViewController.map { Self.elements(in: $0.view) } ?? []
    }

    var isAnythingPresented: Bool { window.rootViewController?.presentedViewController != nil }

    func first<Kind: UIView>(_ kind: Kind.Type) -> Kind? {
        func search(_ view: UIView) -> Kind? { (view as? Kind) ?? view.subviews.lazy.compactMap(search).first }
        return search(window)
    }

    func setWidth(_ width: CGFloat) { window.frame.size.width = width }

    func setHeight(_ height: CGFloat) { window.frame.size.height = height }

    func close() {
        window.isHidden = true
        window.rootViewController = nil
        automation.end()
    }
    #else
    private let window: NSWindow

    init(_ root: some View, size: CGSize = TestWindow.size) throws {
        automation = AccessibilityAutomation()
        window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: root)
        window.orderFrontRegardless()
    }

    var elements: [Element] {
        func leaves(of object: NSObject) -> [NSObject] {
            let children = object.value(forKey: "accessibilityChildren") as? [NSObject] ?? []
            return children.isEmpty ? [object] : children.flatMap(leaves)
        }
        return window.contentView.map { leaves(of: $0).map(Element.init) } ?? []
    }

    func setWidth(_ width: CGFloat) { window.setContentSize(CGSize(width: width, height: Self.size.height)) }

    func close() {
        window.close()
        automation.end()
    }
    #endif

    private let automation: AccessibilityAutomation

    @MainActor
    struct Element {
        let object: NSObject

        #if canImport(UIKit)
        var label: String { object.accessibilityLabel ?? "" }
        var value: String { object.accessibilityValue ?? "" }
        var isButton: Bool { object.accessibilityTraits.contains(.button) }
        var isEnabled: Bool { !object.accessibilityTraits.contains(.notEnabled) }
        var frame: CGRect { object.accessibilityFrame }

        func press() {
            let isPressed = object.accessibilityActivate()
            #expect(isPressed)
        }
        #else
        var label: String {
            ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].lazy
                .compactMap { object.value(forKey: $0) as? String }.first { !$0.isEmpty } ?? ""
        }
        var value: String { object.value(forKey: "accessibilityValue") as? String ?? "" }
        var isButton: Bool { object.value(forKey: "accessibilityRole") as? String == NSAccessibility.Role.button.rawValue }
        var isEnabled: Bool { object.value(forKey: "accessibilityEnabled") as? Bool ?? false }
        var frame: CGRect { object.value(forKey: "accessibilityFrame") as? CGRect ?? .zero }

        func press() { object.perform(NSSelectorFromString("accessibilityPerformPress")) }
        #endif
    }
}
