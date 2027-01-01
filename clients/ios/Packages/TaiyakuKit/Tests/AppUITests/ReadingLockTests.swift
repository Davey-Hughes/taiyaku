import Foundation
import StoreKit
import Testing
@testable import AppUI

private let began = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 24 * 60 * 60
private let week = 7 * day

@Suite("The rule for reading and the lock", .timeLimit(.minutes(1)))
@MainActor
struct ReadingLockTests {
    private let store = StubStore()
    private let suite = EphemeralUserDefaults()

    private func lock(at now: Date = began) -> ReadingLock {
        ReadingLock(store: store, userDefaults: suite.defaults, now: { now })
    }

    private func answer(_ unlock: StoreAnswer.Unlock, trialBegan: Date? = nil) {
        store.held = StoreAnswer(trialBegan: trialBegan, unlock: unlock)
    }

    /// Records an issue after a bounded wait, so that a state that never comes fails the test instead of hanging it.
    private func until(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        Issue.record("The awaited state never came.", sourceLocation: sourceLocation)
    }

    @Test(arguments: [
        (nil, false, 0, ReadingAccess.trialNotStarted),
        (began, false, 0, .trial(endsAt: began + week)),
        (began, false, week - 1, .trial(endsAt: began + week)),
        (began, false, week, .trialEnded),
        (began, true, week, .unlocked),
        (nil, true, 0, .unlocked),
    ] as [(Date?, Bool, TimeInterval, ReadingAccess)])
    func access(trialBegan: Date?, ownsUnlock: Bool, age: TimeInterval, expected: ReadingAccess) {
        let purchases = Purchases(trialBegan: trialBegan, ownsUnlock: ownsUnlock)
        #expect(ReadingAccess.of(purchases, now: began + age) == expected)
    }

    @Test
    func onlyAnUnstartedOrEndedTrialKeepsBooksShut() {
        #expect(ReadingAccess.notForSale.mayRead)
        #expect(ReadingAccess.unlocked.mayRead)
        #expect(ReadingAccess.trial(endsAt: began).mayRead)
        #expect(!ReadingAccess.trialNotStarted.mayRead)
        #expect(!ReadingAccess.trialEnded.mayRead)
    }

    @Test
    func daysLeft() {
        let trial = ReadingAccess.trial(endsAt: began + week)
        #expect(trial.daysLeft(at: began) == 7)
        #expect(trial.daysLeft(at: began + day) == 6)
        #expect(trial.daysLeft(at: began + week - 60 * 60) == 1)
        #expect(trial.daysLeft(at: began + week) == nil)
        // A device whose clock is behind.
        #expect(trial.daysLeft(at: began - 1) == 7)
        #expect(trial.daysLeft(at: began - 3 * day) == 7)
        #expect(ReadingAccess.trialEnded.daysLeft(at: began) == nil)
        #expect(trial.trialUsed(at: began) == 0)
        #expect(trial.trialUsed(at: began + week / 4) == 0.25)
        #expect(trial.trialUsed(at: began - day) == 0)
        #expect(trial.trialUsed(at: began + week) == nil)
        #expect(ReadingAccess.unlocked.daysLeft(at: began) == nil)
    }

    @Test
    func theClockOfTheLockDecides() async {
        answer(.absent, trialBegan: began)
        var now = began
        let lock = ReadingLock(store: store, userDefaults: suite.defaults, now: { now })
        await lock.refresh()
        #expect(lock.access == .trial(endsAt: began + week))

        now = began + week
        #expect(lock.access == .trialEnded)
    }

    /// Written out as this version saves it, so that a change of the fields which can't read it fails.
    @Test(arguments: [
        (#"{"ownsUnlock":true}"#, .unlocked),
        (#"{"ownsUnlock":false,"trialBegan":\#(began.timeIntervalSinceReferenceDate)}"#, .trial(endsAt: began + week)),
    ] as [(String, ReadingAccess)])
    func whatIsSavedIsRead(json: String, expected: ReadingAccess) throws {
        suite.defaults.set(Data(json.utf8), forKey: "readingLock.purchases")
        #expect(lock().access == expected)
        // The same as is written now, apart from the order of the fields.
        let written = try JSONEncoder().encode(JSONDecoder().decode(Purchases.self, from: Data(json.utf8)))
        #expect(try JSONSerialization.jsonObject(with: written) as? NSDictionary
            == JSONSerialization.jsonObject(with: Data(json.utf8)) as? NSDictionary)
    }

    @Test
    func anEmptyAnswerKeepsThePurchase() async {
        let first = lock()
        answer(.owned)
        await first.refresh()
        answer(.absent)
        await first.refresh()
        #expect(first.access == .unlocked)
        #expect(lock().access == .unlocked)
    }

    @Test
    func aRefundLocks() async {
        let lock = lock(at: began + week + day)
        answer(.owned, trialBegan: began)
        await lock.refresh()
        answer(.revoked, trialBegan: began)
        await lock.refresh()
        #expect(!lock.access.mayRead)
        #expect(!self.lock(at: began + week + day).access.mayRead)
    }

    @Test
    func aSecondTrialDoesNotRestartIt() async {
        let today = began + week + day
        let lock = lock(at: today)
        answer(.absent, trialBegan: began)
        await lock.refresh()
        answer(.absent, trialBegan: today)
        await lock.refresh()
        #expect(lock.access == .trialEnded)
        answer(.absent)
        await lock.refresh()
        #expect(lock.access == .trialEnded)
    }

    @Test
    func anEarlierTrialReportedLaterWins() {
        let known = Purchases(trialBegan: began + day, ownsUnlock: false)
        let merged = known.merging(StoreAnswer(trialBegan: began, unlock: .absent))
        #expect(merged.trialBegan == began)
    }

    @Test
    func aSlowEarlierReadDoesNotUndoARefund() async {
        let lock = lock()
        answer(.owned)
        store.holdsNextAnswer = true
        let slow = Task { await lock.refresh() }
        await until { store.isHoldingAnAnswer }
        answer(.revoked)
        let later = Task { await lock.refresh() }
        for _ in 0..<20 { await Task.yield() }
        store.finishReading()
        await slow.value
        await later.value
        #expect(lock.access == .trialNotStarted)
    }

    @Test
    func twoTapsBuyOnce() async {
        let lock = lock()
        store.holdsPurchases = true
        let first = Task { await lock.buy(.unlock) }
        let second = Task { await lock.buy(.unlock) }
        await until { !store.bought.isEmpty }
        for _ in 0..<20 { await Task.yield() }
        #expect(store.bought == [.unlock])
        #expect(lock.isBusy)
        #expect(lock.activity == .buying(.unlock))

        answer(.owned)
        store.finishBuying()
        await first.value
        await second.value
        #expect(!lock.isBusy)
        #expect(lock.access == .unlocked)
    }

    @Test
    func restoreWaitsForAPurchaseToEnd() async {
        let lock = lock()
        store.holdsPurchases = true
        let buying = Task { await lock.buy(.unlock) }
        await until { !store.bought.isEmpty }
        await lock.restore()
        #expect(store.restores == 0)
        store.finishBuying()
        await buying.value
    }

    @Test
    func outcomes() async {
        let lock = lock()
        lock.start()
        // The first read is over before the answer changes, so that only the change can bring it.
        await until { store.calls == 1 }

        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        #expect(lock.isWaitingForApproval)
        #expect(!lock.isBusy)
        answer(.owned)
        store.change.yield()
        await until { !lock.isWaitingForApproval }
        #expect(lock.access == .unlocked)

        store.outcome = .success(.cancelled)
        await lock.buy(.unlock)
        #expect(lock.message == nil)
        #expect(!lock.isWaitingForApproval)

        store.outcome = .failure(StubStore.Failure())
        await lock.buy(.unlock)
        #expect(lock.message == "The purchase didn't go through. Try again.")
        #expect(!lock.isBusy)

        store.outcome = .success(.cancelled)
        await lock.buy(.unlock)
        #expect(lock.message == nil)
    }

    @Test
    func aTrialThatWaitsForApprovalArrives() async {
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.trial)
        await lock.refresh()
        #expect(lock.isWaitingForApproval)

        answer(.absent, trialBegan: began)
        await lock.refresh()
        #expect(!lock.isWaitingForApproval)
        #expect(lock.access == .trial(endsAt: began + week))
    }

    @Test
    func anApprovalThatArrivedStaysAnsweredAfterARefund() async {
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        answer(.owned)
        await lock.refresh()
        answer(.revoked)
        await lock.refresh()
        #expect(!lock.isWaitingForApproval)
    }

    @Test
    func aCancelledRestoreSaysNothing() async {
        let lock = lock()
        store.restoreCancels = true
        await lock.restore()
        #expect(store.restores == 1)
        #expect(lock.message == nil)
        #expect(!lock.isBusy)
    }

    @Test
    func aTrialDoesNotAnswerForAnUnlockThatWaits() async {
        answer(.absent, trialBegan: began)
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        await lock.refresh()
        #expect(lock.isWaitingForApproval)
    }

    @Test(arguments: [PurchaseOutcome.cancelled, .bought])
    func anUnlockThatWaitsOutlastsTheTrial(outcome: PurchaseOutcome) async {
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        store.outcome = .success(outcome)
        if outcome == .bought { answer(.absent, trialBegan: began) }
        await lock.buy(.trial)
        #expect(lock.isWaitingForApproval(of: .unlock))
        #expect(!lock.isWaitingForApproval(of: .trial))
    }

    @Test(arguments: [.success(.pending), .success(.cancelled), .failure(.init()), .success(.bought)]
        as [Result<PurchaseOutcome, StubStore.Failure>])
    func aSecondRequestLeavesTheWaitAsItIsUntilThePurchaseArrives(outcome: Result<PurchaseOutcome, StubStore.Failure>) async {
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        let isBought = (try? outcome.get()) == .bought
        store.outcome = outcome
        if isBought { answer(.owned) }
        await lock.buy(.unlock)
        #expect(store.bought == [.unlock, .unlock])
        #expect(lock.isWaitingForApproval(of: .unlock) == !isBought)
    }

    /// StoreKit doesn't tell of a refusal, so a wait that is kept could stay for good.
    @Test
    func aNewLaunchKnowsOfNoWait() async {
        let first = lock()
        store.outcome = .success(.pending)
        await first.buy(.unlock)
        #expect(first.isWaitingForApproval(of: .unlock))
        #expect(!lock().isWaitingForApproval)
    }

    @Test
    func onlyACompletedRestoreEndsTheWaits() async {
        let lock = lock()
        store.outcome = .success(.pending)
        await lock.buy(.trial)
        await lock.buy(.unlock)

        store.restoreFails = true
        await lock.restore()
        #expect(lock.isWaitingForApproval(of: .trial))
        #expect(lock.isWaitingForApproval(of: .unlock))

        store.restoreFails = false
        await lock.restore()
        #expect(!lock.isWaitingForApproval)

        // The approval may still come.
        answer(.owned)
        await lock.refresh()
        #expect(lock.access == .unlocked)
    }

    @Test
    func aMessageTakesThePlaceOfTheWaitingNotice() async {
        let lock = lock()
        #expect(lock.notice == nil)
        store.outcome = .success(.pending)
        await lock.buy(.unlock)
        #expect(lock.notice == ReadingLock.waitingNotice)

        store.outcome = .failure(StubStore.Failure())
        await lock.buy(.trial)
        #expect(lock.notice == "The purchase didn't go through. Try again.")
        lock.clearMessage()
        #expect(lock.notice == ReadingLock.waitingNotice)
    }

    @Test
    func startReadsTheStoreOnce() async {
        answer(.owned)
        let lock = lock()
        lock.start()
        lock.start()
        await until { lock.access == .unlocked }
        for _ in 0..<20 { await Task.yield() }
        #expect(store.calls == 1)
    }

    @Test
    func restoreFindsThePurchase() async {
        let lock = lock()
        answer(.owned)
        await lock.restore()
        #expect(store.restores == 1)
        #expect(lock.access == .unlocked)
        #expect(lock.message == nil)
        #expect(!lock.isBusy)
    }

    @Test
    func restoreSaysWhatItDidNotFind() async {
        let lock = lock()
        await lock.restore()
        #expect(lock.message == "No unlock was found for this Apple Account.")

        store.restoreFails = true
        await lock.restore()
        #expect(lock.message == "Purchases couldn't be restored. Try again.")
        #expect(!lock.isBusy)
    }

    @Test
    func noConnection() async {
        let lock = lock()
        #expect(lock.offer == .loading)
        store.price = nil
        await lock.loadOffer()
        #expect(lock.offer == .unreachable)
        store.price = "1,23 €"
        await lock.loadOffer()
        #expect(lock.offer == .ready(price: "1,23 €"))
    }

    @Test
    func aKnownPriceStaysWhileItIsAskedForAgain() async {
        let lock = lock()
        await lock.loadOffer()
        #expect(lock.offer == .ready(price: "$1.23"))

        store.holdsPrices = true
        store.price = nil
        let failing = Task { await lock.loadOffer() }
        await until { store.prices == 2 }
        #expect(lock.offer == .ready(price: "$1.23"))
        store.finishPricing()
        await failing.value
        #expect(lock.offer == .unreachable)

        store.price = "$1.23"
        let again = Task { await lock.loadOffer() }
        await until { store.prices == 3 }
        #expect(lock.offer == .loading)
        store.finishPricing()
        await again.value
        #expect(lock.offer == .ready(price: "$1.23"))
    }

    /// The Library, Sources and the lock screen can all want the price, and the one that asked first can go meanwhile.
    @Test
    func whoeverWantsThePriceMeanwhileWaitsForTheSameAnswer() async {
        let lock = lock()
        store.holdsPrices = true
        let first = Task { await lock.loadOffer() }
        await until { store.prices == 1 }
        let second = Task { await lock.loadOffer() }
        first.cancel()
        for _ in 0..<20 { await Task.yield() }
        #expect(store.prices == 1)
        #expect(lock.offer == .loading)
        store.finishPricing()
        await first.value
        await second.value
        #expect(lock.offer == .ready(price: "$1.23"))
        #expect(store.prices == 1)

        store.holdsPrices = false
        await lock.loadOffer()
        #expect(store.prices == 2)
    }

    /// Lets a time limit pass when the test says so.
    @MainActor
    private final class TimeLimit {
        private var ends: [AsyncStream<Void>.Continuation] = []
        private(set) var durations: [Duration] = []

        func wait(_ duration: Duration) async throws {
            let (stream, end) = AsyncStream<Void>.makeStream()
            durations.append(duration)
            ends.append(end)
            for await _ in stream { return }
            throw CancellationError()
        }

        func pass() { ends.removeLast().yield() }
    }

    @Test
    func aQuestionThatIsNeverAnsweredEnds() async {
        let limit = TimeLimit()
        let lock = ReadingLock(store: store, userDefaults: suite.defaults, sleep: { try await limit.wait($0) })
        store.holdsPrices = true
        let first = Task { await lock.loadOffer() }
        await until { store.prices == 1 && limit.durations.count == 1 }
        #expect(limit.durations == [ReadingLock.priceLimit])
        #expect(lock.offer == .loading)
        limit.pass()
        await until { lock.offer == .unreachable }

        let second = Task { await lock.loadOffer() }
        await until { store.prices == 2 }
        #expect(lock.offer == .loading)
        store.price = "1,23 €"
        store.finishFirstPricing()
        for _ in 0..<20 { await Task.yield() }
        #expect(lock.offer == .loading)
        store.price = "$1.23"
        store.finishPricing()
        await until { lock.offer == .ready(price: "$1.23") }
        first.cancel()
        second.cancel()
    }

    /// The Library can ask before the purchases are read, and then asks for the trial as well.
    @Test
    func aQuestionForTheUsedTrialIsAskedAnew() async {
        let lock = lock()
        store.isTrialMissing = true
        store.holdsPrices = true
        let library = Task { await lock.loadOffer() }
        await until { store.prices == 1 }
        answer(.absent, trialBegan: began - week)
        await lock.refresh()
        let lockScreen = Task { await lock.loadOffer() }
        store.holdsPrices = false
        store.finishPricing()
        await library.value
        await lockScreen.value
        #expect(lock.offer == .ready(price: "$1.23"))
        #expect(store.prices == 2)
    }

    @Test(arguments: [nil, began, began - week])
    func aMissingTrialKeepsNobodyFromPayingWhoHasUsedIt(trialBegan: Date?) async {
        let lock = lock()
        answer(.absent, trialBegan: trialBegan)
        await lock.refresh()
        store.isTrialMissing = true
        await lock.loadOffer()
        #expect(lock.offer == (trialBegan == nil ? .unreachable : .ready(price: "$1.23")))
    }

    enum CodeEnd: CaseIterable, Sendable { case done, cancelled, failed }

    @Test(arguments: CodeEnd.allCases)
    func aCodeAsksTheStoreAgain(end: CodeEnd) async {
        let lock = lock()
        store.restoreFails = true
        await lock.restore()
        #expect(lock.message != nil)
        answer(end == .done ? .owned : .absent)
        let result: Result<Void, any Error> = switch end {
        case .done: .success(())
        case .cancelled: .failure(StoreKitError.userCancelled)
        case .failed: .failure(StoreKitError.unknown)
        }
        await lock.didRedeemCode(result.mapError(lockError))
        #expect(lock.access == (end == .done ? .unlocked : .trialNotStarted))
        #expect(lock.message == (end == .failed ? "The code couldn't be redeemed. Try again." : nil))
    }

    @Test
    func theOpenLock() async {
        let lock = ReadingLock.open
        lock.start()
        await lock.refresh()
        await lock.loadOffer()
        await lock.buy(.unlock)
        await lock.restore()
        #expect(lock.access == .notForSale)
        #expect(lock.access.mayRead)
        #expect(lock.message == nil)
    }
}
