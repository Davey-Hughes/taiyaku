import Foundation

/// What the App Store answers about this person's purchases, at one time.
public struct StoreAnswer: Equatable, Sendable {
    /// `absent` says nothing either way: StoreKit can answer with nothing for a purchase that stands.
    public enum Unlock: Sendable { case absent, owned, revoked }
    public var trialBegan: Date?
    public var unlock: Unlock

    public init(trialBegan: Date?, unlock: Unlock) {
        self.trialBegan = trialBegan
        self.unlock = unlock
    }
}

/// What this device knows of the purchases. It is saved as JSON, so a new field has to be optional or be given a value when
/// it is missing: what an earlier version saved would otherwise not be read, and a paid unlock would be forgotten.
public struct Purchases: Codable, Equatable, Sendable {
    public var trialBegan: Date?
    public var ownsUnlock: Bool

    public init(trialBegan: Date?, ownsUnlock: Bool) {
        self.trialBegan = trialBegan
        self.ownsUnlock = ownsUnlock
    }

    /// Only a revocation takes the unlock away, because a wrong lock is worse than a late one. The earliest trial
    /// stands, so that a second one does not start the days anew.
    public func merging(_ answer: StoreAnswer) -> Purchases {
        let ownsUnlock = switch answer.unlock {
        case .absent: self.ownsUnlock
        case .owned: true
        case .revoked: false
        }
        return Purchases(trialBegan: [trialBegan, answer.trialBegan].compactMap { $0 }.min(), ownsUnlock: ownsUnlock)
    }
}

/// Whether a book may open.
public enum ReadingAccess: Equatable, Sendable {
    /// Not the App Store version, which alone can sell the unlock.
    case notForSale
    case unlocked, trialNotStarted, trialEnded
    case trial(endsAt: Date)

    private static let day: TimeInterval = 24 * 60 * 60
    private static let trialDays = 7
    private static let trialLength = TimeInterval(trialDays) * day

    public static func of(_ purchases: Purchases, now: Date) -> ReadingAccess {
        if purchases.ownsUnlock { return .unlocked }
        guard let began = purchases.trialBegan else { return .trialNotStarted }
        let endsAt = began.addingTimeInterval(trialLength)
        return now < endsAt ? .trial(endsAt: endsAt) : .trialEnded
    }

    public var mayRead: Bool {
        switch self {
        case .notForSale, .unlocked, .trial: true
        case .trialNotStarted, .trialEnded: false
        }
    }

    /// Rounded up, so that a trial with an hour left still has a day. On a device whose clock is behind the App Store's, the
    /// trial begins in the future, and it still has no more than all its days.
    public func daysLeft(at now: Date) -> Int? {
        guard case .trial(let endsAt) = self, now < endsAt else { return nil }
        return min(Int((endsAt.timeIntervalSince(now) / Self.day).rounded(.up)), Self.trialDays)
    }

    /// The share of the trial's time that has passed, while it runs.
    public func trialUsed(at now: Date) -> Double? {
        guard case .trial(let endsAt) = self, now < endsAt else { return nil }
        return max(1 - endsAt.timeIntervalSince(now) / Self.trialLength, 0)
    }
}
