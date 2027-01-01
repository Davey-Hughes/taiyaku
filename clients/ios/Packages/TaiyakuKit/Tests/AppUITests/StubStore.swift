@testable import AppUI

/// What the App Store would answer and do, as a test sets it.
@MainActor
final class StubStore: PurchaseStore {
    struct Failure: Error {}

    var price: String? = "$1.23"
    /// Whether the App Store leaves the trial out of its answer.
    var isTrialMissing = false
    var held = StoreAnswer(trialBegan: nil, unlock: .absent)
    var outcome: Result<PurchaseOutcome, Failure> = .success(.bought)
    var restoreFails = false
    var restoreCancels = false
    /// Set to hold each purchase until `finishBuying()`.
    var holdsPurchases = false
    /// Set to hold each restore until `finishRestoring()`.
    var holdsRestores = false
    /// Set to hold each question for the price until `finishPricing()`.
    var holdsPrices = false
    /// Set to hold the next read of the purchases until `finishReading()`. It answers what was held when asked.
    var holdsNextAnswer = false
    private(set) var bought: [StoreProduct] = []
    private(set) var restores = 0
    private(set) var calls = 0
    private(set) var prices = 0
    private(set) var answers = 0
    private var heldPurchases: [CheckedContinuation<Void, Never>] = []
    private var heldRestores: [CheckedContinuation<Void, Never>] = []
    private var heldPrices: [CheckedContinuation<Void, Never>] = []
    private var heldAnswer: CheckedContinuation<Void, Never>?
    let changes: AsyncStream<Void>
    let change: AsyncStream<Void>.Continuation

    init() {
        (changes, change) = AsyncStream<Void>.makeStream()
    }

    var isHoldingAnAnswer: Bool { heldAnswer != nil }

    func unlockPrice(withTrial: Bool) async throws -> String {
        calls += 1
        prices += 1
        if holdsPrices {
            await withCheckedContinuation { heldPrices.append($0) }
        }
        // As StoreKit does for a task that has been cancelled.
        try Task.checkCancellation()
        guard let price, !(withTrial && isTrialMissing) else { throw Failure() }
        return price
    }

    func answer() async -> StoreAnswer {
        calls += 1
        answers += 1
        let answer = held
        if holdsNextAnswer {
            holdsNextAnswer = false
            await withCheckedContinuation { heldAnswer = $0 }
        }
        return answer
    }

    func buy(_ product: StoreProduct) async throws -> PurchaseOutcome {
        calls += 1
        bought.append(product)
        if holdsPurchases {
            await withCheckedContinuation { heldPurchases.append($0) }
        }
        return try outcome.get()
    }

    func restore() async throws {
        calls += 1
        restores += 1
        if holdsRestores {
            await withCheckedContinuation { heldRestores.append($0) }
        }
        if restoreCancels { throw CancellationError() }
        if restoreFails { throw Failure() }
    }

    func finishBuying() {
        heldPurchases.forEach { $0.resume() }
        heldPurchases = []
    }

    func finishRestoring() {
        heldRestores.forEach { $0.resume() }
        heldRestores = []
    }

    func finishPricing() {
        heldPrices.forEach { $0.resume() }
        heldPrices = []
    }

    /// Answers the question that has waited longest, and holds the others.
    func finishFirstPricing() {
        heldPrices.removeFirst().resume()
    }

    func finishReading() {
        heldAnswer?.resume()
        heldAnswer = nil
    }
}
