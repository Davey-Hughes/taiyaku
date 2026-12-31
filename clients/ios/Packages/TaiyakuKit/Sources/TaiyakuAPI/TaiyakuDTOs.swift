import Foundation
import CoreModels

/// Library entry returned inside `GET /api/library/status`.
public struct TaiyakuLibraryEntryDTO: Codable, Sendable, Equatable {
    public let id: Int
    public let name: String
    public let scanned: Bool

    public init(id: Int, name: String, scanned: Bool) {
        self.id = id
        self.name = name
        self.scanned = scanned
    }
}

/// Response body of `GET /api/library/status`.
public struct TaiyakuLibraryStatusDTO: Codable, Sendable, Equatable {
    public let libraries: [TaiyakuLibraryEntryDTO]
    public let restricted: Bool
    /// `nil` from a server that sends none, and from one whose arrangement
    /// cannot be read: the libraries are worth having without it.
    public let arrangement: [LibraryArrangementItem]?

    public init(
        libraries: [TaiyakuLibraryEntryDTO],
        restricted: Bool,
        arrangement: [LibraryArrangementItem]? = nil
    ) {
        self.libraries = libraries
        self.restricted = restricted
        self.arrangement = arrangement
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        libraries = try container.decode([TaiyakuLibraryEntryDTO].self, forKey: .libraries)
        restricted = try container.decode(Bool.self, forKey: .restricted)
        arrangement = (try? container.decodeIfPresent([LenientArrangementItem].self, forKey: .arrangement))?
            .compactMap(\.item)
    }

    /// An item of a kind this app does not know reads as none.
    private struct LenientArrangementItem: Decodable {
        let item: LibraryArrangementItem?

        private enum CodingKeys: String, CodingKey {
            case kind
        }

        init(from decoder: Decoder) throws {
            let kind = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
            item = ["group", "library"].contains(kind) ? try LibraryArrangementItem(from: decoder) : nil
        }
    }
}

/// Ordered search hit reference returned inside `GET /api/library/search`.
public enum TaiyakuSearchHitRefDTO: Codable, Sendable, Equatable {
    case series(id: Int)
    case unfiled(slug: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case id
        case slug
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "series":
            self = .series(id: try container.decode(Int.self, forKey: .id))
        case "unfiled":
            self = .unfiled(slug: try container.decode(String.self, forKey: .slug))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .kind,
                in: container,
                debugDescription: "Unknown search hit kind: \(kind)"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .series(let id):
            try container.encode("series", forKey: .kind)
            try container.encode(id, forKey: .id)
        case .unfiled(let slug):
            try container.encode("unfiled", forKey: .kind)
            try container.encode(slug, forKey: .slug)
        }
    }
}

/// Response body of `GET /api/library/series` and `GET /api/library/search`.
public struct TaiyakuLibraryGridDTO: Codable, Sendable, Equatable {
    public let series: [TaiyakuSeriesCardDTO]
    public let unfiled: [TaiyakuWorkCardDTO]
    public let searchVersion: Int?
    public let order: [TaiyakuSearchHitRefDTO]?

    public init(
        series: [TaiyakuSeriesCardDTO],
        unfiled: [TaiyakuWorkCardDTO],
        searchVersion: Int? = nil,
        order: [TaiyakuSearchHitRefDTO]? = nil
    ) {
        self.series = series
        self.unfiled = unfiled
        self.searchVersion = searchVersion
        self.order = order
    }

    private enum CodingKeys: String, CodingKey {
        case series
        case unfiled
        case searchVersion
        case order
    }

    private struct LenientHitRef: Decodable {
        let value: TaiyakuSearchHitRefDTO?

        private enum CodingKeys: String, CodingKey {
            case kind
            case id
            case slug
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            switch try container.decode(String.self, forKey: .kind) {
            case "series":
                value = .series(id: try container.decode(Int.self, forKey: .id))
            case "unfiled":
                value = .unfiled(slug: try container.decode(String.self, forKey: .slug))
            default:
                value = nil
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        series = try container.decode([TaiyakuSeriesCardDTO].self, forKey: .series)
        unfiled = try container.decode([TaiyakuWorkCardDTO].self, forKey: .unfiled)
        searchVersion = try container.decodeIfPresent(Int.self, forKey: .searchVersion)
        if container.contains(.order), !(try container.decodeNil(forKey: .order)) {
            var orderContainer = try container.nestedUnkeyedContainer(forKey: .order)
            var decoded: [TaiyakuSearchHitRefDTO] = []
            while !orderContainer.isAtEnd {
                // Skip unknown future kinds so an additive hit type does not break the grid decode.
                if let ref = try orderContainer.decode(LenientHitRef.self).value {
                    decoded.append(ref)
                }
            }
            order = decoded
        } else {
            order = nil
        }
    }
}

/// Series card returned by `GET /api/library/series`.
public struct TaiyakuSeriesCardDTO: Codable, Sendable, Equatable {
    public let id: Int
    public let title: String
    public let works: Int
    public let editions: Int
    public let aligned: Int
    public let added: Int
    public let unread: Int
    public let finished: Int?
    public let cover: String?
    public let author: String?

    public init(
        id: Int,
        title: String,
        works: Int,
        editions: Int,
        aligned: Int,
        added: Int,
        unread: Int,
        finished: Int? = nil,
        cover: String? = nil,
        author: String? = nil
    ) {
        self.id = id
        self.title = title
        self.works = works
        self.editions = editions
        self.aligned = aligned
        self.added = added
        self.unread = unread
        self.finished = finished
        self.cover = cover
        self.author = author
    }
}

/// Response body of `GET /api/library/series/{id}`.
public struct TaiyakuSeriesDetailDTO: Codable, Sendable, Equatable {
    public let series: TaiyakuSeriesCardDTO
    public let works: [TaiyakuWorkCardDTO]

    public init(series: TaiyakuSeriesCardDTO, works: [TaiyakuWorkCardDTO]) {
        self.series = series
        self.works = works
    }
}

/// Edition card returned inside `TaiyakuWorkCardDTO` from `/api/library/*`.
public struct TaiyakuEditionCardDTO: Codable, Sendable, Equatable {
    public let key: String
    public let label: String
    public let members: Int
    public let pages: Int
    public let missing: Int
    public let book: Bool?
    public let cover: String?
    public let author: String?

    public init(
        key: String,
        label: String,
        members: Int,
        pages: Int,
        missing: Int,
        book: Bool? = nil,
        cover: String? = nil,
        author: String? = nil
    ) {
        self.key = key
        self.label = label
        self.members = members
        self.pages = pages
        self.missing = missing
        self.book = book
        self.cover = cover
        self.author = author
    }
}

/// Work card returned in `GET /api/library/series`'s `unfiled` list or `/api/library/home`.
public struct TaiyakuWorkCardDTO: Codable, Sendable, Equatable {
    public let id: Int
    public let slug: String
    public let title: String
    public let volume: Double?
    public let volumeEnd: Double?
    public let aligned: Bool
    public let pages: Int
    public let opens: String
    public let unread: Bool
    public let finished: Bool?
    public let editions: [TaiyakuEditionCardDTO]
    public let author: String?
    public let cleared: String?
    /// Absent for an unread or finished work, where the newest position is in an edition `opens` does not name, and
    /// where the server cannot tell the place.
    public let place: ServerPlace?
    /// On the cards of `TaiyakuHomeListsDTO` alone, and absent there for a work in no series.
    public let seriesID: Int?
    /// On the cards of `TaiyakuHomeListsDTO` alone: what the server sorts them by.
    public let continuedAt: String?

    private enum CodingKeys: String, CodingKey {
        case id
        case slug
        case title
        case volume
        case volumeEnd = "volume_end"
        case aligned
        case pages
        case opens
        case unread
        case finished
        case editions
        case author
        case cleared
        case place
        case seriesID = "series_id"
        case continuedAt = "continued_at"
    }

    public init(
        id: Int,
        slug: String,
        title: String,
        volume: Double? = nil,
        volumeEnd: Double? = nil,
        aligned: Bool,
        pages: Int,
        opens: String,
        unread: Bool,
        finished: Bool? = nil,
        editions: [TaiyakuEditionCardDTO],
        author: String? = nil,
        cleared: String? = nil,
        place: ServerPlace? = nil,
        seriesID: Int? = nil,
        continuedAt: String? = nil
    ) {
        self.id = id
        self.slug = slug
        self.title = title
        self.volume = volume
        self.volumeEnd = volumeEnd
        self.aligned = aligned
        self.pages = pages
        self.opens = opens
        self.unread = unread
        self.finished = finished
        self.editions = editions
        self.author = author
        self.cleared = cleared
        self.place = place
        self.seriesID = seriesID
        self.continuedAt = continuedAt
    }
}

/// Response body of `GET /api/library/home`, without the lists that the app does not show.
public struct TaiyakuHomeListsDTO: Codable, Sendable, Equatable {
    public let continuing: [TaiyakuWorkCardDTO]

    public init(continuing: [TaiyakuWorkCardDTO]) {
        self.continuing = continuing
    }
}

/// Summary item returned by `GET /api/works`.
public struct TaiyakuWorkSummaryDTO: Codable, Sendable, Equatable {
    public let slug: String
    public let title: String
    public let series: String?
    public let volume: Double?
    public let editions: [String]
    public let cover: String?
    public let book: Bool?

    public init(
        slug: String,
        title: String,
        series: String? = nil,
        volume: Double? = nil,
        editions: [String],
        cover: String? = nil,
        book: Bool? = nil
    ) {
        self.slug = slug
        self.title = title
        self.series = series
        self.volume = volume
        self.editions = editions
        self.cover = cover
        self.book = book
    }
}

/// Reading order declared on a Taiyaku sidecar (`"rtl"` or `"ltr"`).
public enum TaiyakuReadingDirection: String, Codable, Sendable, Equatable {
    case rtl
    case ltr
}

/// Top-level `work` metadata block in `GET /api/works/{slug}`.
public struct TaiyakuWorkInfo: Codable, Sendable, Equatable {
    public let title: String
    public let reading: TaiyakuReadingDirection

    public init(title: String, reading: TaiyakuReadingDirection) {
        self.title = title
        self.reading = reading
    }
}

/// Single archive or directory member inside a sidecar edition.
public struct TaiyakuMember: Codable, Sendable, Equatable {
    public let path: String
    public let sha256: String
    public let pages: Int

    public init(path: String, sha256: String, pages: Int) {
        self.path = path
        self.sha256 = sha256
        self.pages = pages
    }
}

/// Single slot entry produced by expanding an edition's pages and spread flags.
public struct TaiyakuExpandedSlot: Sendable, Equatable {
    public let page: Int
    public let half: String?

    public init(page: Int, half: String? = nil) {
        self.page = page
        self.half = half
    }
}

/// Edition entry inside `GET /api/works/{slug}`.
public struct TaiyakuSidecarEdition: Codable, Sendable, Equatable {
    public let label: String
    public let members: [TaiyakuMember]
    public let spreads: [Int]
    public let credits: [Int]
    public let book: Bool?

    public var totalPages: Int {
        members.reduce(0) { $0 + $1.pages }
    }

    public var isBook: Bool {
        if let book {
            return book
        }
        return !members.isEmpty && members.allSatisfy { $0.path.lowercased().hasSuffix(".epub") }
    }

    /// Canonical EPUB end-observation revision (`epub-v1:<sha256>:<pages>`) matching
    /// `taiyaku_library::EndObservation::epub_revision`.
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

    /// Expands page indices into alignment/progress slots matching `taiyaku_core::slot::expand`.
    public func expandedSlots(reading: TaiyakuReadingDirection) -> [TaiyakuExpandedSlot] {
        let count = totalPages
        guard count > 0 else { return [] }
        let spreadSet = Set(spreads)
        let firstHalf = reading == .rtl ? "right" : "left"
        let secondHalf = reading == .rtl ? "left" : "right"

        var slots: [TaiyakuExpandedSlot] = []
        slots.reserveCapacity(count + spreadSet.count)
        for page in 0..<count {
            if spreadSet.contains(page) {
                slots.append(TaiyakuExpandedSlot(page: page, half: firstHalf))
                slots.append(TaiyakuExpandedSlot(page: page, half: secondHalf))
            } else {
                slots.append(TaiyakuExpandedSlot(page: page, half: nil))
            }
        }
        return slots
    }

    /// Converts a server slot index into a 0-based page index.
    public func pageIndex(forSlot slot: Int, reading: TaiyakuReadingDirection) -> Int {
        let count = totalPages
        guard count > 0 else { return max(0, slot) }
        if spreads.isEmpty {
            return min(max(slot, 0), count - 1)
        }
        let slots = expandedSlots(reading: reading)
        let clampedSlot = min(max(slot, 0), slots.count - 1)
        return slots[clampedSlot].page
    }

    /// Converts a 0-based page index (or completion state) into a server slot index.
    public func slotIndex(
        forPage pageIndex: Int,
        isCompleted: Bool = false,
        reading: TaiyakuReadingDirection
    ) -> Int? {
        let count = totalPages
        guard count > 0 else { return nil }
        if spreads.isEmpty {
            if isCompleted {
                return count - 1
            }
            return min(max(pageIndex, 0), count - 1)
        }
        let slots = expandedSlots(reading: reading)
        guard !slots.isEmpty else { return nil }
        if isCompleted {
            return slots.count - 1
        }
        let clampedPage = min(max(pageIndex, 0), count - 1)
        return slots.firstIndex { $0.page == clampedPage } ?? (slots.count - 1)
    }

    /// Builds the `MemberPage` anchor (`at`) for `slot` matching `taiyaku_core::Edition::member_page`.
    public func memberPage(forSlot slot: Int, reading: TaiyakuReadingDirection) -> TaiyakuMemberPageDTO? {
        let targetPage: Int
        let targetHalf: String?
        if spreads.isEmpty {
            let count = totalPages
            guard slot >= 0, slot < count else { return nil }
            targetPage = slot
            targetHalf = nil
        } else {
            let slots = expandedSlots(reading: reading)
            guard slots.indices.contains(slot) else { return nil }
            targetPage = slots[slot].page
            targetHalf = slots[slot].half
        }

        guard let place = placeInMembers(ofPage: targetPage) else { return nil }
        let member = members[place.member]
        let nth = members[..<place.member].filter { $0.sha256 == member.sha256 }.count
        return TaiyakuMemberPageDTO(
            sha256: member.sha256,
            nth: nth,
            page: place.page,
            half: targetHalf
        )
    }

    /// The index of the member holding a page of the edition, and the page's place in it. `nil` out of range.
    private func placeInMembers(ofPage page: Int) -> (member: Int, page: Int)? {
        guard page >= 0 else { return nil }
        var local = page
        for (index, member) in members.enumerated() {
            if local < member.pages { return (index, local) }
            local -= member.pages
        }
        return nil
    }

    /// The page by its member file and its place there, as page matching names it. `nil` out of range and for a page
    /// in `spreads`: a joined spread lines up with no single page.
    public func pageRef(forPage page: Int) -> PageRef? {
        guard !spreads.contains(page), let place = placeInMembers(ofPage: page) else { return nil }
        return PageRef(sha256: members[place.member].sha256, page: place.page)
    }

    /// Converts this sidecar edition into a compact `PersistedEditionLayout` for offline anchor capture.
    public func persistedLayout(reading: TaiyakuReadingDirection) -> PersistedEditionLayout {
        PersistedEditionLayout(
            isRTL: reading == .rtl,
            members: members.map { PersistedEditionMember(sha256: $0.sha256, pages: $0.pages) },
            spreads: spreads,
            isBook: isBook
        )
    }

    /// Resolves a member-page anchor to its slot index in this edition matching `taiyaku_core::Edition::slot_of`.
    public func slotIndex(forAnchor anchor: TaiyakuMemberPageDTO, reading: TaiyakuReadingDirection) -> Int? {
        persistedLayout(reading: reading).slotIndex(forAnchor: anchor.anchor)
    }

    public init(
        label: String,
        members: [TaiyakuMember],
        spreads: [Int] = [],
        credits: [Int] = [],
        book: Bool? = nil
    ) {
        self.label = label
        self.members = members
        self.spreads = spreads
        self.credits = credits
        self.book = book
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.label = try container.decode(String.self, forKey: .label)
        self.members = try container.decode([TaiyakuMember].self, forKey: .members)
        self.spreads = try container.decodeIfPresent([Int].self, forKey: .spreads) ?? []
        self.credits = try container.decodeIfPresent([Int].self, forKey: .credits) ?? []
        self.book = try container.decodeIfPresent(Bool.self, forKey: .book)
    }

    private enum CodingKeys: String, CodingKey {
        case label
        case members
        case spreads
        case credits
        case book
    }
}

/// Solver parameters recorded on an alignment edge.
public struct TaiyakuSolverInfo: Codable, Sendable, Equatable {
    public let hash: String
    public let floor: Double

    public init(hash: String, floor: Double) {
        self.hash = hash
        self.floor = floor
    }
}

/// Quality summary recorded on an alignment edge.
public struct TaiyakuQuality: Codable, Sendable, Equatable {
    public let verdict: String
    public let slots: Int
    public let paired: Int
    public let avgRun: Double

    private enum CodingKeys: String, CodingKey {
        case verdict
        case slots
        case paired
        case avgRun = "avg_run"
    }

    public init(verdict: String, slots: Int, paired: Int, avgRun: Double) {
        self.verdict = verdict
        self.slots = slots
        self.paired = paired
        self.avgRun = avgRun
    }
}

/// One L0 alignment run in sidecar span notation (e.g. `"0-11"`, `"4R"`, `"45R-46L"`).
public struct TaiyakuRunEntry: Codable, Sendable, Equatable {
    public let a: String
    public let b: String?
    public let margin: Double?
    public let by: String?
    public let note: String?

    public init(
        a: String,
        b: String? = nil,
        margin: Double? = nil,
        by: String? = nil,
        note: String? = nil
    ) {
        self.a = a
        self.b = b
        self.margin = margin
        self.by = by
        self.note = note
    }
}

/// Alignment edge between two editions in `GET /api/works/{slug}`.
public struct TaiyakuAlignment: Codable, Sendable, Equatable {
    public let from: String
    public let to: String
    public let by: String?
    public let solver: TaiyakuSolverInfo?
    public let quality: TaiyakuQuality?
    public let runs: [TaiyakuRunEntry]

    public init(
        from: String,
        to: String,
        by: String? = nil,
        solver: TaiyakuSolverInfo? = nil,
        quality: TaiyakuQuality? = nil,
        runs: [TaiyakuRunEntry]
    ) {
        self.from = from
        self.to = to
        self.by = by
        self.solver = solver
        self.quality = quality
        self.runs = runs
    }
}

/// Decoded sidecar document returned by `GET /api/works/{slug}`.
public struct TaiyakuWorkDetail: Codable, Sendable, Equatable {
    public let taiyaku: Int
    public let work: TaiyakuWorkInfo
    public let editions: [String: TaiyakuSidecarEdition]
    public let hub: String
    public let alignments: [TaiyakuAlignment]

    public init(
        taiyaku: Int = 1,
        work: TaiyakuWorkInfo,
        editions: [String: TaiyakuSidecarEdition],
        hub: String,
        alignments: [TaiyakuAlignment] = []
    ) {
        self.taiyaku = taiyaku
        self.work = work
        self.editions = editions
        self.hub = hub
        self.alignments = alignments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.taiyaku = try container.decode(Int.self, forKey: .taiyaku)
        self.work = try container.decode(TaiyakuWorkInfo.self, forKey: .work)
        self.editions = try container.decode([String: TaiyakuSidecarEdition].self, forKey: .editions)
        self.hub = try container.decode(String.self, forKey: .hub)
        self.alignments = try container.decodeIfPresent([TaiyakuAlignment].self, forKey: .alignments) ?? []
    }

    private enum CodingKeys: String, CodingKey {
        case taiyaku
        case work
        case editions
        case hub
        case alignments
    }

    /// Builds a `PUT /api/works/{work}/progress` payload converting `pageIndex` (or
    /// `bookProgress` when provided for a book edition) into a server slot and attaching
    /// `at`, `end` observation when `isCompleted` is `true`, and optional `save`/`knew`.
    /// When `anchorOverride` is provided, re-resolves `slot` from the anchor and preserves
    /// that anchor on `at` (and comic `end.at`) across renumbered server sidecars.
    public func progressPayload(
        editionKey: String,
        pageIndex: Int,
        isCompleted: Bool,
        bookProgress: Double? = nil,
        anchorOverride: TaiyakuMemberPageDTO? = nil,
        save: String? = nil,
        knew: PositionSaveKnewMap? = nil,
        knewClear: KnewClearWire = .absent
    ) -> TaiyakuPutProgressRequestDTO? {
        guard let edition = editions[editionKey] else {
            return nil
        }
        let targetPageIndex: Int
        if edition.isBook, let bookProgress, bookProgress.isFinite, !isCompleted {
            let clamped = min(max(bookProgress, 0.0), 1.0)
            targetPageIndex = edition.totalPages > 1
                ? Int((clamped * Double(edition.totalPages - 1)).rounded())
                : 0
        } else {
            targetPageIndex = pageIndex
        }
        let slot: Int
        let at: TaiyakuMemberPageDTO?
        if let anchorOverride {
            if let anchoredSlot = edition.slotIndex(forAnchor: anchorOverride, reading: work.reading) {
                slot = anchoredSlot
                at = anchorOverride
            } else if let fallbackSlot = edition.slotIndex(
                forPage: targetPageIndex,
                isCompleted: isCompleted,
                reading: work.reading
            ) {
                slot = fallbackSlot
                at = edition.memberPage(forSlot: fallbackSlot, reading: work.reading)
            } else {
                return nil
            }
        } else {
            guard let computedSlot = edition.slotIndex(
                forPage: targetPageIndex,
                isCompleted: isCompleted,
                reading: work.reading
            ) else {
                return nil
            }
            slot = computedSlot
            at = edition.memberPage(forSlot: slot, reading: work.reading)
        }
        let end: TaiyakuEndObservationDTO?
        if isCompleted {
            if edition.isBook {
                end = edition.epubRevision.map {
                    TaiyakuEndObservationDTO(kind: "epub", at: nil, revision: $0)
                }
            } else if let at {
                end = TaiyakuEndObservationDTO(kind: "comic", at: at)
            } else {
                end = nil
            }
        } else {
            end = nil
        }
        return TaiyakuPutProgressRequestDTO(
            edition: editionKey,
            slot: slot,
            at: at,
            end: end,
            save: save,
            knew: knew,
            knewClear: knewClear
        )
    }
}

/// Member-anchored position metadata sent by `/api/works/{work}/progress`.
public struct TaiyakuMemberPageDTO: Codable, Sendable, Equatable {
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

    public init(_ anchor: MemberPageAnchor) {
        self.sha256 = anchor.sha256
        self.nth = anchor.nth
        self.page = anchor.page
        self.half = anchor.half
    }

    public var anchor: MemberPageAnchor {
        MemberPageAnchor(sha256: sha256, nth: nth, page: page, half: half)
    }
}

/// Completion observation recorded on a server progress row.
public struct TaiyakuEndObservationDTO: Codable, Sendable, Equatable {
    public let kind: String
    public let at: TaiyakuMemberPageDTO?
    public let revision: String?

    public init(kind: String, at: TaiyakuMemberPageDTO? = nil, revision: String? = nil) {
        self.kind = kind
        self.at = at
        self.revision = revision
    }
}

/// Per-edition reading position returned by `GET /api/works/{work}/progress` and `409 Conflict`.
public struct TaiyakuPositionDTO: Codable, Sendable, Equatable {
    public let edition: String
    public let slot: Int
    public let updated: String
    public let at: TaiyakuMemberPageDTO?
    public let end: TaiyakuEndObservationDTO?
    public let save: String?

    public init(
        edition: String,
        slot: Int,
        updated: String,
        at: TaiyakuMemberPageDTO? = nil,
        end: TaiyakuEndObservationDTO? = nil,
        save: String? = nil
    ) {
        self.edition = edition
        self.slot = slot
        self.updated = updated
        self.at = at
        self.end = end
        self.save = save
    }
}

/// Envelope returned by `GET /api/works/{work}/progress` on `200 OK` and `PUT` on `409 Conflict`.
public struct TaiyakuProgressResponseDTO: Codable, Sendable, Equatable {
    public let positions: [TaiyakuPositionDTO]
    public let cleared: String?

    public init(positions: [TaiyakuPositionDTO], cleared: String? = nil) {
        self.positions = positions
        self.cleared = cleared
    }
}

/// Progress positions and optional active clear id returned by `GET /progress` and `409 Conflict`.
public struct TaiyakuProgressState: Sendable, Equatable {
    public let positions: [TaiyakuPositionDTO]
    public let cleared: String?

    public init(positions: [TaiyakuPositionDTO], cleared: String? = nil) {
        self.positions = positions
        self.cleared = cleared
    }
}

/// Outcome of `PUT /api/works/{work}/progress`.
public enum TaiyakuPutProgressResult: Sendable, Equatable {
    case saved
    case conflict(TaiyakuProgressState)
}

/// Three-state wire encoding for `knew_clear` on `PUT /api/works/{work}/progress`.
public enum KnewClearWire: Sendable, Equatable {
    /// Omit `"knew_clear"` from JSON (pre-O928 or unchecked save).
    case absent
    /// Encode `"knew_clear": null` (clear-aware client knowing no clear).
    case null
    /// Encode `"knew_clear": "<id>"` (clear-aware client knowing `id`).
    case id(String)
}

/// Request body sent to `PUT /api/works/{work}/progress`.
public struct TaiyakuPutProgressRequestDTO: Codable, Sendable, Equatable {
    public let edition: String
    public let slot: Int
    public let at: TaiyakuMemberPageDTO?
    public let end: TaiyakuEndObservationDTO?
    public let save: String?
    public let knew: PositionSaveKnewMap?
    public let knewClear: KnewClearWire

    private enum CodingKeys: String, CodingKey {
        case edition
        case slot
        case at
        case end
        case save
        case knew
        case knewClear = "knew_clear"
    }

    public init(
        edition: String,
        slot: Int,
        at: TaiyakuMemberPageDTO? = nil,
        end: TaiyakuEndObservationDTO? = nil,
        save: String? = nil,
        knew: PositionSaveKnewMap? = nil,
        knewClear: KnewClearWire = .absent
    ) {
        self.edition = edition
        self.slot = slot
        self.at = at
        self.end = end
        self.save = save
        self.knew = knew
        self.knewClear = knewClear
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.edition = try container.decode(String.self, forKey: .edition)
        self.slot = try container.decode(Int.self, forKey: .slot)
        self.at = try container.decodeIfPresent(TaiyakuMemberPageDTO.self, forKey: .at)
        self.end = try container.decodeIfPresent(TaiyakuEndObservationDTO.self, forKey: .end)
        self.save = try container.decodeIfPresent(String.self, forKey: .save)
        self.knew = try container.decodeIfPresent(PositionSaveKnewMap.self, forKey: .knew)
        if container.contains(.knewClear) {
            if try container.decodeNil(forKey: .knewClear) {
                self.knewClear = .null
            } else {
                self.knewClear = .id(try container.decode(String.self, forKey: .knewClear))
            }
        } else {
            self.knewClear = .absent
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(edition, forKey: .edition)
        try container.encode(slot, forKey: .slot)
        try container.encodeIfPresent(at, forKey: .at)
        try container.encodeIfPresent(end, forKey: .end)
        try container.encodeIfPresent(save, forKey: .save)
        try container.encodeIfPresent(knew, forKey: .knew)
        switch knewClear {
        case .absent:
            break
        case .null:
            try container.encodeNil(forKey: .knewClear)
        case .id(let value):
            try container.encode(value, forKey: .knewClear)
        }
    }
}

/// Request body sent to `POST /api/library/marks`.
/// Server uses `#[serde(deny_unknown_fields)]` and requires all three fields.
public struct TaiyakuLibraryMarksRequestDTO: Codable, Sendable, Equatable {
    public let action: LibraryMarkAction
    public let works: [Int64]
    public let series: [Int64]

    public init(
        action: LibraryMarkAction,
        works: [Int64],
        series: [Int64] = []
    ) {
        self.action = action
        self.works = works
        self.series = series
    }
}

/// Outcome of `POST /api/library/marks`.
public enum TaiyakuPostLibraryMarksResult: Sendable, Equatable {
    case applied(clearID: String?)
    case notSupported
    case conflict(String)
    case invalid(String)
}
