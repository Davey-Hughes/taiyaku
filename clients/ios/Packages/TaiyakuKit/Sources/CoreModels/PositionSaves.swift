import Foundation

/// Wire map of known save ids per edition key (`[editionKey: [saveID]]`).
public typealias PositionSaveKnewMap = [String: [String]]

/// Generator and validator for position save identifiers (1..64 ASCII `[A-Za-z0-9_-]`).
public enum PositionSaveID {
    /// Mints 16 random bytes as a 22-character unpadded base64url save identifier.
    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices {
            bytes[index] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Returns `true` when `id` satisfies the wire save-id grammar (`1...64` base64url characters).
    public static func isValid(_ id: String) -> Bool {
        let utf8 = id.utf8
        guard (1...64).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x5F // _
                || byte == 0x2D // -
        }
    }
}

/// One server position entry projected for `PositionSaveCheck.classifyRefusal(_:)`.
public struct PositionSaveRefusalPosition: Codable, Sendable, Equatable {
    public let edition: String
    public let save: String
    public let finished: Bool
    public let onScreen: Bool

    public init(edition: String, save: String, finished: Bool, onScreen: Bool) {
        self.edition = edition
        self.save = save
        self.finished = finished
        self.onScreen = onScreen
    }
}

/// The refused client save metadata passed to `PositionSaveCheck.classifyRefusal(_:)`.
public struct PositionSaveRefusalSave: Codable, Sendable, Equatable {
    public let edition: String
    public let id: String
    public let knew: PositionSaveKnewMap
    public let knewClear: String?

    public init(edition: String, id: String, knew: PositionSaveKnewMap, knewClear: String? = nil) {
        self.edition = edition
        self.id = id
        self.knew = knew
        self.knewClear = knewClear
    }
}

/// Input to `PositionSaveCheck.classifyRefusal(_:)`, matching `docs/contracts/position-saves.json`.
public struct PositionSaveRefusalCase: Codable, Sendable, Equatable {
    public let answer: [PositionSaveRefusalPosition]
    public let cleared: String?
    public let save: PositionSaveRefusalSave
    public let laterOwn: [String]
    public let unconfirmedOwn: PositionSaveKnewMap
    public let openReader: Bool
    public let isNewest: Bool

    public init(
        answer: [PositionSaveRefusalPosition],
        cleared: String? = nil,
        save: PositionSaveRefusalSave,
        laterOwn: [String],
        unconfirmedOwn: PositionSaveKnewMap,
        openReader: Bool,
        isNewest: Bool
    ) {
        self.answer = answer
        self.cleared = cleared
        self.save = save
        self.laterOwn = laterOwn
        self.unconfirmedOwn = unconfirmedOwn
        self.openReader = openReader
        self.isNewest = isNewest
    }
}

/// Action chosen by the client on a `409 Conflict` position save refusal.
public enum PositionSaveRefusalAction: Codable, Sendable, Equatable {
    case ignore
    case acceptOnScreen(edition: String, save: String)
    case offer(edition: String, save: String)
    case resend(dropEditions: [String])
    case drop

    private enum CodingKeys: String, CodingKey {
        case kind
        case edition
        case save
        case dropEditions
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "ignore":
            self = .ignore
        case "acceptOnScreen":
            let edition = try container.decode(String.self, forKey: .edition)
            let save = try container.decode(String.self, forKey: .save)
            self = .acceptOnScreen(edition: edition, save: save)
        case "offer":
            let edition = try container.decode(String.self, forKey: .edition)
            let save = try container.decode(String.self, forKey: .save)
            self = .offer(edition: edition, save: save)
        case "resend":
            let dropEditions = try container.decode([String].self, forKey: .dropEditions)
            self = .resend(dropEditions: dropEditions)
        case "drop":
            self = .drop
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown PositionSaveRefusalAction kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .ignore:
            try container.encode("ignore", forKey: .kind)
        case .acceptOnScreen(let edition, let save):
            try container.encode("acceptOnScreen", forKey: .kind)
            try container.encode(edition, forKey: .edition)
            try container.encode(save, forKey: .save)
        case .offer(let edition, let save):
            try container.encode("offer", forKey: .kind)
            try container.encode(edition, forKey: .edition)
            try container.encode(save, forKey: .save)
        case .resend(let dropEditions):
            try container.encode("resend", forKey: .kind)
            try container.encode(dropEditions, forKey: .dropEditions)
        case .drop:
            try container.encode("drop", forKey: .kind)
        }
    }
}

/// An own save sent to the server whose `204` acknowledgement has not arrived yet.
public struct UnconfirmedOwnSave: Sendable, Equatable {
    public let edition: String
    public let saveID: String
    public let seq: Int64

    public init(edition: String, saveID: String, seq: Int64) {
        self.edition = edition
        self.saveID = saveID
        self.seq = seq
    }
}

/// Pure refusal classification and `knew`-map builder matching `docs/contracts/position-saves.json`.
public enum PositionSaveCheck {
    public static let maxKnewIDs = 64

    /// Classifies a `409 Conflict` answer following the 7-row client priority order.
    public static func classifyRefusal(_ input: PositionSaveRefusalCase) -> PositionSaveRefusalAction {
        let laterOwnSet = Set(input.laterOwn)
        let thisPos = input.answer.first { $0.edition == input.save.edition }
        let newest = input.answer.first
        let clearUnknown = input.cleared != nil && input.cleared != input.save.knewClear

        // Row 1: the answer holds a later save of this device.
        if input.answer.contains(where: { laterOwnSet.contains($0.save) }) {
            return .ignore
        }

        // Row 2: a waiting turn or offline finish that did not know about a clear is dropped.
        if clearUnknown && !input.openReader {
            return .drop
        }

        func isKnown(edition: String, id: String) -> Bool {
            id == input.save.id || (input.save.knew[edition]?.contains(id) ?? false)
        }

        let thisUnknown = thisPos.map { !isKnown(edition: $0.edition, id: $0.save) } ?? false
        let newestUnknownFinishOther = newest.map {
            $0.edition != input.save.edition && $0.finished && !isKnown(edition: $0.edition, id: $0.save)
        } ?? false

        // Row 3: another device's place in this edition is already on screen,
        // unless the newest position is an unknown finish in another edition (Row 4).
        if let thisPos, thisUnknown, thisPos.onScreen, !newestUnknownFinishOther {
            return .acceptOnScreen(edition: thisPos.edition, save: thisPos.save)
        }

        // Row 4: unknown finish in another edition, or another device's place here.
        if let newest, newestUnknownFinishOther {
            return .offer(edition: newest.edition, save: newest.save)
        }
        if let thisPos, thisUnknown {
            return .offer(edition: thisPos.edition, save: thisPos.save)
        }

        let goneEditions: [String]
        if input.answer.isEmpty {
            goneEditions = input.save.knew
                .compactMap { $0.value.isEmpty ? nil : $0.key }
                .sorted()
        } else if thisPos == nil, !(input.save.knew[input.save.edition]?.isEmpty ?? true) {
            goneEditions = [input.save.edition]
        } else {
            goneEditions = []
        }

        // Row 5: open reader learns an unknown clear and resends when still newest.
        if clearUnknown {
            return input.isNewest ? .resend(dropEditions: goneEditions) : .drop
        }

        // Row 6: cleared in this edition or everywhere without an unknown clear token.
        if !goneEditions.isEmpty {
            let allGoneUnconfirmedOwn = goneEditions.allSatisfy { edition in
                (input.save.knew[edition] ?? []).allSatisfy { id in
                    input.unconfirmedOwn[edition]?.contains(id) == true
                }
            }
            if (input.openReader || allGoneUnconfirmedOwn) && input.isNewest {
                return .resend(dropEditions: goneEditions)
            }
            return .drop
        }

        // Row 7: overtaken by another device's save or mark.
        return input.isNewest ? .resend(dropEditions: []) : .drop
    }

    /// Builds a bounded `knew` map, retaining confirmed ids first and evicting oldest unconfirmed own ids past `limit`.
    public static func buildKnew(
        confirmed: [String: String],
        unconfirmed: [UnconfirmedOwnSave],
        excluding saveID: String? = nil,
        limit: Int = maxKnewIDs
    ) -> PositionSaveKnewMap {
        guard limit > 0 else { return [:] }

        var knew: PositionSaveKnewMap = [:]
        var count = 0
        for edition in confirmed.keys.sorted() {
            guard count < limit, let id = confirmed[edition] else { break }
            knew[edition, default: []].append(id)
            count += 1
        }

        let remaining = limit - count
        guard remaining > 0 else { return knew }

        var latestByKey: [String: UnconfirmedOwnSave] = [:]
        for item in unconfirmed {
            if item.saveID == saveID { continue }
            if knew[item.edition]?.contains(item.saveID) == true { continue }
            let key = "\(item.edition)\u{0}\(item.saveID)"
            if let existing = latestByKey[key] {
                if item.seq > existing.seq {
                    latestByKey[key] = item
                }
            } else {
                latestByKey[key] = item
            }
        }

        let ordered = latestByKey.values.sorted { lhs, rhs in
            if lhs.seq != rhs.seq { return lhs.seq < rhs.seq }
            if lhs.edition != rhs.edition { return lhs.edition < rhs.edition }
            return lhs.saveID < rhs.saveID
        }

        for item in ordered.suffix(remaining) {
            knew[item.edition, default: []].append(item.saveID)
        }
        return knew
    }
}

/// Member-anchored page position (`at`) matching `taiyaku_core::MemberPage`.
public struct MemberPageAnchor: Codable, Sendable, Equatable, Hashable {
    public let sha256: String
    public let nth: Int
    public let page: Int
    public let half: String?

    public init(sha256: String, nth: Int, page: Int, half: String? = nil) {
        self.sha256 = sha256
        self.nth = nth
        self.page = page
        self.half = half
    }
}

/// Compact member entry persisted for offline member-page anchor capture.
public struct PersistedEditionMember: Codable, Sendable, Equatable, Hashable {
    public let sha256: String
    public let pages: Int

    public init(sha256: String, pages: Int) {
        self.sha256 = sha256
        self.pages = pages
    }
}

/// Persisted sidecar edition geometry used to capture and resolve member-page anchors offline.
public struct PersistedEditionLayout: Codable, Sendable, Equatable, Hashable {
    public let isRTL: Bool
    public let members: [PersistedEditionMember]
    public let spreads: [Int]
    public let isBook: Bool

    public init(
        isRTL: Bool,
        members: [PersistedEditionMember],
        spreads: [Int] = [],
        isBook: Bool = false
    ) {
        self.isRTL = isRTL
        self.members = members
        self.spreads = spreads
        self.isBook = isBook
    }

    public var totalPages: Int {
        members.reduce(0) { $0 + $1.pages }
    }

    public var epubRevision: String? {
        guard isBook,
              members.count == 1,
              let member = members.first,
              member.pages > 0,
              spreads.isEmpty
        else {
            return nil
        }
        return "epub-v1:\(member.sha256):\(member.pages)"
    }

    private struct ExpandedSlot {
        let page: Int
        let half: String?
    }

    private func expandedSlots() -> [ExpandedSlot] {
        let count = totalPages
        guard count > 0 else { return [] }
        let spreadSet = Set(spreads)
        let firstHalf = isRTL ? "right" : "left"
        let secondHalf = isRTL ? "left" : "right"

        var slots: [ExpandedSlot] = []
        slots.reserveCapacity(count + spreadSet.count)
        for page in 0..<count {
            if spreadSet.contains(page) {
                slots.append(ExpandedSlot(page: page, half: firstHalf))
                slots.append(ExpandedSlot(page: page, half: secondHalf))
            } else {
                slots.append(ExpandedSlot(page: page, half: nil))
            }
        }
        return slots
    }

    /// Converts a 0-based page index (or completion state) into a server slot index.
    public func slotIndex(forPage pageIndex: Int, isCompleted: Bool = false) -> Int? {
        let count = totalPages
        guard count > 0 else { return nil }
        if spreads.isEmpty {
            if isCompleted {
                return count - 1
            }
            return min(max(pageIndex, 0), count - 1)
        }
        let slots = expandedSlots()
        guard !slots.isEmpty else { return nil }
        if isCompleted {
            return slots.count - 1
        }
        let clampedPage = min(max(pageIndex, 0), count - 1)
        return slots.firstIndex { $0.page == clampedPage } ?? (slots.count - 1)
    }

    /// Builds the `MemberPageAnchor` for `slot` matching `taiyaku_core::Edition::member_page`.
    public func memberPage(forSlot slot: Int) -> MemberPageAnchor? {
        let targetPage: Int
        let targetHalf: String?
        if spreads.isEmpty {
            let count = totalPages
            guard slot >= 0, slot < count else { return nil }
            targetPage = slot
            targetHalf = nil
        } else {
            let slots = expandedSlots()
            guard slots.indices.contains(slot) else { return nil }
            targetPage = slots[slot].page
            targetHalf = slots[slot].half
        }

        var offset = 0
        var matchedIndex: Int?
        var localPage = 0
        for (index, member) in members.enumerated() {
            if targetPage < offset + member.pages {
                matchedIndex = index
                localPage = targetPage - offset
                break
            }
            offset += member.pages
        }
        guard let memberIndex = matchedIndex else { return nil }
        let member = members[memberIndex]
        let nth = members[..<memberIndex].filter { $0.sha256 == member.sha256 }.count
        return MemberPageAnchor(
            sha256: member.sha256,
            nth: nth,
            page: localPage,
            half: targetHalf
        )
    }

    /// Resolves `anchor` to its slot index in this layout matching `taiyaku_core::Edition::slot_of`.
    public func slotIndex(forAnchor anchor: MemberPageAnchor) -> Int? {
        guard anchor.nth >= 0, anchor.page >= 0 else { return nil }
        var offset = 0
        var seen = 0
        for member in members {
            if member.sha256 == anchor.sha256 {
                if seen == anchor.nth {
                    guard anchor.page < member.pages else { return nil }
                    let targetPage = offset + anchor.page
                    if spreads.isEmpty {
                        return (0..<totalPages).contains(targetPage) ? targetPage : nil
                    }
                    let slots = expandedSlots()
                    if let exact = slots.firstIndex(where: { $0.page == targetPage && $0.half == anchor.half }) {
                        return exact
                    }
                    return slots.firstIndex { $0.page == targetPage }
                }
                seen += 1
            }
            offset += member.pages
        }
        return nil
    }
}

/// Per-row checked-save metadata persisted alongside a pending `reading_progress` row.
public struct PendingProgressSaveMetadata: Sendable, Equatable {
    public let saveID: String?
    public let turnKnew: PositionSaveKnewMap?
    public let mayHaveArrived: Bool
    public let anchor: MemberPageAnchor?
    public let saveSeq: Int64
    public let knewClear: String?

    /// `true` for rows written before checked-save metadata existed (`saveID == nil && turnKnew == nil`).
    public var isPreUpgrade: Bool {
        saveID == nil && turnKnew == nil
    }

    public init(
        saveID: String? = nil,
        turnKnew: PositionSaveKnewMap? = nil,
        mayHaveArrived: Bool = false,
        anchor: MemberPageAnchor? = nil,
        saveSeq: Int64 = 0,
        knewClear: String? = nil
    ) {
        self.saveID = saveID
        self.turnKnew = turnKnew
        self.mayHaveArrived = mayHaveArrived
        self.anchor = anchor
        self.saveSeq = saveSeq
        self.knewClear = knewClear
    }
}

/// Compact `(edition, saveID)` pair preserved from a `409` answer so drawn offers record older entries too.
public struct PositionSaveAnswerEntry: Codable, Sendable, Equatable {
    public let edition: String
    public let saveID: String

    public init(edition: String, saveID: String) {
        self.edition = edition
        self.saveID = saveID
    }
}

/// Background `409` conflict offer persisted so cold offline relaunches still present the offer.
public struct PendingPositionOffer: Codable, Sendable, Equatable {
    public let volumeID: String
    public let sourceID: String
    public let refusedEditionKey: String
    public let offeredPosition: ReadingProgress
    public let offeredSaveID: String
    public let answerPositions: [PositionSaveAnswerEntry]
    public let seqFloor: Int64
    public let offeredClearedID: String?

    public init(
        volumeID: String,
        sourceID: String,
        refusedEditionKey: String,
        offeredPosition: ReadingProgress,
        offeredSaveID: String,
        answerPositions: [PositionSaveAnswerEntry],
        seqFloor: Int64 = 0,
        offeredClearedID: String? = nil
    ) {
        self.volumeID = volumeID
        self.sourceID = sourceID
        self.refusedEditionKey = refusedEditionKey
        self.offeredPosition = offeredPosition
        self.offeredSaveID = offeredSaveID
        self.answerPositions = answerPositions
        self.seqFloor = seqFloor
        self.offeredClearedID = offeredClearedID
    }

    private enum CodingKeys: String, CodingKey {
        case volumeID
        case sourceID
        case refusedEditionKey
        case offeredPosition
        case offeredSaveID
        case answerPositions
        case seqFloor
        case offeredClearedID
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.volumeID = try container.decode(String.self, forKey: .volumeID)
        self.sourceID = try container.decode(String.self, forKey: .sourceID)
        self.refusedEditionKey = try container.decode(String.self, forKey: .refusedEditionKey)
        self.offeredPosition = try container.decode(ReadingProgress.self, forKey: .offeredPosition)
        self.offeredSaveID = try container.decode(String.self, forKey: .offeredSaveID)
        self.answerPositions = try container.decode([PositionSaveAnswerEntry].self, forKey: .answerPositions)
        self.seqFloor = try container.decodeIfPresent(Int64.self, forKey: .seqFloor) ?? 0
        self.offeredClearedID = try container.decodeIfPresent(String.self, forKey: .offeredClearedID)
    }
}
