import Foundation
import StoreKit
import Testing
@testable import AppUI

private let began = Date(timeIntervalSince1970: 1_800_000_000)
private let day: TimeInterval = 24 * 60 * 60

@Suite("What the store has verified")
struct VerifiedPurchasesTests {
    private func purchase(
        _ product: StoreProduct = .unlock, began: Date = began, signed: Date = began, isRevoked: Bool = false
    ) -> VerifiedPurchase {
        VerifiedPurchase(product: product, began: began, signed: signed, isRevoked: isRevoked)
    }

    private func answer(_ purchases: VerifiedPurchase...) -> StoreAnswer {
        var verified = VerifiedPurchases()
        for purchase in purchases { verified.take(purchase) }
        return verified.answer(withList: [])
    }

    @Test
    func nothingVerifiedSaysNothing() {
        #expect(answer() == StoreAnswer(trialBegan: nil, unlock: .absent))
    }

    @Test
    func theTrialAndTheUnlockAreToldApart() {
        #expect(answer(purchase(.trial)) == StoreAnswer(trialBegan: began, unlock: .absent))
        #expect(answer(purchase(.unlock)) == StoreAnswer(trialBegan: nil, unlock: .owned))
        #expect(answer(purchase(.trial), purchase(.unlock)) == StoreAnswer(trialBegan: began, unlock: .owned))
    }

    @Test
    func aRevokedTrialKeepsItsDate() {
        #expect(answer(purchase(.trial, isRevoked: true)).trialBegan == began)
    }

    @Test("A refund wins, whichever of the two arrives first")
    func refund() {
        let bought = purchase()
        let refunded = purchase(signed: began + day, isRevoked: true)
        #expect(answer(bought, refunded).unlock == .revoked)
        #expect(answer(refunded, bought).unlock == .revoked)
    }

    @Test("Of two answers signed at the same time the refund wins")
    func refundOfTheSameTime() {
        #expect(answer(purchase(), purchase(isRevoked: true)).unlock == .revoked)
        #expect(answer(purchase(isRevoked: true), purchase()).unlock == .revoked)
    }

    /// The App Store can sign its word on the old purchase again after the new one.
    @Test("A purchase after a refund wins over the refunded one")
    func boughtAgain() {
        let refunded = purchase(signed: began + 3 * day, isRevoked: true)
        let boughtAgain = purchase(began: began + 2 * day, signed: began + 2 * day)
        #expect(answer(refunded, boughtAgain).unlock == .owned)
        #expect(answer(boughtAgain, refunded).unlock == .owned)
    }

    @Test("A refund that the App Store took back leaves the purchase standing")
    func refundTakenBack() {
        let refunded = purchase(signed: began + day, isRevoked: true)
        let standing = purchase(signed: began + 2 * day)
        #expect(answer(refunded, standing).unlock == .owned)
        #expect(answer(standing, refunded).unlock == .owned)
    }

    /// The memory after a restore that began with a refund known, and during which `inRestore` came in.
    private func restored(isCompleted: Bool = true, inRestore: VerifiedPurchase? = nil) -> VerifiedPurchases {
        var verified = VerifiedPurchases()
        verified.take(purchase(signed: began + day, isRevoked: true))
        verified.beginRestore()
        if let inRestore { verified.take(inRestore) }
        verified.endRestore(isCompleted: isCompleted)
        return verified
    }

    @Test("A completed restore forgets the refund on the account before, which would hide an older purchase on this one")
    func restoreForgets() {
        let verified = restored()
        #expect(verified.answer(withList: []).unlock == .absent)
        #expect(verified.answer(withList: [purchase(began: began - day)]).unlock == .owned)
    }

    @Test("A purchase that comes in during a restore outlasts it, also one older than a refund known before", arguments: [
        began + 2 * day, began - day
    ])
    func boughtDuringRestore(bought: Date) {
        #expect(restored(inRestore: purchase(began: bought, signed: bought)).answer(withList: []).unlock == .owned)
    }

    /// The list can be of the account before, also in an answer that a completed restore overtakes.
    @Test("What StoreKit's list says counts for the one answer, and hides no purchase in a later one")
    func listed() {
        let refunded = purchase(signed: began + day, isRevoked: true)
        let verified = restored()
        #expect(verified.answer(withList: [refunded]).unlock == .revoked)
        #expect(verified.answer(withList: []).unlock == .absent)
        #expect(verified.answer(withList: [purchase(began: began - day)]).unlock == .owned)
    }

    @Test("Of what came in and what the list says the newest wins")
    func listedAndTaken() {
        let bought = purchase(began: began + 2 * day, signed: began + 2 * day)
        let refunded = purchase(signed: began + day, isRevoked: true)
        var verified = VerifiedPurchases()
        verified.take(bought)
        #expect(verified.answer(withList: [refunded]).unlock == .owned)
        verified = VerifiedPurchases()
        verified.take(refunded)
        #expect(verified.answer(withList: [bought, purchase(.trial)]) == StoreAnswer(trialBegan: began, unlock: .owned))
    }

    @Test("A restore that was not completed forgets nothing")
    func unfinishedRestore() {
        #expect(restored(isCompleted: false).answer(withList: []).unlock == .revoked)
        let bought = purchase(began: began + 2 * day, signed: began + 2 * day)
        #expect(restored(isCompleted: false, inRestore: bought).answer(withList: []).unlock == .owned)
    }
}

@Suite("Errors on their way from StoreKit to the lock")
struct LockErrorTests {
    @Test("Only a cancellation loses StoreKit's own error, so that the lock tells of every failure")
    func cancellation() {
        #expect(lockError(StoreKitError.userCancelled) is CancellationError)
        #expect(lockError(StoreKitError.unknown) is StoreKitError)
        #expect(lockError(Product.PurchaseError.productUnavailable) is Product.PurchaseError)
    }
}
