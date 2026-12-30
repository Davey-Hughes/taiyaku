import CoreModels
import Foundation
import Observation

/// Decides what becomes of a reader's place while the server may hold a newer one.
///
/// The page never moves under the reader. When another device has read on, the server's position is kept,
/// and offered unless the reader is there already. The place on screen is sent only once the reader turns a
/// page or turns the offer down.
///
/// A position belongs to one edition. A reader that changes edition knows nothing of what the server holds
/// for the new one, so it starts again from asking.
struct ReaderPositionGate: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        /// The server has not answered yet. A reader that has not been moved follows its answer.
        case opening
        /// The server may have changed unseen: the app left the foreground, or the server did not answer.
        case unread
        case settled
        case offering(ReadingProgress)
        /// The reader closed with turns that still wait for the server's answer.
        case closing
        case closed
    }

    enum ServerAnswer: Equatable, Sendable {
        case unknown
        case notNewer
        case newer(ReadingProgress)
        /// Newer than the place the last reader settled on, but so is the turn it left. A reader opens at
        /// that turn. One nobody has moved takes the server's position if it is there already; otherwise
        /// only its user can choose between the two.
        case conflicting(ReadingProgress)
    }

    enum Action: Equatable, Sendable {
        case none
        case saveUnsent(ReadingProgress)
        case saveAndSend(ReadingProgress)
        /// Send whatever was saved while the server's position was unknown.
        case sendSaved
        /// Put the server's position in place of whatever was saved.
        case keepServer(ReadingProgress)
        /// Hold turns in the edition the reader has changed to, and ask what the server has for it.
        case askAgain
        /// Save and send a finish reached while drifting under an offer before asking about the new edition.
        case saveAndAskAgain(ReadingProgress)
    }

    private(set) var phase: Phase
    /// The place on screen.
    private(set) var place: ReadingProgress?
    private(set) var hasMoved = false
    /// The app has left the foreground since the server was asked, so an answer still to come, or the offer
    /// made of the last one, can be out of date.
    private(set) var isOutOfDate = false
    private let readsServer: Bool
    /// When the offer appeared, in system uptime.
    private var offeredAt: TimeInterval = 0
    /// The place on screen was reached since the offer appeared, by a scroll that was already under way.
    private var hasDriftedUnderOffer = false
    /// When the last offer was accepted, in system uptime.
    private var acceptedAt: TimeInterval = -.infinity
    /// The place on screen is where a change of edition landed. Nobody turned to it.
    private var isLandingPage = false
    private var lastReport: Report?

    /// What the reader reported: whether a book's end, and when its gesture began.
    private struct Report: Equatable, Sendable {
        var isAtEnd: Bool
        var began: TimeInterval
    }

    init(readsServer: Bool) {
        self.readsServer = readsServer
        phase = readsServer ? .opening : .settled
    }

    var offer: ReadingProgress? {
        guard case .offering(let server) = phase else { return nil }
        return server
    }

    /// Starts an opening, or starts it again for a reader nobody has moved. The last attempt may have had its
    /// answer and still shown nothing, and the next can end in another edition, where that answer says nothing.
    mutating func open() {
        switch phase {
        case .opening:
            break
        case .unread, .settled, .offering:
            guard readsServer, !hasMoved else { return }
        case .closing, .closed:
            return
        }
        phase = .opening
        isOutOfDate = false
    }

    /// Records where a reader that has not been moved stands.
    mutating func show(_ progress: ReadingProgress) {
        guard !hasMoved else { return }
        place = progress
    }

    /// `began` is the system uptime at which the gesture that turned the page began. It is `nil` while nobody has
    /// moved the reader since it opened: the report then says where it stands, which is nothing to save.
    mutating func moved(
        to progress: ReadingProgress,
        began gestureBegan: TimeInterval? = ProcessInfo.processInfo.systemUptime,
        now: Date = Date()
    ) -> Action {
        guard phase != .closed, phase != .closing else { return .none }
        let began = gestureBegan ?? 0
        let turnsToEnd = isTurnToEnd(progress, began: began) || isFirstMoveAtEnd(progress, began: gestureBegan)
        defer { lastReport = Report(isAtEnd: progress.isCompleted, began: began) }
        if readsServer, let place, place.editionKey != progress.editionKey {
            return changedEdition(landingOn: progress, now: now)
        }
        // Going to the server's position cuts short a scroll that can still report a page it was passing.
        guard began > acceptedAt else { return .none }
        let staysOnPage = isOnPlace(progress) && !turnsToEnd
        guard !(isLandingPage && staysOnPage) else { return .none }
        place = progress
        guard gestureBegan != nil else { return .none }
        hasMoved = true
        isLandingPage = false
        switch phase {
        case .opening, .unread, .closing:
            return .saveUnsent(progress)
        case .settled:
            return .saveAndSend(progress)
        case .offering:
            // A reader can report the same page again, as when its layout changes. Only a turn answers.
            guard !staysOnPage else { return .none }
            // A scroll under way goes on reporting pages over an offer nobody has had time to read. The
            // server's position stays in the store meanwhile, so that nothing is left to send over it.
            guard began > offeredAt else {
                hasDriftedUnderOffer = true
                return .none
            }
            return answerOffer(keeping: progress)
        case .closed:
            return .none
        }
    }

    /// `followsServer` is `false` when a reader that has not been moved stays where it is all the same:
    /// it opened at a place of its own, or a scroll has begun inside its first page.
    mutating func answered(
        _ answer: ServerAnswer,
        isOnScreen: Bool,
        followsServer: Bool = true,
        now: Date = Date(),
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Action {
        let kept = positionToKeep(from: answer, isOnScreen: isOnScreen, followsServer: followsServer)
        switch phase {
        case .settled, .closed:
            return .none
        case .offering:
            guard answer != .unknown else { return .none }
            isOutOfDate = false
            if let kept {
                return keep(kept.server, isHere: kept.isHere, at: uptime)
            }
            // Nothing newer than the offer leaves it standing. Anything else is on a screen turned to here,
            // and that turn goes out over it.
            return answer == .notNewer ? .none : dismiss(now: now)
        case .opening, .unread, .closing:
            guard answer != .unknown else {
                phase = phase == .closing ? .closed : .unread
                isOutOfDate = false
                return .none
            }
            if let kept {
                return keep(kept.server, isHere: kept.isHere, at: uptime)
            }
            guard !isOutOfDate else {
                phase = phase == .closing ? .closed : .unread
                isOutOfDate = false
                return .none
            }
            phase = phase == .closing ? .closed : .settled
            return .sendSaved
        }
    }

    /// Handles a live `409 Conflict` refusal arriving while the reader is already settled (or still opening/offering).
    mutating func refused(
        _ answer: ServerAnswer,
        isOnScreen: Bool,
        uptime: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> Action {
        guard phase != .closed else { return .none }
        let server: ReadingProgress
        switch answer {
        case .conflicting(let position), .newer(let position):
            server = position
        case .unknown, .notNewer:
            return .none
        }
        let isHere = isOnScreen || matchesPlaceOnScreen(server)
        return keep(server, isHere: isHere, at: uptime)
    }

    /// Whether `progress` matches the place currently shown on screen in this gate.
    func matchesPlaceOnScreen(_ progress: ReadingProgress) -> Bool {
        isOnPlace(progress) || isAtEnd(finishedAt: progress)
    }

    /// Returns `true` when turns must wait for the server again.
    mutating func leaveForeground() -> Bool {
        switch phase {
        case .settled:
            phase = .unread
            return true
        case .opening, .offering:
            isOutOfDate = true
            return false
        case .unread, .closing, .closed:
            return false
        }
    }

    /// Returns the position to go to.
    mutating func accept(uptime: TimeInterval = ProcessInfo.processInfo.systemUptime) -> ReadingProgress? {
        guard let server = offer else { return nil }
        settle()
        acceptedAt = uptime
        place = server
        isLandingPage = false
        return server
    }

    mutating func dismiss(keepServer: Bool = false, now: Date = Date()) -> Action {
        guard offer != nil else { return .none }
        if keepServer {
            settle()
            return .none
        }
        guard var kept = place else {
            settle()
            return phase == .settled ? .sendSaved : .none
        }
        // Choosing to stay is what makes this place newer than the server's.
        kept.updatedAt = now
        place = kept
        hasMoved = true
        isLandingPage = false
        return answerOffer(keeping: kept)
    }

    /// Clears a standing offer after an explicit completion or mark overruled the server's position.
    mutating func clearOffer() {
        guard case .offering = phase else { return }
        hasDriftedUnderOffer = false
        settle()
    }

    mutating func close(now: Date = Date()) -> Action {
        switch phase {
        case .opening, .unread:
            phase = hasMoved ? .closing : .closed
            // Closing asks the server for itself.
            isOutOfDate = false
        case .offering:
            phase = .closed
            // Reading to the end settles a volume, and the offer has kept that from being saved.
            if hasDriftedUnderOffer, var finished = place, finished.isCompleted {
                finished.updatedAt = now
                return .saveAndSend(finished)
            }
        case .settled:
            phase = .closed
        case .closing, .closed:
            break
        }
        return .none
    }

    /// The reader chose this edition, so the server's position there can only be offered, even when the
    /// first answer is still to come. An offer made for the edition left behind goes with it, unless the
    /// reader drifted to the end there while an offer was open.
    private mutating func changedEdition(landingOn progress: ReadingProgress, now: Date) -> Action {
        var driftedFinish: ReadingProgress?
        switch phase {
        case .closing, .closed:
            return .none
        case .opening:
            break
        case .offering:
            if hasDriftedUnderOffer, var finished = place, finished.isCompleted {
                finished.updatedAt = now
                driftedFinish = finished
            }
            hasDriftedUnderOffer = false
            phase = .unread
            isOutOfDate = false
        case .unread, .settled:
            phase = .unread
            isOutOfDate = false
        }
        place = progress
        hasMoved = true
        isLandingPage = true
        if let driftedFinish {
            return .saveAndAskAgain(driftedFinish)
        }
        return .askAgain
    }

    private mutating func show(offer newer: ReadingProgress, at uptime: TimeInterval) {
        if offer?.editionKey != newer.editionKey || offer?.pageIndex != newer.pageIndex {
            offeredAt = uptime
            hasDriftedUnderOffer = false
        }
        phase = .offering(newer)
    }

    /// Offers the server's position, unless the reader is there already or has closed.
    private mutating func keep(_ server: ReadingProgress, isHere: Bool, at uptime: TimeInterval) -> Action {
        var server = server
        if isHere {
            if isOnPlace(server), let exact = place?.bookLocator {
                // The server knows a place in a book only to the nearest text block.
                server.bookLocator = exact
            }
            if phase == .closing {
                phase = .closed
                isOutOfDate = false
            } else {
                settle()
            }
        } else if phase == .closing {
            phase = .closed
        } else {
            show(offer: server, at: uptime)
        }
        return .keepServer(server)
    }

    private mutating func answerOffer(keeping progress: ReadingProgress) -> Action {
        settle()
        return phase == .settled ? .saveAndSend(progress) : .saveUnsent(progress)
    }

    /// The reader knows the position it was compared with. Another device may have read on since the app left,
    /// so the server is then read again before anything is sent.
    private mutating func settle() {
        phase = isOutOfDate ? .unread : .settled
        isOutOfDate = false
    }

    /// The server's newer position, and whether the reader is there already. `nil` when the server has nothing
    /// newer, when an unmoved reader is opening there, or when the reader's own turn goes out over it.
    private func positionToKeep(
        from answer: ServerAnswer,
        isOnScreen: Bool,
        followsServer: Bool
    ) -> (server: ReadingProgress, isHere: Bool)? {
        let server: ReadingProgress
        switch answer {
        case .unknown, .notNewer:
            return nil
        case .newer(let position):
            // An unmoved reader is opening there, at a position already stored.
            guard phase != .opening || hasMoved || !followsServer else { return nil }
            server = position
        case .conflicting(let position):
            server = position
        }
        let isHere = isOnScreen || isOnPlace(server) || isAtEnd(finishedAt: server)
        // Only a page the reader turned to is sent over a position that is on screen, and never over a finish.
        let sendsTurn = isHere && hasMoved && !isLandingPage && !server.isCompleted
        return sendsTurn ? nil : (server, isHere)
    }

    /// A finish can name a page before the last: the web sends the first block on a book's last screen.
    private func isAtEnd(finishedAt server: ReadingProgress) -> Bool {
        guard server.isCompleted, let place, place.totalPages > 0 else { return false }
        return place.editionKey == server.editionKey && place.pageIndex >= place.totalPages - 1
    }

    /// Whether the reader has turned to a book's last page from one before it. Both can have the same block as their
    /// place. The report of a new layout has the time of the last gesture, and that of an opening has none before it.
    private func isTurnToEnd(_ progress: ReadingProgress, began: TimeInterval) -> Bool {
        guard progress.isCompleted, progress.bookLocator?.blockIndex != nil, let lastReport else { return false }
        return !lastReport.isAtEnd && began > max(lastReport.began, offeredAt)
    }

    /// Whether this is the first move in a book that opened on its last page, and leaves it there. Reading on there turns
    /// no page, and is told from the opening only by its gesture.
    private func isFirstMoveAtEnd(_ progress: ReadingProgress, began: TimeInterval?) -> Bool {
        began != nil && !hasMoved && progress.isCompleted && progress.bookLocator?.blockIndex != nil
            && lastReport?.isAtEnd == true
    }

    private func isOnPlace(_ progress: ReadingProgress) -> Bool {
        guard let place else { return false }
        // Without a page count, every place in a book is numbered as page 0.
        guard place.totalPages > 0 || place.bookLocator == nil else { return false }
        return place.editionKey == progress.editionKey && place.pageIndex == progress.pageIndex
    }
}

/// Saves one open reader's progress, asking the server for its position before sending a turn that could
/// replace one left by another device.
@MainActor
@Observable
final class ReaderProgressSession {
    @ObservationIgnored private var gate: ReaderPositionGate {
        didSet {
            if offer != gate.offer {
                offer = gate.offer
            }
        }
    }

    /// The newer position another device left on the server, while the reader has not answered the offer.
    ///
    /// Stored apart from `gate`, which changes with every page: the view that shows the offer resolves the
    /// neighbouring volumes each time it is redrawn.
    private(set) var offer: ReadingProgress?

    private let environment: AppEnvironment
    private let volume: Volume
    private let editionMediaKinds: [String: MediaKind]
    private let defaultMediaKind: MediaKind
    /// Where the reader opens. Its page is `unknownPage` at an end that has still to be found.
    private let openingPlace: ReadingProgress?
    private let readsServer: Bool
    /// The reader opens at a place given to it, such as the end of a volume reached by going back from the
    /// next one, and not where the server says.
    private let opensAtOwnPlace: Bool
    private let isShowing: @MainActor (ReadingProgress) -> Bool
    private let hasBeenScrolled: @MainActor () -> Bool
    private let holdOwner = UUID()
    /// Matches no stored page. `show` or a turn replaces it before the opening is answered.
    private static let unknownPage = -1
    @ObservationIgnored private var leftForeground = false
    @ObservationIgnored private(set) var serverCheck: Task<Void, Never>?
    @ObservationIgnored private var activePendingOffer: PendingPositionOffer?
    @ObservationIgnored private var hasDrawnCurrentOffer = false
    /// True while showing an adopted-finish notice on an unmoved open that follows the server.
    @ObservationIgnored private var isAdoptedFinishNotice = false
    /// True while `activePendingOffer` is an in-memory adopted-finish offer never persisted to disk.
    @ObservationIgnored private var isUnpersistedAdoptedFinishOffer = false
    /// Undrawn offer standing before a same-session `open()` re-prepare; prevents the first prep's
    /// `serverReadState = .finished` write from suppressing the same offer on the second prep.
    @ObservationIgnored private var reopenedUndrawnOffer: (
        offer: PendingPositionOffer,
        isAdoptedFinishNotice: Bool,
        isUnpersistedAdoptedFinish: Bool
    )?

    var isClosed: Bool {
        gate.phase == .closed || gate.phase == .closing
    }

    var isUnreadHold: Bool {
        gate.phase == .unread
    }

    var keepsServerOnDismiss: Bool {
        isAdoptedFinishNotice && !gate.hasMoved && !hasBeenScrolled()
    }

    var activeOfferSaveID: String? {
        activePendingOffer?.offeredSaveID
    }

    var currentEditionKey: String? {
        gate.place?.editionKey ?? openingPlace?.editionKey
    }

    var currentMediaKind: MediaKind {
        if let key = currentEditionKey {
            if let kind = editionMediaKinds[key] {
                return kind
            }
            if let kind = environment.mediaKind(forVolumeID: volume.id, editionKey: key) {
                return kind
            }
        }
        return defaultMediaKind
    }

    func isPositionOnScreen(_ position: ReadingProgress) -> Bool {
        isShowing(position) || gate.matchesPlaceOnScreen(position)
    }

    /// Records the currently offered server position as known once rendered.
    func markOfferDrawn() {
        guard let activeOffer = activePendingOffer, !hasDrawnCurrentOffer else { return }
        hasDrawnCurrentOffer = true
        environment.recordOfferDrawn(activeOffer)
    }

    /// Delivers a live `409 Conflict` offer to this open reader without marking the offered save known until drawn.
    func handleLiveRefusal(offer: PendingPositionOffer) {
        guard !isClosed else { return }
        if !offer.offeredPosition.isCompleted,
           let currentEditionKey,
           currentEditionKey != offer.refusedEditionKey
        {
            return
        }
        let isSameActiveOffer = activePendingOffer?.refusedEditionKey == offer.refusedEditionKey
            && activePendingOffer?.offeredSaveID == offer.offeredSaveID
            && gate.offer == offer.offeredPosition
        activePendingOffer = offer
        if !isSameActiveOffer {
            hasDrawnCurrentOffer = false
            isAdoptedFinishNotice = false
            isUnpersistedAdoptedFinishOffer = false
        }
        _ = gate.refused(.conflicting(offer.offeredPosition), isOnScreen: false)
    }

    /// Clears an active or drawn offer after explicit completion or mark overruling the server position.
    func clearOfferForCompletion(editionKey: String?, markingDrawn: Bool = false) {
        if let editionKey,
           let activeOffer = activePendingOffer,
           activeOffer.refusedEditionKey != editionKey
        {
            return
        }
        if let editionKey,
           activePendingOffer == nil,
           let currentEditionKey,
           currentEditionKey != editionKey
        {
            return
        }
        if markingDrawn, activePendingOffer != nil, !hasDrawnCurrentOffer {
            markOfferDrawn()
        }
        activePendingOffer = nil
        hasDrawnCurrentOffer = false
        isAdoptedFinishNotice = false
        isUnpersistedAdoptedFinishOffer = false
        gate.clearOffer()
    }

    /// Clears a matching active offer when a live `409` resolved silently as already on screen.
    func handleRefusalAcceptedOnScreen(edition: String) {
        if activePendingOffer?.refusedEditionKey == edition {
            activePendingOffer = nil
            hasDrawnCurrentOffer = false
            isUnpersistedAdoptedFinishOffer = false
        }
    }

    init(
        environment: AppEnvironment,
        session: ReaderSession,
        isShowing: @escaping @MainActor (ReadingProgress) -> Bool = { _ in false },
        hasBeenScrolled: @escaping @MainActor () -> Bool = { false }
    ) {
        self.environment = environment
        self.volume = session.volume
        self.editionMediaKinds = Dictionary(
            session.editions.map { ($0.key, $0.mediaKind) },
            uniquingKeysWith: { first, _ in first }
        )
        self.defaultMediaKind = session.preferredMediaKind ?? session.volume.mediaKind
        // The end of a book, or of a comic whose page count is unknown, is not known before it has loaded.
        // The session names another page until then, and a position stored there would count as seen.
        let opensAtUnknownEnd = session.landAtEnd && session.explicitPage == nil
        self.openingPlace = session.initialEditionKey.map { editionKey in
            ReadingProgress(
                volumeID: session.volume.id,
                editionKey: editionKey,
                pageIndex: opensAtUnknownEnd ? Self.unknownPage : session.initialPage,
                totalPages: session.editions.first(where: { $0.key == editionKey })?.pageCount ?? 0,
                bookLocator: session.initialBookLocator
            )
        }
        self.readsServer = session.source?.kind == .taiyaku
        self.opensAtOwnPlace = session.landAtEnd
            || session.explicitPage != nil
            || session.explicitBookLocator != nil
        self.isShowing = isShowing
        self.hasBeenScrolled = hasBeenScrolled
        self.gate = ReaderPositionGate(readsServer: readsServer)
    }

    /// Whether the page on screen has to stay. A long page can be scrolled a good way before it is turned,
    /// and nothing reports that.
    var hasMoved: Bool {
        gate.hasMoved || hasBeenScrolled()
    }

    // MARK: - Opening

    /// Holds turns until the server has said where it stands.
    func open() {
        if readsServer {
            environment.registerActiveReader(self, volumeID: volume.id, owner: holdOwner)
        }
        let priorUndrawnOffer: (
            offer: PendingPositionOffer,
            isAdoptedFinishNotice: Bool,
            isUnpersistedAdoptedFinish: Bool
        )?
        if readsServer, !gate.hasMoved, gate.phase != .closing, gate.phase != .closed,
           gate.offer != nil, !hasDrawnCurrentOffer, let activePendingOffer
        {
            priorUndrawnOffer = (
                offer: activePendingOffer,
                isAdoptedFinishNotice: isAdoptedFinishNotice,
                isUnpersistedAdoptedFinish: isUnpersistedAdoptedFinishOffer
            )
        } else {
            priorUndrawnOffer = nil
        }
        gate.open()
        // A downloaded comic is on screen before `show` is called, and its reader can change edition.
        if gate.place == nil, let openingPlace {
            gate.show(openingPlace)
        }
        guard gate.phase == .opening else { return }
        activePendingOffer = nil
        hasDrawnCurrentOffer = false
        isAdoptedFinishNotice = false
        isUnpersistedAdoptedFinishOffer = false
        reopenedUndrawnOffer = priorUndrawnOffer
        // The opening asks for itself, and can end in another edition than the one a check is about.
        serverCheck?.cancel()
        serverCheck = nil
        holdWhileOpening()
        // Opening at a stored server position shows it. Opening anywhere else does not.
        if opensAtOwnPlace {
            environment.compareAfresh(volumeID: volume.id, owner: holdOwner)
        }
        settleOnOpeningPlace()
    }

    func opened(with preparation: TaiyakuReaderPreparation, followsServer: Bool = true) {
        guard gate.phase == .opening else { return }
        let priorUndrawn = reopenedUndrawnOffer
        reopenedUndrawnOffer = nil
        let editionKey = gate.place?.editionKey ?? preparation.resolvedEditionKey
        guard preparation.didReadServerPosition(in: editionKey) else {
            if preparation.usesCheckedSaves,
               let persisted = environment.persistedPendingOffer(
                   for: volume.id,
                   editionKey: editionKey,
                   mediaKind: currentMediaKind
               )
            {
                deliverCheckedOffer(persisted)
                return
            }
            markOfflineOpeningPlaceShownIfInProgress()
            return settleOpening(.unknown)
        }
        let follows = followsServer && !opensAtOwnPlace && !hasBeenScrolled() && !gate.hasMoved
        if preparation.usesCheckedSaves {
            if let pendingOffer = editionKey.flatMap({ preparation.pendingOffersByEdition[$0] }) {
                deliverCheckedOffer(pendingOffer)
                return
            }
            if preparation.priorWasFinished {
                if !follows, let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }), !server.isCompleted {
                    handleNonFollowingAdopted(server, editionKey: editionKey, preparation: preparation)
                    return
                }
                if let priorUndrawn,
                   let server = preparation.adoptedProgress[priorUndrawn.offer.offeredPosition.editionKey],
                   server.isCompleted,
                   let dto = preparation.remotePositions.first(where: { $0.edition == server.editionKey }),
                   dto.save == priorUndrawn.offer.offeredSaveID,
                   !(gate.place?.editionKey == server.editionKey && isPositionOnScreen(server))
                {
                    if follows,
                       let editionKey,
                       editionKey != server.editionKey,
                       preparation.adoptedProgress[editionKey] != nil,
                       let openPosition = preparation.remotePositions.first(where: { $0.edition == editionKey })
                    {
                        environment.recordOpenedServerPositions(
                            [openPosition],
                            volumeID: volume.id,
                            sourceID: volume.sourceID,
                            seqFloor: preparation.observationSeqFloor
                        )
                    }
                    deliverCheckedOffer(
                        priorUndrawn.offer,
                        persist: false,
                        isAdoptedFinishNotice: priorUndrawn.isAdoptedFinishNotice && follows,
                        isUnpersistedAdoptedFinish: priorUndrawn.isUnpersistedAdoptedFinish
                    )
                    return
                }
                var positionsToRecord = preparation.remotePositions.first.flatMap {
                    $0.end != nil ? [$0] : nil
                } ?? []
                if follows {
                    if let editionKey,
                       let openPosition = preparation.remotePositions.first(where: { $0.edition == editionKey }),
                       !positionsToRecord.contains(where: { $0.edition == openPosition.edition })
                    {
                        positionsToRecord.append(openPosition)
                    }
                } else if let editionKey {
                    for pos in preparation.remotePositions where pos.edition == editionKey {
                        guard let mapped = preparation.mappedProgress(for: pos, volumeID: volume.id),
                              isPositionOnScreen(mapped)
                        else { continue }
                        if !positionsToRecord.contains(where: { $0.edition == pos.edition }) {
                            positionsToRecord.append(pos)
                        }
                    }
                }
                if !positionsToRecord.isEmpty {
                    environment.recordOpenedServerPositions(
                        positionsToRecord,
                        volumeID: volume.id,
                        sourceID: volume.sourceID,
                        seqFloor: preparation.observationSeqFloor
                    )
                }
                if let editionKey {
                    environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
                }
                if !follows,
                   let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }),
                   server.isCompleted
                {
                    settleOpening(.notNewer, followsServer: false)
                } else if let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }) {
                    settleOpening(.newer(server), followsServer: followsServer)
                } else {
                    settleOpening(.notNewer, followsServer: followsServer)
                }
                return
            }
            if let finish = preparation.adoptedFinishPosition {
                if gate.place?.editionKey == finish.editionKey && isPositionOnScreen(finish) {
                    if let dto = preparation.remotePositions.first(where: { $0.edition == finish.editionKey }) {
                        environment.recordOpenedServerPositions(
                            [dto],
                            volumeID: volume.id,
                            sourceID: volume.sourceID,
                            seqFloor: preparation.observationSeqFloor
                        )
                    }
                    if let editionKey {
                        environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
                    }
                    settleOpening(.newer(finish), followsServer: false)
                } else if let finishOffer = preparation.adoptedFinishOffer {
                    // Record the opened edition's older place without marking the undrawn finish known.
                    if follows,
                       let editionKey,
                       editionKey != finish.editionKey,
                       preparation.adoptedProgress[editionKey] != nil,
                       let openPosition = preparation.remotePositions.first(where: { $0.edition == editionKey })
                    {
                        environment.recordOpenedServerPositions(
                            [openPosition],
                            volumeID: volume.id,
                            sourceID: volume.sourceID,
                            seqFloor: preparation.observationSeqFloor
                        )
                    }
                    deliverCheckedOffer(
                        finishOffer,
                        persist: false,
                        isAdoptedFinishNotice: follows,
                        isUnpersistedAdoptedFinish: true
                    )
                } else {
                    isAdoptedFinishNotice = follows
                    settleOpening(.newer(finish), followsServer: false)
                }
                return
            }
            if !follows, let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }) {
                handleNonFollowingAdopted(server, editionKey: editionKey, preparation: preparation)
                return
            }
            if follows {
                if let editionKey,
                   let openPosition = preparation.remotePositions.first(where: { $0.edition == editionKey })
                {
                    environment.recordOpenedServerPositions(
                        [openPosition],
                        volumeID: volume.id,
                        sourceID: volume.sourceID,
                        seqFloor: preparation.observationSeqFloor
                    )
                }
            } else if let editionKey {
                let shownPositions = preparation.remotePositions.filter { pos in
                    guard pos.edition == editionKey else { return false }
                    guard let mapped = preparation.mappedProgress(for: pos, volumeID: volume.id) else {
                        return false
                    }
                    return isPositionOnScreen(mapped)
                }
                if !shownPositions.isEmpty {
                    environment.recordOpenedServerPositions(
                        shownPositions,
                        volumeID: volume.id,
                        sourceID: volume.sourceID,
                        seqFloor: preparation.observationSeqFloor
                    )
                }
            }
            if let editionKey {
                environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
            }
            if let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }) {
                settleOpening(.newer(server), followsServer: followsServer)
            } else {
                settleOpening(.notNewer, followsServer: followsServer)
            }
            return
        }
        environment.settleOtherEditions(
            preparation.conflictingProgress,
            besides: editionKey,
            owner: holdOwner
        )
        if let server = editionKey.flatMap({ preparation.conflictingProgress[$0] }) {
            settleOpening(.conflicting(server), followsServer: followsServer)
        } else if preparation.priorWasFinished,
                  !follows,
                  let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }),
                  server.isCompleted
        {
            settleOpening(.notNewer, followsServer: false)
        } else if let finish = preparation.adoptedFinishPosition {
            if gate.place?.editionKey == finish.editionKey && isPositionOnScreen(finish) {
                settleOpening(.newer(finish), followsServer: false)
            } else {
                isAdoptedFinishNotice = follows
                settleOpening(.newer(finish), followsServer: false)
            }
        } else if let server = editionKey.flatMap({ preparation.adoptedProgress[$0] }) {
            settleOpening(.newer(server), followsServer: followsServer)
        } else {
            settleOpening(.notNewer, followsServer: followsServer)
        }
    }

    func openedWithoutAnswer() {
        guard gate.phase == .opening else { return }
        reopenedUndrawnOffer = nil
        if let persisted = environment.persistedPendingOffer(
            for: volume.id,
            editionKey: gate.place?.editionKey,
            mediaKind: currentMediaKind
        ) {
            deliverCheckedOffer(persisted)
            return
        }
        markOfflineOpeningPlaceShownIfInProgress()
        settleOpening(.unknown)
    }

    /// Confirms an unshown in-progress page viewed offline; keeps unshown finishes unknown
    /// so the finish notice can still surface once the server is reachable.
    private func markOfflineOpeningPlaceShownIfInProgress() {
        guard !gate.hasMoved, !opensAtOwnPlace, let editionKey = gate.place?.editionKey else { return }
        environment.markSettledPlaceShown(
            volumeID: volume.id,
            sourceID: volume.sourceID,
            editionKey: editionKey,
            owner: holdOwner,
            skipCompleted: true
        )
    }

    private func handleNonFollowingAdopted(
        _ server: ReadingProgress,
        editionKey: String?,
        preparation: TaiyakuReaderPreparation
    ) {
        let sameEdition = gate.place?.editionKey == server.editionKey
        if let dto = preparation.remotePositions.first(where: { $0.edition == server.editionKey }),
           let saveID = dto.save,
           environment.isServerSaveKnownOrOwn(
               volumeID: volume.id,
               editionKey: server.editionKey,
               saveID: saveID
           )
        {
            environment.recordOpenedServerPositions(
                [dto],
                volumeID: volume.id,
                sourceID: volume.sourceID,
                seqFloor: preparation.observationSeqFloor
            )
            if let editionKey {
                environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
            }
            settleOpening(.notNewer, followsServer: false)
            return
        }
        if sameEdition && isPositionOnScreen(server) {
            if let dto = preparation.remotePositions.first(where: { $0.edition == server.editionKey }) {
                environment.recordOpenedServerPositions(
                    [dto],
                    volumeID: volume.id,
                    sourceID: volume.sourceID,
                    seqFloor: preparation.observationSeqFloor
                )
            }
            if let editionKey {
                environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
            }
            settleOpening(.newer(server), followsServer: false)
        } else if let dto = preparation.remotePositions.first(where: { $0.edition == server.editionKey }),
                  let saveID = dto.save
        {
            let answerEntries = preparation.remotePositions.saveAnswerEntries
            let offer = PendingPositionOffer(
                volumeID: volume.id,
                sourceID: volume.sourceID,
                refusedEditionKey: editionKey ?? server.editionKey,
                offeredPosition: server,
                offeredSaveID: saveID,
                answerPositions: answerEntries,
                seqFloor: preparation.observationSeqFloor,
                offeredClearedID: preparation.remoteClearedID
            )
            deliverCheckedOffer(offer)
        } else {
            if let editionKey {
                environment.clearCheckedOffer(volumeID: volume.id, refusedEditionKey: editionKey)
            }
            settleOpening(.newer(server), followsServer: false)
        }
    }

    private func deliverCheckedOffer(
        _ offer: PendingPositionOffer,
        persist: Bool = true,
        isAdoptedFinishNotice: Bool = false,
        isUnpersistedAdoptedFinish: Bool = false
    ) {
        let hasReturnedSinceAsking = gate.isOutOfDate && !leftForeground
        let sameEdition = gate.place?.editionKey == offer.offeredPosition.editionKey
        let onScreen = sameEdition && isPositionOnScreen(offer.offeredPosition)
        if onScreen {
            let isClosing = gate.phase == .closing
            let action = gate.answered(
                .conflicting(offer.offeredPosition),
                isOnScreen: isShowing(offer.offeredPosition),
                followsServer: false
            )
            if gate.offer == nil {
                self.isAdoptedFinishNotice = false
                self.isUnpersistedAdoptedFinishOffer = false
            }
            switch action {
            case .sendSaved, .saveAndSend:
                environment.recordKnownSaveAndMergeIntoPendingTurn(offer)
                environment.clearCheckedOffer(
                    volumeID: volume.id,
                    refusedEditionKey: offer.refusedEditionKey
                )
                activePendingOffer = nil
                hasDrawnCurrentOffer = false
                isUnpersistedAdoptedFinishOffer = false
                if case .saveAndSend = action {
                    perform(action, answeringOffer: true)
                } else if gate.phase == .settled || gate.phase == .closed {
                    release(sendingSaved: true)
                } else if hasReturnedSinceAsking {
                    checkServer()
                }
            case .keepServer:
                environment.recordOfferDrawn(offer)
                environment.acceptCheckedOffer(offer, preservingExactBookLocator: gate.place?.bookLocator)
                activePendingOffer = nil
                hasDrawnCurrentOffer = false
                isUnpersistedAdoptedFinishOffer = false
                if gate.phase == .settled || gate.phase == .closed {
                    release(sendingSaved: false)
                } else if hasReturnedSinceAsking {
                    checkServer()
                }
            case .none, .saveUnsent, .askAgain, .saveAndAskAgain:
                if gate.phase == .closed {
                    release(sendingSaved: false)
                } else if hasReturnedSinceAsking {
                    checkServer()
                }
            }
            if isClosing, gate.phase == .closed {
                environment.recordSeriesProgressChange(seriesID: volume.seriesID)
            }
            return
        }
        activePendingOffer = offer
        hasDrawnCurrentOffer = false
        self.isAdoptedFinishNotice = isAdoptedFinishNotice
        self.isUnpersistedAdoptedFinishOffer = isUnpersistedAdoptedFinish
        if persist {
            environment.persistCheckedOffer(offer)
        }
        _ = gate.answered(.conflicting(offer.offeredPosition), isOnScreen: false, followsServer: false)
        if gate.phase == .closed {
            release(sendingSaved: false)
        } else if hasReturnedSinceAsking {
            checkServer()
        }
    }

    /// Opens a reader whose pages do not come from the server, so there is no position to wait for.
    func openedWithoutServer() {
        guard gate.phase == .opening else { return }
        reopenedUndrawnOffer = nil
        settle(.notNewer)
    }

    /// Records the place an unmoved reader opened at, which is the one to keep if an offer is turned down.
    func show(_ progress: ReadingProgress) {
        gate.show(progress)
        settleOnOpeningPlace()
    }

    private func settleOnOpeningPlace() {
        guard let place = gate.place else { return }
        environment.settleHold(openingAt: place, owner: holdOwner)
    }

    // MARK: - Reading

    /// Marks any active pending offer as drawn and clears its UI session state and (when answered) persisted row.
    private func consumeActivePendingOffer(clearingStore: Bool) {
        guard let activeOffer = activePendingOffer else { return }
        if clearingStore {
            if !hasDrawnCurrentOffer {
                markOfferDrawn()
            }
            environment.clearCheckedOffer(
                volumeID: volume.id,
                refusedEditionKey: activeOffer.refusedEditionKey
            )
        }
        activePendingOffer = nil
        hasDrawnCurrentOffer = false
        isUnpersistedAdoptedFinishOffer = false
    }

    /// `began` is the system uptime at which the gesture that turned the page began, and `nil` while nobody has moved
    /// the reader since it opened.
    func readerMoved(to progress: ReadingProgress, began: TimeInterval?) {
        guard !isClosed else { return }
        holdWhileOpening()
        let offered = gate.offer
        // While an offer is open the stored position is the one on offer, not the one on screen. The stored position
        // of a finished book is its end, and it opens at its start.
        if began != nil, offered == nil, let editionKey = gate.place?.editionKey {
            environment.markSettledPlaceShown(
                volumeID: volume.id,
                sourceID: volume.sourceID,
                editionKey: editionKey,
                owner: holdOwner
            )
        }
        let action = gate.moved(to: progress, began: began)
        let isAnsweringOffer = offered != nil && gate.offer == nil && action != .askAgain
        if let offered, gate.offer == nil {
            isAdoptedFinishNotice = false
            consumeActivePendingOffer(clearingStore: action != .askAgain)
            if case .saveAndAskAgain(let finished) = action {
                markShown(in: finished.editionKey)
            }
            if gate.place?.editionKey == offered.editionKey {
                markShown(in: offered.editionKey)
            }
        }
        perform(action, answeringOffer: isAnsweringOffer)
    }

    /// Goes to the server's position, which is returned for the reader to show.
    func acceptOffer() -> ReadingProgress? {
        if let activeOffer = activePendingOffer {
            if !hasDrawnCurrentOffer {
                markOfferDrawn()
            }
            environment.acceptCheckedOffer(activeOffer, preservingExactBookLocator: nil)
            activePendingOffer = nil
            hasDrawnCurrentOffer = false
            isUnpersistedAdoptedFinishOffer = false
        }
        isAdoptedFinishNotice = false
        reopenedUndrawnOffer = nil
        guard let server = gate.accept() else { return nil }
        if gate.phase == .settled {
            release(sendingSaved: false)
        }
        return server
    }

    func dismissOffer() {
        let keepServerOnLanding = keepsServerOnDismiss
        let hadOffer = gate.offer != nil || activePendingOffer != nil
        consumeActivePendingOffer(clearingStore: true)
        markShown(in: gate.offer?.editionKey)
        isAdoptedFinishNotice = false
        reopenedUndrawnOffer = nil
        perform(gate.dismiss(keepServer: keepServerOnLanding), answeringOffer: hadOffer && !keepServerOnLanding)
        if keepServerOnLanding && gate.phase == .settled {
            release(sendingSaved: false)
        }
    }

    func sceneLeftForeground() {
        guard readsServer else { return }
        leftForeground = true
        waitForServer()
    }

    func sceneReturnedToForeground() {
        guard leftForeground else { return }
        leftForeground = false
        // An opening can finish, or an answer arrive, in the background after the app has left.
        waitForServer()
        switch gate.phase {
        case .unread, .offering:
            serverCheck?.cancel()
            checkServer()
        case .opening, .settled, .closing, .closed:
            break
        }
    }

    /// Ends the session. An unanswered offer leaves the server's position standing, and turns still
    /// waiting are sent or dropped when the server answers. If it cannot be read, they are kept for the
    /// next reader of this volume to ask about.
    func close() {
        if readsServer {
            environment.unregisterActiveReader(volumeID: volume.id, owner: holdOwner)
        }
        let pendingOffer = activePendingOffer
        let wasOfferDrawn = hasDrawnCurrentOffer
        let wasAdoptedFinishNotice = isAdoptedFinishNotice
        let wasUnpersistedAdoptedFinish = isUnpersistedAdoptedFinishOffer
        activePendingOffer = nil
        hasDrawnCurrentOffer = false
        isAdoptedFinishNotice = false
        isUnpersistedAdoptedFinishOffer = false
        reopenedUndrawnOffer = nil

        let hadOffer = gate.offer != nil || pendingOffer != nil
        let action = gate.close()
        var savedInResponseToOffer = false
        if let pendingOffer {
            if case .saveAndSend = action {
                if !wasOfferDrawn {
                    environment.recordOfferDrawn(pendingOffer)
                }
                environment.clearCheckedOffer(
                    volumeID: volume.id,
                    refusedEditionKey: pendingOffer.refusedEditionKey
                )
                savedInResponseToOffer = true
            } else if wasOfferDrawn,
                      wasAdoptedFinishNotice || wasUnpersistedAdoptedFinish || environment.isPendingOfferStillActive(pendingOffer)
            {
                environment.acceptCheckedOffer(
                    pendingOffer,
                    preservingExactBookLocator: nil,
                    preserveUnsyncedOtherEdition: true
                )
            }
            // When the offer was never drawn, keep both the waiting turn and persisted offer on disk
            // without recording the server save id as known so the next open shows the offer again.
        } else if case .saveAndSend = action, hadOffer {
            savedInResponseToOffer = true
        }
        perform(action, answeringOffer: savedInResponseToOffer)
        switch gate.phase {
        case .closing:
            if serverCheck == nil {
                checkServer()
            }
        case .closed:
            serverCheck?.cancel()
            serverCheck = nil
            release(sendingSaved: false)
        case .opening, .unread, .settled, .offering:
            break
        }
    }

    // MARK: - Asking the server

    private func holdWhileOpening() {
        guard gate.phase == .opening else { return }
        environment.holdProgress(volumeID: volume.id, owner: holdOwner)
    }

    private func waitForServer() {
        if gate.leaveForeground() {
            environment.holdProgress(volumeID: volume.id, owner: holdOwner)
        }
    }

    private func checkServer(after delay: Duration = .zero) {
        guard let editionKey = gate.place?.editionKey else { return }
        serverCheck = Task {
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            let reading = await environment.readServerPosition(
                for: volume,
                editionKey: editionKey,
                owner: holdOwner
            )
            guard !Task.isCancelled else { return }
            serverCheck = nil
            guard let reading else { return }
            if let pendingOffer = reading.pendingOffer {
                deliverCheckedOffer(pendingOffer)
                return
            }
            environment.settleOtherEditions(reading.conflicts, besides: editionKey, owner: holdOwner)
            settle(reading.answer)
        }
    }

    private func settleOpening(
        _ answer: ReaderPositionGate.ServerAnswer,
        followsServer: Bool = true
    ) {
        let hasReturnedSinceAsking = gate.isOutOfDate && !leftForeground
        settle(answer, followsServer: followsServer)
        if hasReturnedSinceAsking {
            checkServer()
        }
    }

    private func settle(
        _ answer: ReaderPositionGate.ServerAnswer,
        followsServer: Bool = true
    ) {
        var isOnScreen = false
        switch answer {
        case .newer(let server), .conflicting(let server):
            isOnScreen = isShowing(server)
            // Whether it is offered or already on screen, only a later position is news to this reader.
            environment.settleHold(on: server, owner: holdOwner)
        case .unknown, .notNewer:
            break
        }
        let isClosing = gate.phase == .closing
        let offered = gate.offer
        let action = gate.answered(
            answer,
            isOnScreen: isOnScreen,
            followsServer: followsServer && !opensAtOwnPlace && !hasBeenScrolled()
        )
        let answeredOffer = offered != nil && gate.offer == nil
        if answeredOffer {
            isAdoptedFinishNotice = false
            consumeActivePendingOffer(clearingStore: true)
        }
        perform(action, answeringOffer: answeredOffer)
        if isClosing, case .keepServer(let server) = action,
           isOnScreen || gate.matchesPlaceOnScreen(server)
        {
            release(sendingSaved: true)
        } else if gate.phase == .closed {
            release(sendingSaved: false)
        }
        if isClosing {
            environment.recordSeriesProgressChange(seriesID: volume.seriesID)
        }
    }

    private func perform(_ action: ReaderPositionGate.Action, answeringOffer: Bool = false) {
        switch action {
        case .none:
            break
        case .saveUnsent(let progress):
            save(progress, mayHaveArrived: answeringOffer)
            if gate.phase == .unread, serverCheck == nil {
                checkServer(after: environment.progressSyncDebounceInterval)
            }
        case .saveAndSend(let progress):
            release(sendingSaved: false)
            save(progress, mayHaveArrived: answeringOffer)
        case .sendSaved:
            release(sendingSaved: true)
        case .keepServer(let server):
            environment.keepServerPosition(server, owner: holdOwner)
            if gate.phase == .settled {
                release(sendingSaved: true)
            }
        case .askAgain:
            environment.holdProgress(volumeID: volume.id, owner: holdOwner)
            environment.compareAfresh(volumeID: volume.id, owner: holdOwner)
            // An answer still on its way is about the edition left behind, and would be taken for one
            // about the new edition.
            serverCheck?.cancel()
            serverCheck = nil
            if gate.phase == .unread {
                checkServer()
            }
        case .saveAndAskAgain(let finished):
            release(sendingSaved: false)
            save(finished, mayHaveArrived: answeringOffer)
            environment.holdProgress(volumeID: volume.id, owner: holdOwner)
            environment.compareAfresh(volumeID: volume.id, owner: holdOwner)
            serverCheck?.cancel()
            serverCheck = nil
            if gate.phase == .unread {
                checkServer()
            }
        }
    }

    private func release(sendingSaved: Bool) {
        if gate.phase == .settled || sendingSaved {
            markShown(in: gate.place?.editionKey)
        }
        environment.releaseProgress(of: volume, owner: holdOwner, sendingSaved: sendingSaved)
    }

    private func markShown(in editionKey: String?) {
        guard let editionKey else { return }
        environment.markShown(volumeID: volume.id, editionKey: editionKey)
    }

    private func save(_ progress: ReadingProgress, mayHaveArrived: Bool = false) {
        environment.saveProgress(
            progress,
            sourceID: volume.sourceID,
            seriesID: volume.seriesID,
            refreshUI: false,
            debounceSync: true,
            mayHaveArrived: mayHaveArrived
        )
    }
}
