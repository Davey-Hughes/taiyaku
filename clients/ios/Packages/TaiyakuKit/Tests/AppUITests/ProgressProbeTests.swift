import Foundation
import Testing
@testable import AppUI
import CoreModels
import Storage
import TaiyakuAPI

private func progressProbesEnabled() -> Bool {
    ProcessInfo.processInfo.environment["TAIYAKU_RUN_PROGRESS_PROBES"] == "1"
}

private struct ProbeSeededRNG: RandomNumberGenerator {
    var s: UInt64

    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func pick<T>(_ array: [T]) -> T {
        array[Int(next() % UInt64(array.count))]
    }

    mutating func below(_ upperBound: Int) -> Int {
        Int(next() % UInt64(upperBound))
    }
}

@Suite(
    "ProgressFuzz",
    .enabled(if: progressProbesEnabled(), "Opt-in probe suite; set TAIYAKU_RUN_PROGRESS_PROBES=1 to run.")
)
struct ProgressFuzz {
    nonisolated static let range: (Int, Int) = {
        let parts = (ProcessInfo.processInfo.environment["FUZZ_RANGE"] ?? "0-600")
            .split(separator: "-")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { return (0, 600) }
        return (parts[0], parts[1])
    }()
    nonisolated static let shards = 12

    @Test("FUZZ", arguments: 0..<ProgressFuzz.shards)
    func run(shard: Int) async throws {
        let env = ProcessInfo.processInfo.environment
        if let list = env["FUZZ_SEEDS"] {
            guard shard == 0 else { return }
            let repeats = max(0, Int((env["FUZZ_REPEAT"] ?? "10").trimmingCharacters(in: .whitespaces)) ?? 10)
            let seeds = list
                .split(separator: ",")
                .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            for _ in 0..<repeats {
                for seed in seeds {
                    try await ProgressSyncTests(checkedSaves: true).fuzzOne(seed: seed)
                }
            }
            return
        }
        var seed = Self.range.0 + shard
        while seed < Self.range.1 {
            try await ProgressSyncTests(checkedSaves: true).fuzzOne(seed: seed)
            seed += Self.shards
        }
    }
}

@Suite(
    "YSeqSuite",
    .enabled(if: progressProbesEnabled(), "Opt-in probe suite; set TAIYAKU_RUN_PROGRESS_PROBES=1 to run.")
)
struct YSeqSuite {
    @Test("YSEQ", arguments: 0..<12)
    func run(shard: Int) async throws {
        let env = ProcessInfo.processInfo.environment
        let kind = env["Y_KIND"] ?? "comic"
        let skew = Double(env["Y_SKEW"] ?? "0") ?? 0.0
        if let list = env["Y_SEQ"] {
            guard shard == 0 else { return }
            let repeats = max(0, Int((env["Y_REPEAT"] ?? "1").trimmingCharacters(in: .whitespaces)) ?? 1)
            for entry in list.split(separator: ";") {
                let parts = entry.split(separator: ":").map(String.init)
                guard parts.count == 2,
                      let total = Int(parts[0].trimmingCharacters(in: .whitespaces))
                else { continue }
                let tokens = parts[1].split(separator: " ").map(String.init)
                for _ in 0..<repeats {
                    try await ProgressSyncTests(checkedSaves: true).ySeq(
                        kind: kind,
                        total: total,
                        tokens: tokens,
                        skew: skew
                    )
                }
            }
            return
        }
        let parts = (env["Y_RANGE"] ?? "0-600")
            .split(separator: "-")
            .compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        let start = parts.count == 2 ? parts[0] : 0
        let end = parts.count == 2 ? parts[1] : 600
        var seed = start + shard
        while seed < end {
            var rng = ProbeSeededRNG(s: UInt64(seed) &* 104_729 &+ 7)
            let total = rng.pick([200, 200, 200, 200, 0, 250, 150, 1000])
            try await ProgressSyncTests(checkedSaves: true).ySeq(
                kind: kind,
                total: total,
                tokens: Self.sequence(&rng, kind: kind),
                skew: skew
            )
            seed += 12
        }
    }

    private static func sequence(_ rng: inout ProbeSeededRNG, kind: String) -> [String] {
        let slots = ["150", "195F", "199F", "199", "198", "196", "0", "195F", "199F"]
        var tokens: [String] = rng.pick([
            [], ["row10"], ["row10"], ["pend12"], ["pendE"], ["pend194"], ["rowF"], ["pendF"], ["pend12en"],
        ])
        if rng.below(2) == 0 { tokens.append("O" + rng.pick(slots)) }
        var isOpen = false
        var needsAnswer = false
        let count = 3 + rng.below(6)
        while tokens.count < count + 2 {
            if !isOpen {
                tokens.append(rng.pick(["E", "E", "E", "N"]))
                isOpen = true
                needsAnswer = true
                if rng.below(5) > 0 {
                    tokens.append("P")
                    needsAnswer = false
                }
                continue
            }
            if needsAnswer, rng.below(2) == 0 {
                tokens.append("P")
                needsAnswer = false
                continue
            }
            let pages = ["-2", "-1", "-2", "-1", "-6", "120", "12"]
            switch rng.below(32) {
            case 0...3: tokens.append("T" + rng.pick(pages))
            case 4...5: tokens.append("D" + rng.pick(pages))
            case 6...9: tokens += ["L", "O" + rng.pick(slots), "R"]
            case 10: tokens += ["L", "R"]
            case 11: tokens.append(rng.pick(["L", "R"]))
            case 12...13: tokens.append("O" + rng.pick(slots))
            case 14: tokens.append("Oe" + rng.pick(slots))
            case 15...18: tokens.append("W")
            case 19: tokens.append("F")
            case 20: tokens.append("X")
            case 21: tokens.append("A")
            case 22...23:
                tokens.append("C")
                isOpen = false
                if rng.below(4) == 0 {
                    tokens += [rng.pick(["Z-2", "W", "W"]), "Z" + rng.pick(["-2", "-6", "-1"])]
                }
            case 24...25: tokens.append("V" + rng.pick(["-1", "-1", "120", "150"]))
            case 26: tokens.append("Y"); needsAnswer = true
            case 27: tokens.append("K"); isOpen = false
            case 28: tokens.append("S")
            case 29: tokens.append("M")
            default: isOpen = false
            }
        }
        if needsAnswer, rng.below(3) > 0 { tokens.append("P") }
        return tokens
    }
}

extension ProgressSyncTests {
    @MainActor private final class FuzzTouch {
        var scrolled = false
    }

    @MainActor private final class FuzzTrace {
        var entries: [String] = []
        var isPrepared = false

        func append(_ entry: String) {
            entries.append(entry)
        }
    }

    /// What the person holding the device has seen and done, kept apart from what the app keeps.
    private struct FuzzPerson {
        /// Places this person has been at or has answered an offer of.
        var known: [String: Set<Int>] = ["raw": [], "en": []]
        /// Known places left behind for a later one. None may come back as the stored row or as an offer.
        var passed: [String: Set<Int>] = ["raw": [], "en": []]
        var last: [String: (page: Int, at: Date)] = [:]

        mutating func goes(to page: Int, in edition: String) {
            known[edition]!.insert(page)
            passed[edition] = known[edition]!.subtracting([page, 199])
        }
    }

    func fuzzOne(seed: Int) async throws {
        let envVars = ProcessInfo.processInfo.environment
        var rng = ProbeSeededRNG(s: UInt64(seed) &* 7919 &+ 13)
        let skew = envVars["FUZZ_SKEW"].flatMap(Double.init) ?? [0.0, 2.0, 60.0, -300.0, -2.0][seed % 5]
        server.setClock { Date().addingTimeInterval(skew) }
        server.setPrecise(seed % 4 < 2)
        let book = envVars["FUZZ_BOOK"] != nil
        if book { server.setBooksOnly(true) }
        let volume = book
            ? try addVolume("vol-1", mediaKind: .epub, otherComics: ["en"], otherKind: .epub)
            : try addVolume("vol-1", otherComics: ["en"])
        var me = self
        let trace = FuzzTrace()
        var person = FuzzPerson()
        var seen: Set<Int> = []
        var otherAt: [String: [Int: Date]] = ["raw": [:], "en": [:]]
        /// Positions another device left while this device's last row in the edition already had a later time.
        var hidden: Set<Int> = []
        var offered: Set<Int> = []
        /// Editions whose last page, left there unfinished by another device, this person has stood on or been offered since.
        var endSeen: Set<String> = []
        /// The same, where the app had that position when the person stood there, and those the person has since left.
        var endKnown: Set<String> = []
        var endPassed: Set<String> = []
        var endHidden: Set<String> = []
        /// Editions where another device came back to the last page after this person had been there with the app knowing it.
        var endAgain: Set<String> = []
        /// When another device last finished an edition, until this device replaces that.
        var finishLeft: [String: Date] = [:]
        /// Editions this person has turned a page in, or answered an offer in, since that finish.
        var turnedSince: Set<String> = []
        /// Editions whose finish this person was offered, opened at, or was standing at the end for when turning on.
        var finishShown: Set<String> = []
        /// Editions whose finish offer has been displayed on screen in the current reader.
        var finishOffered: Set<String> = []
        /// Finish editions valid just before `leave+return` during `prepare`, while `serverCheck` refreshes them.
        var preReturnFinish: Set<String> = []
        /// Editions whose cross-edition offer has been displayed on screen in the current reader.
        var crossEditionOffered: Set<String> = []
        /// Server newest edition valid just before `leave+return` during `prepare`, while `serverCheck` refreshes it.
        var preReturnNewest: Set<String> = []
        /// Save ids written as newest by another device, for validating offline persisted cross-edition offers.
        var otherNewestSaves: [String: Set<String>] = ["raw": [], "en": []]
        /// Save id of a persisted offer surfaced immediately on an offline open, cleared once it ends.
        var offlinePersistedOfferSaveID: String?
        /// When this person finished an edition here, until a later page there.
        var ownFinish: [String: Date] = [:]
        var ambiguousFinish: Set<String> = []
        var driftedEndOffer: Set<String> = []
        var otherWroteAt: [String: Date] = [:]
        var own = 1
        var other = 100
        var reader: ReaderProgressSession?
        var session: ReaderSession?
        var isShown = false
        var hasAccepted = false
        var at = 0
        var ed = "raw"
        var touch = FuzzTouch()
        var background = false
        var failing = Set<String>()
        var putFailingStatus = 503
        var putUnanswered = false
        var isPutAmbiguous: Bool { (failing.contains(put) && putFailingStatus == 502) || putUnanswered }
        var flushes: [Task<Void, Never>] = []
        var checked = 0
        var relaunches = 0
        var relaunchedAt = Date.distantPast
        var leftEdition: [String: Date] = [:]
        var closedAt = Date.distantPast
        var stats: [String: Int] = [:]
        var reported: Set<String> = []
        var violations: [String] = []
        let get = "GET /api/works/vol-1/progress"
        let detail = "GET /api/works/vol-1"
        let put = "PUT /api/works/vol-1/progress"

        func count(_ key: String) { stats[key, default: 0] += 1 }

        func report(_ kind: String, _ what: String) {
            let entry = "\(kind) \(what)"
            guard reported.insert(entry).inserted else { return }
            violations.append(entry)
            let eventLog = envVars["FUZZ_LOG"] != nil ? server.events.joined(separator: " | ") : ""
            print("VIOLATION \(entry) seed=\(seed) skew=\(skew) relaunches=\(relaunches) :: \(trace.entries.joined(separator: " ")) ## \(eventLog)")
        }

        func markFinish(_ edition: String) {
            ownFinish[edition] = Date()
            if isPutAmbiguous { ambiguousFinish.insert(edition) } else { ambiguousFinish.remove(edition) }
        }

        var closed: [ReaderProgressSession] = []

        func quiet() async {
            while let checkTask = reader?.serverCheck { await checkTask.value }
            for closedReader in closed {
                while let checkTask = closedReader.serverCheck { await checkTask.value }
            }
            closed = []
            for flushTask in flushes { await flushTask.value }
            flushes = []
            await me.env.waitForPendingProgressSyncs()
        }

        func check() throws {
            let all = server.replacedOverwrites
            for overwrite in all[checked...] where overwrite.oldSlot == 199 && !overwrite.oldFinish && !endSeen.contains(overwrite.edition) {
                if overwrite.newFinish { count("limit2"); continue }
                let tag = endAgain.contains(overwrite.edition)
                    ? "LOSTAGAIN"
                    : endHidden.contains(overwrite.edition) ? "BEHINDLOST" : "LOST"
                report(tag, "\(overwrite.edition) END to \(overwrite.newSlot)")
            }
            for overwrite in all[checked...] where overwrite.oldFinish && finishLeft[overwrite.edition] != nil {
                defer { finishLeft[overwrite.edition] = nil }
                if overwrite.newFinish { count("finishOverFinish"); continue }
                count("finishReplaced")
                if !turnedSince.contains(overwrite.edition) {
                    report("FINISHLOST", "\(overwrite.edition) \(overwrite.oldSlot)F to \(overwrite.newSlot)")
                } else if !finishShown.contains(overwrite.edition) {
                    report("FINISHUNSHOWN", "\(overwrite.edition) \(overwrite.oldSlot)F to \(overwrite.newSlot)")
                }
            }
            for overwrite in all[checked...] where overwrite.oldSlot >= 100 && overwrite.oldSlot != 199 && !overwrite.oldFinish && !seen.contains(overwrite.oldSlot) {
                if overwrite.newFinish { count("limit2"); continue }
                report(hidden.contains(overwrite.oldSlot) ? "BEHINDLOST" : "LOST", "\(overwrite.edition) \(overwrite.oldSlot) to \(overwrite.newSlot)")
            }
            checked = all.count
            if reader?.serverCheck == nil {
                preReturnFinish.removeAll()
                preReturnNewest.removeAll()
            }
            if let offer = reader?.offer {
                offered.insert(offer.pageIndex)
                if offer.isCompleted {
                    count("finishOffer")
                    if at == 199 { count("finishOfferAtEnd") }
                }
                if offer.pageIndex == 199, !offer.isCompleted {
                    count("endOffer")
                    if endKnown.contains(offer.editionKey) { report("ENDOFFERED", offer.editionKey) }
                }
                if offer.pageIndex < 100 { report("OWNOFFERED", "\(offer.editionKey) \(offer.pageIndex)") }
                if person.passed[offer.editionKey]!.contains(offer.pageIndex) {
                    report("PASSEDOFFERED", "\(offer.editionKey) \(offer.pageIndex)")
                }
                if let timestamp = otherAt[offer.editionKey]?[offer.pageIndex],
                   person.known[offer.editionKey]!.contains(where: {
                       $0 >= 100 && $0 != 199 && (otherAt[offer.editionKey]?[$0] ?? .distantPast) > timestamp
                   })
                {
                    report("STALEOFFER", "\(offer.editionKey) \(offer.pageIndex)")
                }
                if offer.editionKey != ed {
                    let isOfflinePersistedOffer = offlinePersistedOfferSaveID != nil
                        && reader?.activeOfferSaveID == offlinePersistedOfferSaveID
                        && otherNewestSaves[offer.editionKey]!.contains(offlinePersistedOfferSaveID!)
                    let isNewestOther = server.newestEdition() == offer.editionKey
                        || crossEditionOffered.contains(offer.editionKey)
                        || (reader?.serverCheck != nil && preReturnNewest.contains(offer.editionKey))
                        || isOfflinePersistedOffer
                    let isValidFinishOther = offer.isCompleted && (
                        finishLeft[offer.editionKey] != nil
                            || finishOffered.contains(offer.editionKey)
                            || (reader?.serverCheck != nil && preReturnFinish.contains(offer.editionKey))
                    )
                    if !isNewestOther && !isValidFinishOther {
                        report("WRONGEDITION", "\(offer.editionKey) in \(ed)")
                    }
                    if isNewestOther {
                        crossEditionOffered.insert(offer.editionKey)
                    }
                }
                if reader?.activeOfferSaveID != offlinePersistedOfferSaveID {
                    offlinePersistedOfferSaveID = nil
                }
                if offer.isCompleted, finishLeft[offer.editionKey] != nil {
                    finishOffered.insert(offer.editionKey)
                }
                if !background, isShown {
                    // Mirror `ServerPositionOfferPill`: record the offered save as known once rendered on screen.
                    reader?.markOfferDrawn()
                    // Keep `endKnown` only for positions the person stood at or answered so an unanswered
                    // 199 offer may still be re-offered when returning (`testUnshownPositionStaysUnshown`).
                    if !offer.isCompleted, offer.pageIndex >= 100, offer.pageIndex != 199 {
                        seen.insert(offer.pageIndex)
                    } else if offer.pageIndex == 199, !offer.isCompleted {
                        endSeen.insert(offer.editionKey)
                    } else if offer.isCompleted {
                        finishShown.insert(offer.editionKey)
                        finishOffered.insert(offer.editionKey)
                    }
                }
            } else {
                finishOffered.removeAll()
                crossEditionOffered.removeAll()
                offlinePersistedOfferSaveID = nil
            }
            for edition in ["raw", "en"] {
                guard let row = try me.stored(volume, edition: edition) else { continue }
                if row.pageIndex == 199, !row.isCompleted, endPassed.contains(edition), reader?.offer == nil {
                    report("ENDRESURRECTED", "\(edition) instead of \(person.last[edition]?.page ?? -1)")
                }
                if reader?.offer == nil, person.passed[edition]!.contains(row.pageIndex) {
                    report("RESURRECTED", "\(edition) \(row.pageIndex) instead of \(person.last[edition]?.page ?? -1)")
                }
                if row.pageIndex >= 100, !row.isCompleted,
                   let last = person.last[edition],
                   let written = otherAt[edition]?[row.pageIndex],
                   written < last.at,
                   !person.known[edition]!.contains(row.pageIndex),
                   !offered.contains(row.pageIndex),
                   relaunchedAt < last.at,
                   closedAt < last.at,
                   (leftEdition[edition] ?? .distantPast) < last.at
                {
                    report("SWALLOWED", "\(edition) \(last.page) by \(row.pageIndex)")
                }
            }
        }

        func hasStoredEnd(_ edition: String) -> Bool {
            (try? me.env.progressStore.fetchStoredProgress(volumeID: volume.id, editionKey: edition))
                .flatMap { $0 }
                .map {
                    !$0.needsSync
                        && $0.progress.pageIndex == 199
                        && !$0.progress.isCompleted
                        && $0.metadata.saveID == server.storedPosition(slug: "vol-1", edition: edition)?.save
                } ?? false
        }

        var glimpsedEnd = false

        func stand() {
            glimpsedEnd = false
            if at == 199 {
                endSeen.insert(ed)
                if hasStoredEnd(ed) { endKnown.insert(ed); count("endKnown") }
            }
        }

        func leave(turning: Bool) {
            if at == 199 {
                endSeen.insert(ed)
                if glimpsedEnd { endKnown.insert(ed); count("endGlimpsed") }
            }
            glimpsedEnd = false
            if turning, endKnown.contains(ed) { endPassed.insert(ed); count("endPassed") }
        }

        func page(_ index: Int) -> ReadingProgress {
            var progress = turn(
                volume,
                edition: ed,
                to: index,
                locator: book ? BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: Double(index) / 199) : nil
            )
            progress.isCompleted = index == 199
            return progress
        }

        func shown(_ index: Int) -> ReadingProgress {
            var progress = page(index)
            progress.isCompleted = false
            return progress
        }

        func genuine(_ index: Int, finishing: Bool = false, staying: Bool = false) {
            turnedSince.insert(ed)
            if let offer = reader?.offer, offer.isCompleted {
                finishShown.insert(offer.editionKey)
            } else if at == 199
                || ((try? me.stored(volume, edition: ed)).flatMap { $0 }?.isCompleted ?? false)
            {
                finishShown.insert(ed)
            }
            if !staying {
                if finishing {
                    markFinish(ed)
                } else {
                    ownFinish[ed] = nil
                    ambiguousFinish.remove(ed)
                }
                driftedEndOffer.remove(ed)
            }
            if let offer = reader?.offer, offer.pageIndex == 199, !offer.isCompleted {
                endSeen.insert(offer.editionKey)
                if reader?.activeOfferSaveID == server.storedPosition(slug: "vol-1", edition: offer.editionKey)?.save {
                    endKnown.insert(offer.editionKey)
                }
            }
            leave(turning: index != 199)
            if let offer = reader?.offer {
                seen.insert(offer.pageIndex)
                if !offer.isCompleted
                    || reader?.activeOfferSaveID == server.storedPosition(slug: "vol-1", edition: offer.editionKey)?.save
                {
                    person.known[offer.editionKey]!.insert(offer.pageIndex)
                }
                count("answered")
            }
            person.known[ed]!.insert(at)
            if at >= 100 { seen.insert(at) }
            at = index
            person.goes(to: index, in: ed)
            person.last[ed] = (index, Date())
        }

        func turnPage(_ activeReader: ReaderProgressSession) {
            own = own % 99 + 1
            switch Int.random(in: 0..<12, using: &rng) {
            case 0, 1:
                if activeReader.offer == nil, at != 0 {
                    person.known[ed]!.insert(at)
                    seen.insert(at)
                }
                if activeReader.offer != nil {
                    if driftedEndOffer.contains(ed) {
                        markFinish(ed)
                    } else {
                        ownFinish[ed] = nil
                        ambiguousFinish.remove(ed)
                    }
                }
                leave(turning: false)
                driftedEndOffer.remove(ed)
                finishOffered.removeAll()
                preReturnFinish.removeAll()
                crossEditionOffered.removeAll()
                preReturnNewest.removeAll()
                offlinePersistedOfferSaveID = nil
                leftEdition[ed] = Date()
                ed = ed == "raw" ? "en" : "raw"
                let landing = Int.random(in: 0..<4, using: &rng) == 0 ? 199 : own
                at = landing
                trace.append("change\(landing)\(ed)")
                if landing == 199 { count("landedAtEnd") }
                activeReader.readerMoved(to: page(landing))
                count("change")
            case 2, 3, 4:
                let target = at != 199 && Int.random(in: 0..<4, using: &rng) == 0 ? 199 : own
                trace.append("drift\(target)\(ed)")
                if activeReader.offer == nil, !hasAccepted {
                    genuine(target, finishing: target == 199)
                } else if !hasAccepted {
                    leave(turning: false)
                    at = target
                    if target == 199 {
                        driftedEndOffer.insert(ed)
                        count("driftedToEnd")
                    } else {
                        ownFinish[ed] = nil
                        driftedEndOffer.remove(ed)
                    }
                }
                activeReader.readerMoved(to: page(target), began: 0)
            case 5 where at != 199:
                trace.append("finish\(ed)")
                genuine(199, finishing: true)
                activeReader.readerMoved(to: page(199))
                count("finish")
                if let held = server.current(ed), activeReader.offer == nil {
                    seen.insert(held)
                    if held == 199 { endSeen.insert(ed) }
                }
            default:
                trace.append("turn\(own)\(ed)")
                genuine(own)
                activeReader.readerMoved(to: page(own))
            }
        }

        func otherWrites(settling: Bool = true) async {
            if settling { await quiet() }
            if Int.random(in: 0..<12, using: &rng) == 0 {
                try? check()
                trace.append("clear")
                server.note("clear")
                count("clear")
                server.clear(slug: "vol-1")
                seen.removeAll()
                otherAt = ["raw": [:], "en": [:]]
                hidden.removeAll()
                offered.removeAll()
                endSeen.removeAll()
                endKnown.removeAll()
                endPassed.removeAll()
                endHidden.removeAll()
                endAgain.removeAll()
                finishLeft = [:]
                turnedSince.removeAll()
                finishShown.removeAll()
                if let activeOffer = reader?.offer, activeOffer.isCompleted {
                    finishOffered = finishOffered.intersection([activeOffer.editionKey])
                } else {
                    finishOffered.removeAll()
                }
                if let activeOffer = reader?.offer, activeOffer.editionKey != ed {
                    crossEditionOffered = crossEditionOffered.intersection([activeOffer.editionKey])
                } else {
                    crossEditionOffered.removeAll()
                }
                ownFinish = [:]
                ambiguousFinish.removeAll()
                driftedEndOffer.removeAll()
                return
            }
            let edition = Int.random(in: 0..<2, using: &rng) == 0 ? "en" : "raw"
            otherWroteAt[edition] = Date()
            if Int.random(in: 0..<3, using: &rng) == 0 {
                try? check()
                let slot = Bool.random(using: &rng) ? 198 : 199
                trace.append("otherFIN\(slot)\(edition)")
                server.note("otherFIN\(slot)\(edition)")
                count("otherFinish\(slot)")
                otherAt[edition]![slot] = Date()
                offered.remove(slot)
                person.known[edition]!.remove(slot)
                person.passed[edition]!.remove(slot)
                seen.remove(slot)
                finishLeft[edition] = Date()
                turnedSince.remove(edition)
                finishShown.remove(edition)
                endSeen.remove(edition)
                endKnown.remove(edition)
                endPassed.remove(edition)
                endHidden.remove(edition)
                if let save = server.hold(
                    slug: "vol-1",
                    edition: edition,
                    slot: slot,
                    stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew)),
                    isCompleted: true
                ) {
                    otherNewestSaves[edition]!.insert(save)
                }
                return
            }
            try? check()
            finishLeft[edition] = nil
            if Int.random(in: 0..<3, using: &rng) == 0 {
                try? check()
                trace.append("otherEND\(edition)")
                server.note("otherEND\(edition)")
                count("otherEnd")
                otherAt[edition]![199] = Date()
                offered.remove(199)
                person.known[edition]!.remove(199)
                if endKnown.contains(edition) || glimpsedEnd && edition == ed { endAgain.insert(edition) }
                if edition == ed { glimpsedEnd = false }
                endSeen.remove(edition)
                endKnown.remove(edition)
                endPassed.remove(edition)
                endHidden.remove(edition)
                if reader != nil, ed == edition, at == 199 { endSeen.insert(edition) }
                if let row = try? me.stored(volume, edition: edition), row.updatedAt >= Date().addingTimeInterval(skew) {
                    endHidden.insert(edition)
                }
                if let save = server.hold(
                    slug: "vol-1",
                    edition: edition,
                    slot: 199,
                    stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew))
                ) {
                    otherNewestSaves[edition]!.insert(save)
                }
                return
            }
            other = other % 98 + 100
            trace.append("other\(other)\(edition)")
            server.note("other\(other)\(edition)")
            otherAt[edition]![other] = Date()
            if let row = try? me.stored(volume, edition: edition), row.updatedAt >= Date().addingTimeInterval(skew) {
                hidden.insert(other)
            }
            if let save = server.hold(
                slug: "vol-1",
                edition: edition,
                slot: other,
                stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew))
            ) {
                otherNewestSaves[edition]!.insert(save)
            }
        }

        func prepare(_ activeReader: ReaderProgressSession, _ activeSession: ReaderSession, mayMove: Bool) async throws {
            let env = me.env
            if Int.random(in: 0..<8, using: &rng) == 0 {
                if mayMove, Bool.random(using: &rng) {
                    touch.scrolled = true
                    turnPage(activeReader)
                }
                if book, !activeReader.hasMoved {
                    if activeSession.landAtEnd { at = 199 }
                    activeReader.show(shown(at))
                }
                trace.append("openedWithoutAnswer")
                activeReader.openedWithoutAnswer()
                offlinePersistedOfferSaveID = activeReader.offer != nil ? activeReader.activeOfferSaveID : nil
                isShown = true
                if !activeReader.hasMoved { stand() }
                count("openedWithoutAnswer")
                if !activeReader.hasMoved, !activeSession.landAtEnd, at != 0 {
                    person.known[ed]!.insert(at)
                    seen.insert(at)
                }
                return
            }
            trace.isPrepared = false
            let preparing = Task { @MainActor in
                let preparation = try await env.prepareTaiyakuReader(
                    for: volume,
                    currentEditions: activeSession.editions,
                    explicitEditionKey: activeSession.explicitEditionKey,
                    explicitPage: activeSession.explicitPage
                )
                trace.append("prepared")
                trace.isPrepared = true
                return preparation
            }
            if mayMove {
                if Int.random(in: 0..<3, using: &rng) == 0 {
                    for _ in 0..<Int.random(in: 1...3, using: &rng) {
                        if Bool.random(using: &rng) { try await Task.sleep(for: .milliseconds(1)) }
                        if trace.isPrepared, envVars["FUZZ_NOGAP"] != nil { break }
                        touch.scrolled = true
                        turnPage(activeReader)
                        try check()
                    }
                } else if Int.random(in: 0..<3, using: &rng) == 0 {
                    trace.append("scroll")
                    touch.scrolled = true
                    count("scroll")
                }
            }
            let prep = try await preparing.value
            var hadLeaveReturn = false
            let preLeaveFinishKeys = Set(finishLeft.keys)
            let preLeaveNewest = server.newestEdition()
            if Int.random(in: 0..<5, using: &rng) == 0 {
                hadLeaveReturn = true
                trace.append("leave+return")
                activeReader.sceneLeftForeground()
                await otherWrites(settling: false)
                activeReader.sceneReturnedToForeground()
            }
            switch Int.random(in: 0..<8, using: &rng) {
            case 1 where !mayMove || !activeReader.hasMoved:
                trace.append("loadError")
                isShown = false
                count("loadError")
                return
            default:
                break
            }
            isShown = true
            if !activeReader.hasMoved {
                ed = prep.resolvedEditionKey ?? "raw"
                at = book && activeSession.landAtEnd ? 199 : prep.resolvedPageIndex
                glimpsedEnd = !book && at == 199 && hasStoredEnd(ed)
                if !activeSession.landAtEnd {
                    seen.insert(at)
                    if at != 0 { person.goes(to: at, in: ed) }
                }
            }
            if at == activeSession.initialPage || !activeReader.hasMoved, !activeSession.landAtEnd, at != 0 {
                person.known[ed]!.insert(at)
                seen.insert(at)
            }
            trace.append(
                "opened@\(ed)\(at)(adopted \(prep.adoptedProgress.mapValues(\.pageIndex)) conflict \(prep.conflictingProgress.mapValues(\.pageIndex)) read \(prep.didReadServerPositions))"
            )
            if !activeReader.hasMoved { stand() }
            activeReader.show(shown(at))
            activeReader.opened(with: prep)
            offlinePersistedOfferSaveID = !prep.didReadServerPositions && activeReader.offer != nil
                ? activeReader.activeOfferSaveID
                : nil
            if hadLeaveReturn, activeReader.serverCheck != nil {
                preReturnFinish.formUnion(preLeaveFinishKeys)
                if let preLeaveNewest {
                    preReturnNewest.insert(preLeaveNewest)
                }
            }
        }

        for _ in 0..<40 {
            try await Task.sleep(for: .milliseconds(Int.random(in: 0...3, using: &rng)))
            switch Int.random(in: 0..<24, using: &rng) {
            case 0...4:
                if let activeReader = reader, !background, isShown { turnPage(activeReader) }
            case 5:
                if let activeReader = reader {
                    if background {
                        trace.append("return")
                        background = false
                        activeReader.sceneReturnedToForeground()
                    } else {
                        trace.append("leave")
                        background = true
                        activeReader.sceneLeftForeground()
                    }
                }
            case 6:
                if let activeReader = reader, background {
                    trace.append("return")
                    background = false
                    activeReader.sceneReturnedToForeground()
                }
            case 7, 8:
                if reader == nil || background { await otherWrites() }
            case 9:
                for route in [get, detail, put] {
                    if Bool.random(using: &rng) { failing.insert(route) } else { failing.remove(route) }
                }
                let status = Bool.random(using: &rng) ? 503 : 502
                putFailingStatus = status
                trace.append("fail\(failing.map { $0 == get ? "G" : $0 == detail ? "D" : "P" }.sorted())\(status)")
                server.setFailing(failing)
                server.setFailingStatus(status)
                if status == 502, failing.contains(put) {
                    for edition in ownFinish.keys where !server.isFinished(edition) {
                        ambiguousFinish.insert(edition)
                    }
                }
            case 10, 11:
                failing = []
                putFailingStatus = 503
                putUnanswered = false
                trace.append("ok")
                server.setFailing([])
                server.setUnanswered([])
            case 12:
                if let activeReader = reader, !background, isShown, let offer = activeReader.offer {
                    seen.insert(offer.pageIndex)
                    trace.append("accept")
                    count("accept")
                    if at != 0 { person.known[ed]!.insert(at) }
                    leave(turning: false)
                    driftedEndOffer.remove(ed)
                    ed = offer.editionKey
                    at = offer.pageIndex
                    hasAccepted = true
                    if at == 199, !offer.isCompleted {
                        endSeen.insert(ed)
                        if activeReader.activeOfferSaveID == server.storedPosition(slug: "vol-1", edition: ed)?.save {
                            endKnown.insert(ed)
                        }
                        endPassed.remove(ed)
                    }
                    person.goes(to: at, in: ed)
                    person.last[ed] = (at, Date())
                    turnedSince.insert(ed)
                    if offer.isCompleted {
                        finishShown.insert(ed)
                        if server.isFinished(ed) {
                            markFinish(ed)
                        }
                    } else {
                        ownFinish[ed] = nil
                        ambiguousFinish.remove(ed)
                    }
                    _ = activeReader.acceptOffer()
                }
            case 13:
                if let activeReader = reader, !background, isShown, let offer = activeReader.offer {
                    trace.append("dismiss\(at)")
                    count("dismiss")
                    if activeReader.keepsServerOnDismiss {
                        // Dismissing an unmoved adopted-finish notice leaves the finish standing with zero PUTs.
                        finishShown.insert(offer.editionKey)
                        seen.insert(offer.pageIndex)
                        if activeReader.activeOfferSaveID == server.storedPosition(slug: "vol-1", edition: offer.editionKey)?.save {
                            person.known[offer.editionKey]!.insert(offer.pageIndex)
                        }
                        count("answered")
                    } else {
                        genuine(at, staying: at == 199)
                    }
                    activeReader.dismissOffer()
                }
            case 14:
                if let activeReader = reader, !background {
                    trace.append("close")
                    closedAt = Date()
                    finishOffered.removeAll()
                    preReturnFinish.removeAll()
                    crossEditionOffered.removeAll()
                    preReturnNewest.removeAll()
                    offlinePersistedOfferSaveID = nil
                    if activeReader.offer != nil {
                        if driftedEndOffer.contains(ed) {
                            markFinish(ed)
                        } else {
                            ownFinish[ed] = nil
                            ambiguousFinish.remove(ed)
                        }
                    }
                    driftedEndOffer.removeAll()
                    activeReader.close()
                    if Bool.random(using: &rng) {
                        while let checkTask = activeReader.serverCheck { await checkTask.value }
                        trace.append("(waited)")
                    }
                    closed.append(activeReader)
                    reader = nil
                }
            case 15, 16, 17:
                if reader == nil {
                    let landAtEnd = Int.random(in: 0..<5, using: &rng) == 0
                    let key: String? = Int.random(in: 0..<2, using: &rng) == 0 ? (Bool.random(using: &rng) ? "raw" : "en") : nil
                    let activeSession = me.env.makeReaderSession(
                        volume: me.env.continueReading.first(where: { $0.id == volume.id }) ?? volume,
                        editionKey: key,
                        landAtEnd: landAtEnd
                    )
                    session = activeSession
                    ed = activeSession.initialEditionKey ?? "raw"
                    at = activeSession.initialPage
                    trace.append("open@\(ed)\(at)\(landAtEnd ? "END" : "")\(key == nil ? "" : "!")")
                    if Int.random(in: 0..<5, using: &rng) == 0 {
                        await otherWrites()
                        count("lateStore")
                        _ = try? await me.env.prepareTaiyakuReader(
                            for: volume,
                            currentEditions: activeSession.editions,
                            explicitEditionKey: activeSession.explicitEditionKey,
                            explicitPage: activeSession.explicitPage
                        )
                        trace.append("(stored)")
                    }
                    if landAtEnd {
                        count("end")
                    } else if at >= 100, !seen.contains(at) {
                        count("openedUnshown")
                    }
                    let mine = FuzzTouch()
                    touch = mine
                    hasAccepted = false
                    isShown = true
                    let activeReader = ReaderProgressSession(
                        environment: me.env,
                        session: activeSession,
                        hasBeenScrolled: { mine.scrolled }
                    )
                    reader = activeReader
                    glimpsedEnd = !book && at == 199 && hasStoredEnd(ed)
                    activeReader.open()
                    try await prepare(activeReader, activeSession, mayMove: !book)
                }
            case 18:
                if let activeReader = reader, let activeSession = session, !background, !activeReader.hasMoved {
                    trace.append("tryAgain")
                    count("tryAgain")
                    activeReader.open()
                    try await prepare(activeReader, activeSession, mayMove: false)
                }
            case 19:
                trace.append("flush")
                let env = me.env
                if Bool.random(using: &rng) {
                    await env.syncPendingProgress()
                } else {
                    flushes.append(Task { @MainActor in await env.syncPendingProgress() })
                    trace.append("(not waited)")
                }
            case 20:
                let loss: LostAnswer = [.failure(.cancelled), .failure(.timedOut), .gateway(502), .gateway(504)]
                    .randomElement(using: &rng)!
                trace.append("unanswered")
                putUnanswered = true
                server.setUnanswered([put], by: loss)
                count("unanswered")
                for edition in ownFinish.keys where !server.isFinished(edition) {
                    ambiguousFinish.insert(edition)
                }
            case 21:
                guard relaunches < 2 else { break }
                await quiet()
                trace.append("relaunch")
                relaunches += 1
                relaunchedAt = Date()
                reader = nil
                background = false
                finishOffered.removeAll()
                preReturnFinish.removeAll()
                crossEditionOffered.removeAll()
                preReturnNewest.removeAll()
                offlinePersistedOfferSaveID = nil
                me = try me.relaunched()
            case 22:
                if let activeReader = reader, !background, isShown, Int.random(in: 0..<3, using: &rng) == 0 {
                    trace.append("handoff\(ed)")
                    genuine(199, finishing: true)
                    count("handoff")
                    if let held = server.current(ed) {
                        seen.insert(held)
                        if held == 199 { endSeen.insert(ed) }
                    }
                    me.env.completeVolumeForHandoff(
                        volume: volume,
                        editionKey: ed,
                        mediaKind: book ? .epub : .comic,
                        totalPages: 200,
                        finalChapterIndex: nil
                    )
                    closedAt = Date()
                    activeReader.close()
                    reader = nil
                }
            default:
                trace.append("quiet")
                await quiet()
            }
            try check()
        }

        failing = []
        putFailingStatus = 503
        putUnanswered = false
        server.setFailing([])
        server.setUnanswered([])
        trace.append("END")
        await quiet()
        await me.env.syncPendingProgress()
        try check()
        closedAt = Date()
        if reader?.offer != nil {
            if driftedEndOffer.contains(ed) {
                markFinish(ed)
            } else {
                ownFinish[ed] = nil
                ambiguousFinish.remove(ed)
            }
        }
        driftedEndOffer.removeAll()
        reader?.close()
        await quiet()
        await me.env.syncPendingProgress()
        await quiet()
        try check()

        for edition in ["raw", "en"] {
            guard let finishTime = ownFinish[edition],
                  otherWroteAt[edition] ?? .distantPast < finishTime,
                  let slot = server.current(edition),
                  !server.isFinished(edition)
            else { continue }
            if ambiguousFinish.contains(edition),
               server.puts.contains(where: { $0.body.edition == edition && $0.status == 409 })
            {
                continue
            }
            report(slot == 199 || slot < 100 ? "OWNFINISHLOST" : "OWNFINISHBEHIND", "\(edition) \(slot)")
        }

        if envVars["FUZZ_LOG"] != nil || envVars["TAIYAKU_PROBE_SUMMARY"] == "1" {
            let summary = stats.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            print("FUZZSTAT seed=\(seed) skew=\(skew) relaunches=\(relaunches) \(summary)")
        }

        #expect(
            violations.isEmpty,
            "ProgressFuzz seed=\(seed) skew=\(skew) violations: \(violations.joined(separator: "; "))"
        )
    }

    @MainActor private final class YView {
        var at = 0
        var ed = "raw"
        var alive = true
        var isReady = ProcessInfo.processInfo.environment["Y_READY"] != nil
    }

    func ySeq(kind: String, total totalCount: Int, tokens: [String], skew: Double = 0.0) async throws {
        let envVars = ProcessInfo.processInfo.environment
        let book = kind == "book"
        let spread = kind == "spread"
        server.setPrecise(true)
        server.setClock { Date().addingTimeInterval(skew) }
        if book { server.setBooksOnly(true) }
        let units = totalCount == 0 ? (book ? 1000 : 200) : totalCount
        let made = book
            ? try addVolume("vol-1", mediaKind: .epub, otherComics: ["en"], otherKind: .epub, pageCount: totalCount)
            : try addVolume("vol-1", otherComics: ["en"], pageCount: totalCount)
        let get = "GET /api/works/vol-1/progress"
        var failing = false
        var inBackground = false
        var view = YView()
        var reader: ReaderProgressSession?
        var session: ReaderSession?
        var old: [ReaderProgressSession] = []
        var offers: [String] = []
        var flags: [String] = []
        var checked = 0
        /// What the person did since another device left its last position, by edition.
        var did: [String: Set<String>] = ["raw": [], "en": []]
        var told: [String: Bool] = ["raw": false, "en": false]
        var last: [String: String] = [:]

        func index(_ raw: String) -> Int {
            raw.hasPrefix("-") ? units + Int(raw)! : Int(raw)!
        }

        func share(_ page: Int) -> Double {
            units > 1 ? Double(page) / Double(units - 1) : 1
        }

        func block(_ page: Int) -> Int {
            book ? Int((share(page) * 199).rounded()) : page
        }

        func place(_ pageNumber: Int, _ edition: String, reported: Bool) -> ReadingProgress {
            var page = pageNumber
            if spread, reported { page = pageNumber / 2 * 2 }
            let isLast = spread ? page + 2 >= units : page >= units - 1
            return ReadingProgress(
                volumeID: made.id,
                editionKey: edition,
                pageIndex: page,
                totalPages: reported ? units : totalCount,
                isCompleted: reported && isLast,
                updatedAt: Date(),
                bookLocator: book ? BookLocator(chapterIndex: 7, chapterProgress: 0.5, bookProgress: share(page)) : nil
            )
        }

        func newReader(end: Bool) throws {
            if let activeReader = reader {
                activeReader.close()
                old.append(activeReader)
            }
            inBackground = false
            let fresh = try env.catalogStore.fetchVolume(id: made.id, includeEPUB: true) ?? made
            let activeSession = env.makeReaderSession(
                volume: fresh,
                preferredMediaKind: book ? .epub : .comic,
                landAtEnd: end
            )
            let nextView = YView()
            nextView.at = end ? units - 1 : activeSession.initialPage
            nextView.ed = activeSession.initialEditionKey ?? "raw"
            view = nextView
            session = activeSession
            reader = ReaderProgressSession(environment: env, session: activeSession, isShowing: { [weak nextView] progress in
                guard let nextView, nextView.alive, nextView.isReady, progress.editionKey == nextView.ed else { return false }
                if book {
                    return min(39, block(nextView.at) / 5)
                        == min(39, Int(((progress.bookLocator?.bookProgress ?? 0) * 199).rounded()) / 5)
                }
                return spread ? nextView.at / 2 == progress.pageIndex / 2 : nextView.at == progress.pageIndex
            })
            reader?.open()
        }

        func note() {
            if let offer = reader?.offer {
                if !inBackground, view.isReady {
                    reader?.markOfferDrawn()
                }
                let label = "\(offer.editionKey)\(offer.pageIndex)\(offer.isCompleted ? "F" : "")"
                if offers.last != label { offers.append(label) }
                told[offer.editionKey] = true
            }
            let all = server.replacedOverwrites
            for overwrite in all[checked...] where overwrite.oldFinish && !overwrite.newFinish {
                let actions = did[overwrite.edition]!
                let actionLabel = actions.isEmpty ? "NOTHING" : actions.sorted().joined(separator: "+")
                let toldLabel = told[overwrite.edition]! ? "told" : "untold"
                flags.append("FINISHGONE(\(overwrite.edition)\(overwrite.oldSlot)F>\(overwrite.newSlot),\(actionLabel),\(toldLabel))")
            }
            checked = all.count
        }

        func quiet() async {
            for _ in 0..<2 {
                while let checkTask = reader?.serverCheck { await checkTask.value }
                for closedReader in old {
                    while let checkTask = closedReader.serverCheck { await checkTask.value }
                }
                await env.waitForPendingProgressSyncs()
            }
            note()
        }

        func seed(_ page: Int, finished: Bool, pending: Bool, edition: String = "raw") throws {
            var progress = place(page, edition, reported: true)
            progress.isCompleted = finished
            progress.updatedAt = Date().addingTimeInterval(-600)
            try env.progressStore.saveProgress(progress, needsSync: pending)
        }

        /// The last reader turned here while the server could not be read.
        func leftWaiting(_ target: String, edition: String = "raw") async throws {
            try seed(10, finished: false, pending: false, edition: edition)
            server.setFailing([get])
            let offlineReader = ReaderProgressSession(
                environment: env,
                session: env.makeReaderSession(volume: made, editionKey: edition)
            )
            offlineReader.open()
            offlineReader.readerMoved(to: place(11, edition, reported: true))
            offlineReader.openedWithoutAnswer()
            offlineReader.readerMoved(to: place(index(target), edition, reported: true))
            offlineReader.close()
            while let checkTask = offlineReader.serverCheck { await checkTask.value }
            await env.waitForPendingProgressSyncs()
            server.setFailing([])
            last[edition] = target
        }

        for token in tokens {
            server.note("[\(token)]")
            let rest = String(token.dropFirst())
            switch token {
            case "row10":
                try seed(10, finished: false, pending: false)
                server.hold(
                    slug: "vol-1",
                    edition: "raw",
                    slot: 10,
                    stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew - 600))
                )
            case "rowF":
                try seed(units - 1, finished: true, pending: false)
                server.hold(
                    slug: "vol-1",
                    edition: "raw",
                    slot: 199,
                    stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew - 600)),
                    isCompleted: true
                )
            case "pend12":
                try await leftWaiting("12")
            case "pend194":
                try await leftWaiting("-6")
            case "pendE", "pendF":
                try await leftWaiting("-1")
            case "pend12en":
                try await leftWaiting("12", edition: "en")
            case "E", "N":
                note()
                try newReader(end: token == "E")
            case "Y":
                reader?.open()
            case "P":
                guard let activeReader = reader, let activeSession = session else { break }
                do {
                    let prep = try await env.prepareTaiyakuReader(
                        for: activeSession.volume,
                        currentEditions: activeSession.editions,
                        explicitEditionKey: activeSession.explicitEditionKey,
                        explicitPage: activeSession.explicitPage,
                        preferredMediaKind: activeSession.preferredMediaKind
                    )
                    if !activeReader.hasMoved {
                        view.ed = prep.resolvedEditionKey ?? "raw"
                        view.at = activeSession.landAtEnd ? units - 1 : min(prep.resolvedPageIndex, units - 1)
                        var shown = place(view.at, view.ed, reported: false)
                        shown.totalPages = book ? (totalCount == 0 ? 0 : totalCount) : totalCount
                        if totalCount == 0 && book { shown.pageIndex = 0 }
                        activeReader.show(shown)
                    }
                    activeReader.opened(with: prep)
                } catch {
                    activeReader.openedWithoutAnswer()
                }
                view.isReady = true
                note()
            case "L":
                inBackground = true
                reader?.sceneLeftForeground()
            case "R":
                inBackground = false
                reader?.sceneReturnedToForeground()
                note()
            case "W":
                await quiet()
            case "F":
                failing.toggle()
                server.setFailing(failing ? [get] : [])
            case "X":
                if let offer = reader?.offer {
                    did[offer.editionKey]!.insert("dismissed")
                    last[offer.editionKey] = "X"
                }
                reader?.dismissOffer()
                note()
            case "A":
                if let accepted = reader?.acceptOffer() {
                    view.at = min(units - 1, accepted.pageIndex)
                    did[accepted.editionKey]!.insert("accepted")
                    last[accepted.editionKey] = "A"
                }
                note()
            case "C":
                note()
                if let activeReader = reader {
                    activeReader.close()
                    view.alive = false
                    old.append(activeReader)
                }
                reader = nil
            case "S":
                await env.syncPendingProgress()
                note()
            case "M":
                note()
                await env.waitForPendingProgressSyncs()
                server.clear(slug: "vol-1")
                note()
                did["raw"] = []
                did["en"] = []
                told["raw"] = false
                told["en"] = false
            case "K":
                note()
                env.completeVolumeForHandoff(
                    volume: made,
                    editionKey: view.ed,
                    mediaKind: book ? .epub : .comic,
                    totalPages: units,
                    finalChapterIndex: book ? 9 : nil
                )
                did[view.ed]!.insert("handoff")
                last[view.ed] = "K"
                if let activeReader = reader {
                    activeReader.close()
                    view.alive = false
                    old.append(activeReader)
                }
                reader = nil
            default:
                if token.hasPrefix("B") {
                    server.hold(
                        slug: "vol-1",
                        edition: "raw",
                        slot: Int(rest.filter(\.isNumber))!,
                        stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew - 300)),
                        isCompleted: rest.hasSuffix("F")
                    )
                } else if token == "U" {
                    note()
                    var same = place(units - 1, view.ed, reported: true)
                    same.isCompleted = false
                    same.updatedAt = Date()
                    did[view.ed]!.insert("nudged")
                    reader?.readerMoved(to: same, began: ProcessInfo.processInfo.systemUptime)
                    note()
                } else if token.hasPrefix("Z") {
                    note()
                    old.last?.readerMoved(to: place(index(rest), view.ed, reported: true), began: 0)
                    note()
                } else if token.hasPrefix("O") {
                    note()
                    let isEn = rest.hasPrefix("e")
                    let slotSpec = isEn ? String(rest.dropFirst()) : rest
                    let edition = isEn ? "en" : "raw"
                    await env.waitForPendingProgressSyncs()
                    server.hold(
                        slug: "vol-1",
                        edition: edition,
                        slot: Int(slotSpec.filter(\.isNumber))!,
                        stamp: ProgressServerStub.preciseStamp(Date().addingTimeInterval(skew)),
                        isCompleted: slotSpec.hasSuffix("F")
                    )
                    note()
                    did[edition] = []
                    told[edition] = false
                    try await Task.sleep(for: .milliseconds(2))
                } else if let activeReader = reader {
                    note()
                    let targetPage = index(rest)
                    if token.hasPrefix("V") {
                        view.ed = view.ed == "raw" ? "en" : "raw"
                        view.at = targetPage
                        last[view.ed] = "V\(rest)"
                        activeReader.readerMoved(to: place(targetPage, view.ed, reported: true))
                    } else {
                        let same = spread ? view.at / 2 == targetPage / 2 : view.at == targetPage
                        view.at = targetPage
                        if !same {
                            did[view.ed]!.insert(token.hasPrefix("D") ? "scrolled" : "turned")
                            last[view.ed] = rest
                        }
                        let began = token.hasPrefix("D") ? 0 : ProcessInfo.processInfo.systemUptime
                        activeReader.readerMoved(to: place(targetPage, view.ed, reported: true), began: began)
                    }
                    note()
                }
            }
        }

        func row(_ edition: String) -> String {
            ((try? stored(made, edition: edition)) ?? nil).map {
                "\($0.pageIndex)\($0.isCompleted ? "F" : "")"
                    + ($0.bookLocator.map { "@\(Int(($0.bookProgress * 199).rounded()))" } ?? "")
            } ?? "none"
        }

        func snap() throws -> String {
            let waiting = try env.progressStore.fetchUnsyncedProgress()
                .map { "\($0.editionKey)\($0.pageIndex)" }
                .joined(separator: ",")
            return "raw=\(server.state("vol-1", "raw"))/\(row("raw")) en=\(server.state("vol-1", "en"))/\(row("en")) wait=[\(waiting)]"
        }

        failing = false
        server.setFailing([])
        await quiet()
        let open = try snap()
        let offer = reader?.offer.map { "\($0.editionKey)\($0.pageIndex)\($0.isCompleted ? "F" : "")" } ?? "-"
        if let activeReader = reader {
            activeReader.close()
            view.alive = false
            old.append(activeReader)
        }
        reader = nil
        await quiet()
        let closed = try snap()
        await env.syncPendingProgress()
        await quiet()
        let flushed = try snap()
        let puts = server.writePuts.map { "\($0.body.edition)\($0.body.slot)\($0.body.end != nil ? "F" : "")" }
        let attemptsBefore = server.puts.count
        // A hold left behind would prevent this post-close save from even attempting PUT.
        env.saveProgress(place(77, "en", reported: true), sourceID: made.sourceID, seriesID: made.seriesID, debounceSync: false)
        await env.waitForPendingProgressSyncs()
        if server.puts.count == attemptsBefore { flags.append("HELD") }
        for idx in puts.indices.dropFirst() where puts[idx] == puts[idx - 1] {
            flags.append("TWICE\(puts[idx])")
        }

        let hardFailures = flags.filter { $0 == "HELD" || $0.contains("NOTHING") }
        if !hardFailures.isEmpty || envVars["Y_LOG"] != nil || envVars["TAIYAKU_PROBE_SUMMARY"] == "1" {
            let lastSummary = last.sorted { $0.key < $1.key }.map { $0.key + $0.value }.joined(separator: ",")
            let events = envVars["Y_LOG"] != nil
                ? " EVENTS " + server.events.filter { !$0.hasPrefix("GET ") || $0.contains("progress") }.joined(separator: " > ")
                : ""
            print(
                "YY|\(kind)|\(skew)|\(totalCount)|\(tokens.joined(separator: " "))|offers=\(offers.joined(separator: ","))|puts=\(puts.joined(separator: ","))|open \(offer) \(open)|closed \(closed)|flushed \(flushed)|last=\(lastSummary)|\(flags.joined(separator: " "))\(events)"
            )
        }

        #expect(
            hardFailures.isEmpty,
            "YSeq \(kind) skew=\(skew) total=\(totalCount) tokens=[\(tokens.joined(separator: " "))] failed: \(hardFailures.joined(separator: ", "))"
        )
    }
}
