import Foundation
import Observation

/// The App Store's names for the two purchases.
public enum StoreProduct: String, CaseIterable, Sendable {
    case trial = "taiyaku.trial.7day"
    case unlock = "taiyaku.unlock.lifetime"
}

public enum PurchaseOutcome: Sendable { case bought, pending, cancelled }

/// The App Store, as far as the lock asks it. `buy` and `restore` throw `CancellationError` when the person
/// cancelled, which the lock takes without a message.
@MainActor
public protocol PurchaseStore {
    /// The price of the unlock in the person's currency. Throws if the unlock is missing, or the trial when it is wanted
    /// too.
    func unlockPrice(withTrial: Bool) async throws -> String
    func answer() async -> StoreAnswer
    func buy(_ product: StoreProduct) async throws -> PurchaseOutcome
    func restore() async throws
    /// Yields when the purchases may have changed without this app's asking.
    var changes: AsyncStream<Void> { get }
}

/// Keeps what this device knows of the purchases, and says whether a book may open.
@MainActor
@Observable
public final class ReadingLock {
    public enum Offer: Equatable, Sendable {
        case loading
        case ready(price: String)
        case unreachable
    }

    public enum Activity: Equatable, Sendable {
        case buying(StoreProduct)
        case restoring
    }

    /// The lock of a copy that sells nothing. It never locks and has no store to ask.
    public static let open = ReadingLock()

    private static let defaultsKey = "readingLock.purchases"

    /// How long the App Store has for the price.
    static let priceLimit = Duration.seconds(20)

    public private(set) var offer = Offer.loading
    public private(set) var activity: Activity?
    public private(set) var message: String?

    private var purchases = Purchases(trialBegan: nil, ownsUnlock: false)
    /// Not saved, because StoreKit doesn't tell of a refusal: the notice of a saved wait could stay for good.
    private var productsAwaitingApproval: Set<StoreProduct> = []
    /// Called after the purchases have changed, and not when the store only says the same again. Never set on `open`,
    /// which everyone shares.
    @ObservationIgnored var didChange: (@MainActor () -> Void)?
    @ObservationIgnored private let store: (any PurchaseStore)?
    @ObservationIgnored private let userDefaults: UserDefaults?
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var following: Task<Void, Never>?
    @ObservationIgnored private var asking: Task<Void, Never>?

    /// The last known purchases are read here, so that the first tap after a launch has an answer.
    public init(
        store: any PurchaseStore, userDefaults: UserDefaults, now: @escaping () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.store = store
        self.userDefaults = userDefaults
        self.now = now
        self.sleep = sleep
        if let saved = userDefaults.data(forKey: Self.defaultsKey),
           let known = try? JSONDecoder().decode(Purchases.self, from: saved) {
            purchases = known
        }
    }

    private init() {
        store = nil
        userDefaults = nil
        now = { Date() }
        sleep = { _ in }
    }

    /// Worked out at each call, because a trial ends without anything changing.
    public var access: ReadingAccess {
        store == nil ? .notForSale : .of(purchases, now: now())
    }

    public var isBusy: Bool { activity != nil }

    public var isWaitingForApproval: Bool { !productsAwaitingApproval.isEmpty }

    func isWaitingForApproval(of product: StoreProduct) -> Bool {
        productsAwaitingApproval.contains(product)
    }

    public func start() {
        guard let store, following == nil else { return }
        // Taken before the first read, so that no change during it is lost.
        let changes = store.changes
        following = Task { [weak self] in
            await self?.refresh()
            for await _ in changes {
                await self?.refresh()
            }
        }
    }

    /// Reads follow one another, so that an earlier answer that arrives late cannot undo a later one.
    public func refresh() async {
        guard let store else { return }
        let previous = reading
        let task = Task {
            await previous?.value
            take(await store.answer())
        }
        reading = task
        await task.value
    }

    /// Keeps a price that is known while it asks again, so that the buttons stay. The trial has to be on sale only while
    /// it is offered, so that a missing one keeps nobody else from paying.
    ///
    /// Several screens want the price, so whoever comes while it is asked for waits for the same answer. The question goes
    /// on when the screen that asked goes, because another may be waiting.
    public func loadOffer() async {
        guard let store else { return }
        if let asking { return await asking.value }
        if case .ready = offer {} else { offer = .loading }
        let task = Task {
            var answer: Offer
            var withTrial: Bool
            repeat {
                withTrial = isTrialOffered
                do {
                    answer = .ready(price: try await unlockPrice(from: store, withTrial: withTrial))
                } catch {
                    answer = .unreachable
                }
                // The purchases can have been read meanwhile, and then this was the answer to another question.
            } while withTrial != isTrialOffered
            offer = answer
            asking = nil
        }
        asking = task
        await task.value
    }

    var isAskingForPrice: Bool { asking != nil }

    private var isTrialOffered: Bool { access == .trialNotStarted }

    /// Throws when the time is up, because every screen would otherwise wait for a question that StoreKit never answers.
    /// What comes after that is dropped, so that it cannot take the place of a later answer.
    private func unlockPrice(from store: any PurchaseStore, withTrial: Bool) async throws -> String {
        struct TimeIsUp: Error {}
        let (ends, end) = AsyncStream<Result<String, any Error>>.makeStream()
        let question = Task {
            do {
                end.yield(.success(try await store.unlockPrice(withTrial: withTrial)))
            } catch {
                end.yield(.failure(error))
            }
        }
        let limit = Task {
            try await sleep(Self.priceLimit)
            end.yield(.failure(TimeIsUp()))
        }
        defer {
            question.cancel()
            limit.cancel()
        }
        for await result in ends { return try result.get() }
        throw CancellationError()
    }

    public func buy(_ product: StoreProduct) async {
        await attempt(.buying(product), failure: "The purchase didn't go through. Try again.") { store in
            switch try await store.buy(product) {
            case .bought: await refresh()
            case .pending:
                productsAwaitingApproval.insert(product)
                endWaitsThatArrived()
            case .cancelled: break
            }
        }
    }

    /// Ends every wait as well. A purchase that is approved later still arrives.
    public func restore() async {
        await attempt(.restoring, failure: "Purchases couldn't be restored. Try again.") { store in
            try await store.restore()
            await refresh()
            // Each of them may have been refused, which StoreKit doesn't tell, and then the notice is stale.
            productsAwaitingApproval = []
            if !purchases.ownsUnlock {
                message = "No unlock was found for this Apple Account."
            }
        }
    }

    /// Takes the end of the system's sheet for a code. A code gives an ordinary purchase, which the store then reports. The
    /// sheet can report success for a person who cancelled, so a success alone unlocks nothing.
    func didRedeemCode(_ result: Result<Void, any Error>) async {
        message = nil
        do {
            try result.get()
        } catch is CancellationError {
        } catch {
            message = "The code couldn't be redeemed. Try again."
        }
        await refresh()
    }

    /// For a screen that comes or goes, so that it says nothing of an attempt made elsewhere.
    func clearMessage() {
        message = nil
    }

    /// One purchase or restore at a time, so that two quick taps buy once.
    private func attempt(
        _ activity: Activity, failure: String, _ work: @MainActor (any PurchaseStore) async throws -> Void
    ) async {
        guard let store, !isBusy else { return }
        self.activity = activity
        defer { self.activity = nil }
        message = nil
        do {
            try await work(store)
        } catch is CancellationError {
        } catch {
            message = failure
        }
    }

    private func take(_ answer: StoreAnswer) {
        let known = purchases
        purchases = known.merging(answer)
        userDefaults?.set(try? JSONEncoder().encode(purchases), forKey: Self.defaultsKey)
        endWaitsThatArrived()
        if purchases != known { didChange?() }
    }

    /// Ends a wait for good, so that a later refund does not bring it back.
    private func endWaitsThatArrived() {
        if purchases.ownsUnlock {
            productsAwaitingApproval = []
        } else if purchases.trialBegan != nil {
            productsAwaitingApproval.remove(.trial)
        }
    }
}
