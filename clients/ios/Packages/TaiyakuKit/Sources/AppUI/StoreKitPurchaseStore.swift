import Foundation
import StoreKit

/// What reading needs of one transaction that StoreKit has verified.
struct VerifiedPurchase: Equatable, Sendable {
    let product: StoreProduct
    /// When the product was first bought, which a restore leaves as it was.
    let began: Date
    /// When the App Store signed this word on it.
    let signed: Date
    let isRevoked: Bool

    /// A new purchase counts for more than any word on the one before it. Of two words signed at the same time the
    /// refund is the newer one, because a refund follows its purchase.
    fileprivate func isNewer(than other: VerifiedPurchase) -> Bool {
        (began, signed, isRevoked ? 1 : 0) > (other.began, other.signed, other.isRevoked ? 1 : 0)
    }
}

/// The newest word on each product since the launch. A purchase that has just been made is kept here, because StoreKit's
/// list of the latest transactions may not have it yet.
struct VerifiedPurchases {
    private typealias Newest = [StoreProduct: VerifiedPurchase]
    private var newest: Newest = [:]
    /// What came in since the restore under way began, held apart so that no older word can hide it.
    private var newestInRestore: Newest?

    mutating func take(_ purchase: VerifiedPurchase) {
        Self.keep(purchase, in: &newest)
        if var inRestore = newestInRestore {
            Self.keep(purchase, in: &inRestore)
            newestInRestore = inRestore
        }
    }

    private static func keep(_ purchase: VerifiedPurchase, in newest: inout Newest) {
        if let known = newest[purchase.product], known.isNewer(than: purchase) { return }
        newest[purchase.product] = purchase
    }

    mutating func beginRestore() {
        newestInRestore = [:]
    }

    /// A completed restore forgets what was known before it. The person can have changed to another Apple Account, and a
    /// refund on the one before would hide a purchase on this one. What came in meanwhile stays, because StoreKit's list
    /// may not have it yet.
    mutating func endRestore(isCompleted: Bool) {
        if isCompleted, let newestInRestore { newest = newestInRestore }
        newestInRestore = nil
    }

    /// The answer with what StoreKit's list says now, which is not kept: the list can still be that of the account before,
    /// also when a restore completes while it is read, and it is there to be read again. A revoked trial keeps its date, so
    /// that it cannot be started again.
    func answer(withList listed: [VerifiedPurchase]) -> StoreAnswer {
        var newest = newest
        for purchase in listed { Self.keep(purchase, in: &newest) }
        return StoreAnswer(
            trialBegan: newest[.trial]?.began,
            unlock: newest[.unlock].map { $0.isRevoked ? .revoked : .owned } ?? .absent
        )
    }
}

/// StoreKit has an error of its own for a person who cancelled. The lock knows `CancellationError` alone.
func lockError(_ error: any Error) -> any Error {
    if case StoreKitError.userCancelled = error { CancellationError() } else { error }
}

#if canImport(UIKit)
import UIKit

/// The App Store itself. Only the App Store version of the app makes one, so that no other copy calls StoreKit.
@MainActor
public final class StoreKitPurchaseStore: PurchaseStore {
    private var verified = VerifiedPurchases()

    public init() {}

    public func unlockPrice(withTrial: Bool) async throws -> String {
        let wanted = withTrial ? StoreProduct.allCases : [.unlock]
        let found = try await Product.products(for: wanted.map(\.rawValue))
        if withTrial { _ = try found.product(.trial) }
        return try found.product(.unlock).displayPrice
    }

    public func answer() async -> StoreAnswer {
        var listed: [VerifiedPurchase] = []
        for product in StoreProduct.allCases {
            if case .verified(let transaction) = await Transaction.latest(for: product.rawValue),
               let purchase = VerifiedPurchase(transaction) {
                listed.append(purchase)
            }
        }
        return verified.answer(withList: listed)
    }

    public func buy(_ product: StoreProduct) async throws -> PurchaseOutcome {
        do {
            let found = try await Product.products(for: [product.rawValue])
            switch try await purchase(found.product(product)) {
            case .success(let result):
                // Throws for a transaction that StoreKit could not verify.
                let transaction = try result.payloadValue
                take(transaction)
                await transaction.finish()
                return .bought
            case .pending: return .pending
            case .userCancelled: return .cancelled
            @unknown default: throw StoreKitError.unknown
            }
        } catch {
            throw lockError(error)
        }
    }

    /// The only caller of `AppStore.sync()`, which asks for the account's password.
    public func restore() async throws {
        verified.beginRestore()
        do {
            try await AppStore.sync()
        } catch {
            verified.endRestore(isCompleted: false)
            throw lockError(error)
        }
        verified.endRestore(isCompleted: true)
    }

    /// Follows the App Store from the moment it is read until the stream ends. `Transaction.updates` reports what was
    /// left unfinished once only, just after the launch, so what is still unfinished is asked for as well.
    public var changes: AsyncStream<Void> {
        // One waiting signal is enough, because the answer to it holds everything up to then.
        let (changes, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        let following = Task { await handle(Transaction.updates, reportingTo: continuation) }
        let finishing = Task { await handle(Transaction.unfinished, reportingTo: continuation) }
        continuation.onTermination = { _ in
            following.cancel()
            finishing.cancel()
        }
        return changes
    }

    /// Finishes a transaction once it is taken. StoreKit still answers with a finished one, so nothing is lost if the
    /// app ends before the lock has saved it.
    private func handle(
        _ transactions: Transaction.Transactions, reportingTo continuation: AsyncStream<Void>.Continuation
    ) async {
        for await case .verified(let transaction) in transactions {
            take(transaction)
            continuation.yield()
            await transaction.finish()
        }
    }

    private func take(_ transaction: Transaction) {
        if let purchase = VerifiedPurchase(transaction) { verified.take(purchase) }
    }

    /// Asks in the scene the person is using, as StoreKit wants it from UIKit.
    private func purchase(_ product: Product) async throws -> Product.PurchaseResult {
        let scenes = UIApplication.shared.connectedScenes
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) else {
            return try await product.purchase()
        }
        return try await product.purchase(confirmIn: scene)
    }
}

private extension VerifiedPurchase {
    /// Nil for a product that this version of the app does not know.
    init?(_ transaction: Transaction) {
        guard let product = StoreProduct(rawValue: transaction.productID) else { return nil }
        self.init(
            product: product,
            began: transaction.originalPurchaseDate,
            signed: transaction.signedDate,
            isRevoked: transaction.revocationDate != nil
        )
    }
}

private extension [Product] {
    /// Throws for a product that the App Store left out of its answer, which it does without an error of its own.
    func product(_ wanted: StoreProduct) throws -> Product {
        guard let product = first(where: { $0.id == wanted.rawValue }) else {
            throw Product.PurchaseError.productUnavailable
        }
        return product
    }
}
#endif
