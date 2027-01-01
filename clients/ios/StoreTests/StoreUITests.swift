import StoreKit
import StoreKitTest
import XCTest

/// The trial and the unlock in Settings, against StoreKit's own test server. A build with TAIYAKU_APP_STORE=YES has all
/// tests but one, and any other build has that one alone.
@MainActor
final class StoreUITests: XCTestCase {
    private let app = XCUIApplication()

    #if APP_STORE_YES
    private static let trial = "taiyaku.trial.7day"
    private static let unlock = "taiyaku.unlock.lifetime"
    private static let day: TimeInterval = 24 * 60 * 60
    private static let failure = "The purchase didn't go through. Try again."
    private static let buy = "Unlock for $1.23"
    private static let pass = "You have a lifetime pass. Thank you!"
    private static let notStarted = "Try Taiyaku free for 7 days. Then $1.23 once. No subscription."
    /// For a change made outside the app. StoreKit's daemon fetches it at background priority, which a busy Mac can hold up
    /// for longer than the usual wait.
    private static let outsideChange: TimeInterval = 120

    /// The first launch installs the app, and the test server takes settings only for an app that is there.
    private static var isInstalled = false
    private var session: SKTestSession!

    override func setUp() async throws {
        if !Self.isInstalled {
            app.launch()
            Self.isInstalled = true
        }
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Taiyaku", withExtension: "storekit"))
        session = try SKTestSession(contentsOf: file)
        session.resetToDefaultState()
        session.clearTransactions()
        session.disableDialogs = true
    }

    func testTheTrialStarts() throws {
        launch(asNewInstall: true)
        try expect("Free for 7 days, then $1.23 once. No subscription.")
        try tap("Settings")
        try expect(Self.notStarted)
        try tap("Try Free or Unlock")
        try tap("Start 7-Day Trial")
        try expect("7 days left in your trial. Unlock once for $1.23 to keep reading.")
    }

    func testATrialOfEightDaysAgoHasEnded() async throws {
        try await session.buyProduct(
            identifier: Self.trial, options: [.purchaseDate(Date(timeIntervalSinceNow: -8 * Self.day))]
        )
        try openSection(asNewInstall: true)
        try expect("Your free trial has ended. Unlock reading once for $1.23.")
    }

    func testTheUnlockOutlastsARelaunchAndANewInstall() throws {
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expectPass()
        XCTAssertFalse(app.buttons["Restore Purchases"].exists)
        try openPass()
        try openPass(asNewInstall: true)
    }

    /// The only test that shows StoreKit's own sheet, which the lock screen has to be able to present.
    func testThePaymentSheetCancelsAndPays() throws {
        session.disableDialogs = false
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        try openSection(asNewInstall: true)
        try buyUnlock()
        try tap("Close", in: system)
        try expect(Self.buy, isEnabled: true)
        try expectNo(Self.failure)
        try tap(Self.buy)
        try tap("Purchase", in: system)
        try tap("OK", in: system)
        try expectPass()
    }

    func testAFailedPurchaseSaysSo() async throws {
        try await session.setSimulatedError(.generic(.unknown), forAPI: .purchase)
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expect(Self.failure)
        try expect(Self.buy, isEnabled: true)
    }

    func testACancellationThrownByStoreKitSaysNothing() async throws {
        try await session.setSimulatedError(.generic(.userCancelled), forAPI: .purchase)
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expectNo(Self.failure)
        try expect(Self.buy, isEnabled: true)
    }

    func testAskToBuyUnlocksOnApproval() throws {
        session.askToBuyEnabled = true
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expect("Waiting for approval. Reading unlocks by itself once the purchase is approved.")
        let asked = try XCTUnwrap(session.allTransactions().first { $0.pendingAskToBuyConfirmation })
        try session.approveAskToBuyTransaction(identifier: asked.identifier)
        try expectPass(timeout: Self.outsideChange)
    }

    /// Stands for a code redeemed in the App Store. The test server does not check the offer's name and makes an ordinary
    /// purchase of it, so this proves nothing about the offer in Taiyaku.storekit.
    func testAPurchaseFromOutsideTheAppUnlocks() async throws {
        try openSection(asNewInstall: true)
        try expect(Self.notStarted)
        try await session.buyProduct(identifier: Self.unlock, options: [.codeOffer(referenceName: "Free Unlock")])
        try expectPass(timeout: Self.outsideChange)
    }

    /// The simulator's sheet has no code to choose. It reports a cancellation as a success, so a missing message would say
    /// nothing here.
    func testTheCodeSheetOpensClosesAndOpensAgain() throws {
        try openSection(asNewInstall: true)
        for _ in 1...2 {
            try expect("Redeem Code", isEnabled: true)
            try tap("Redeem Code")
            try cancelCodeSheet()
        }
    }

    /// A code redeemed in the sheet can unlock while the sheet still shows its confirmation. The purchase from outside
    /// stands for it, as the simulator's sheet has no code to choose.
    func testTheLockScreenWaitsForItsCodeSheet() async throws {
        try openSection(asNewInstall: true)
        try tap("Try Free or Unlock")
        try expect(Self.buy, isEnabled: true)
        let redeem = app.buttons.matching(identifier: "Redeem Code").allElementsBoundByIndex.last(where: \.isHittable)
        try XCTUnwrap(redeem).tap()
        let cancel = codeSheet.buttons["Cancel"]
        try require(cancel.waitForExistence(timeout: 20), "no sheet for a code")

        try await session.buyProduct(identifier: Self.unlock)
        let isUnlocked = app.buttons[Self.buy].waitForNonExistence(timeout: Self.outsideChange)
        try require(isUnlocked, "the unlock does not arrive")
        // Longer than the sheet would take to go.
        try require(!cancel.waitForNonExistence(timeout: 5), "the sheet goes with the unlock")
        try require(app.buttons["Not Now"].exists, "the lock screen goes before its sheet")

        try cancelCodeSheet()
        try require(app.buttons["Not Now"].waitForNonExistence(timeout: 20), "the lock screen stays")
        try expectPass()
    }

    func testARefundLocksAgain() throws {
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expectPass()
        try refundUnlock()
        try expect(Self.notStarted, timeout: Self.outsideChange)
        try openSection()
        try expect(Self.notStarted)
    }

    func testARefundWhileTheAppIsClosedLocksAgain() throws {
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expectPass()
        app.terminate()
        try refundUnlock()
        try openSection()
        try expect(Self.notStarted)
    }

    func testRestoreWithoutAPurchaseSaysSo() throws {
        try openSection(asNewInstall: true)
        try tap("Restore Purchases")
        try expect("No unlock was found for this Apple Account.")
    }

    /// The test server has one account. Its purchases are cleared to stand for another account, whose purchase is older
    /// than the refunded one.
    func testRestoreFindsThePurchaseOfAnotherAccountAfterARefund() async throws {
        try openSection(asNewInstall: true)
        try buyUnlock()
        try expectPass()
        try refundUnlock()
        try expect(Self.notStarted, timeout: Self.outsideChange)
        session.clearTransactions()
        try await session.buyProduct(
            identifier: Self.unlock, options: [.purchaseDate(Date(timeIntervalSinceNow: -Self.day))]
        )
        try tap("Restore Purchases")
        try expectPass()
    }

    private var codeSheet: XCUIApplication { XCUIApplication(bundleIdentifier: "com.apple.ios.StoreKitUIService") }

    private func cancelCodeSheet() throws {
        try tap("Cancel", in: codeSheet)
        try require(codeSheet.buttons["Cancel"].waitForNonExistence(timeout: 20), "the sheet stays open")
    }

    /// Waits, because the answer comes some time after the tap.
    private func expectNo(_ text: String) throws {
        try require(!app.staticTexts[text].firstMatch.waitForExistence(timeout: 5), "the text \(text)")
    }

    private func buyUnlock() throws {
        try tap("Try Free or Unlock")
        try tap(Self.buy)
    }

    /// Settings shows the pass where the offer was until it is opened again.
    private func expectPass(timeout: TimeInterval = 20) throws {
        try expect(Self.pass, timeout: timeout)
    }

    /// Opens Settings and looks for the pass near its end. The offer in the Library goes once the purchases are read, and
    /// Settings finds the place of the pass by them.
    private func openPass(asNewInstall: Bool = false) throws {
        launch(asNewInstall: asNewInstall)
        try expect("Your Library is Empty")
        try require(app.buttons["Learn More"].waitForNonExistence(timeout: 20), "the offer stays in the Library")
        try tap("Settings")
        try expect("Reader Defaults")
        app.swipeUp()
        app.swipeUp()
        try expectPass()
    }

    private func refundUnlock() throws {
        let bought = try XCTUnwrap(session.allTransactions().first { $0.productIdentifier == Self.unlock })
        try session.refundTransaction(identifier: bought.identifier)
    }
    #else
    func testACopyThatIsNotForSaleHasNoSection() throws {
        launch()
        try expect("Your Library is Empty")
        XCTAssertFalse(app.buttons["Learn More"].exists)
        try tap("Settings")
        try expect("Reader Defaults")
        try expectNoSection()
        app.swipeUp()
        app.swipeUp()
        try expect("About")
        try expectNoSection()
    }

    private func expectNoSection() throws {
        for header in ["Trial and Unlock", "Lifetime Pass"] {
            XCTAssertFalse(app.staticTexts[header].exists)
        }
        XCTAssertFalse(app.buttons["Restore Purchases"].exists)
    }
    #endif

    /// A new install knows of no purchase: a launch argument hides what the app has saved under the same name, and one that
    /// is no data reads as nothing.
    private func launch(asNewInstall: Bool = false) {
        app.launchArguments = asNewInstall ? ["-readingLock.purchases", "none"] : []
        app.launch()
    }

    #if APP_STORE_YES
    /// Opens Settings, which begins with the section until the unlock is owned. The offer in the Library tells that the
    /// purchases are read, also after a refund.
    private func openSection(asNewInstall: Bool = false) throws {
        launch(asNewInstall: asNewInstall)
        try require(app.buttons["Learn More"].waitForExistence(timeout: 20), "no offer in the Library")
        try tap("Settings")
        try expect("Reader Defaults")
    }
    #endif

    private func tap(_ button: String, in owner: XCUIApplication? = nil) throws {
        let element = (owner ?? app).buttons[button].firstMatch
        try require(element.waitForExistence(timeout: 20), "no button \(button)")
        element.tap()
    }

    private func expect(_ text: String, timeout: TimeInterval = 20) throws {
        try require(app.staticTexts[text].firstMatch.waitForExistence(timeout: timeout), "no text \(text)")
    }

    private func expect(_ button: String, isEnabled: Bool) throws {
        let element = app.buttons[button].firstMatch
        try require(element.wait(for: \.isEnabled, toEqual: isEnabled, timeout: 20), "\(button) stays as it was")
    }

    /// Ends the test by an error: `continueAfterFailure` ends an async test together with the whole runner.
    private func require(_ isMet: Bool, _ problem: String) throws {
        struct Unmet: Error { let problem: String }
        if !isMet { throw Unmet(problem: problem) }
    }
}
