import CoreModels
import Foundation
import Observation
import TaiyakuAPI

/// An account's arrangement as Settings edits it, and the queue that saves it.
///
/// One save is out at a time. Of the edits made meanwhile the latest alone follows it, on the
/// revision the answer gave, so that an account's own quick edits never meet as a conflict.
@MainActor
@Observable
final class LibraryArrangementEditor {
    enum Status: Equatable {
        case none
        case saving
        case saved
        /// Another device's arrangement replaced the rows, or an edit made before it did was dropped.
        case changedElsewhere
        /// With the server's words, when it gave any. Also an edit dropped because a failed save had put
        /// back the rows it was made from.
        case notSaved(String?)
    }

    enum Access: Equatable {
        case loading
        case editable
        case offline
        /// The server is too old to store an arrangement.
        case unsupported
        case failed(String)
    }

    /// What is drawn: the latest edit, saved or not.
    private(set) var draft: LibraryArrangementDraft
    private(set) var status: Status = .none {
        didSet { statusSetAt = .now }
    }
    /// Moves when `status` is set to what it was, too, as another edit may have met the same end.
    private(set) var statusSetAt: ContinuousClock.Instant = .now
    private(set) var access: Access = .loading
    /// Moves when the rows are replaced, and not when they are edited here or adopt ids. An edit names
    /// the version it was made from.
    private(set) var version = 0
    /// The latest version whose rows came from elsewhere. Those after it put back, or found stored,
    /// what was saved here.
    @ObservationIgnored private var versionFromElsewhere = 0

    @ObservationIgnored private let makeClient: @MainActor () -> TaiyakuClient?
    @ObservationIgnored private let cached: @MainActor () -> [LibraryArrangementItem]
    @ObservationIgnored private let store: @MainActor ([LibraryArrangementItem]) -> Void

    /// That of the load that last made the editor editable, so that a save goes with the sign-in the
    /// arrangement was read with.
    @ObservationIgnored private var client: TaiyakuClient?
    /// What the next save is based on, `nil` until the server has been read.
    @ObservationIgnored private var revision: Int?
    /// What the server last stored, drawn again when a save fails.
    @ObservationIgnored private var stored: LibraryArrangementDraft
    @ObservationIgnored private var isSaving = false
    /// Whether `draft` has been edited since the save that is out.
    @ObservationIgnored private var hasWaitingEdit = false
    /// A save whose answer was lost, so that a later read can tell whether it was stored. `nil`
    /// when an edit was dropped with it, which "Saved." would hide.
    @ObservationIgnored private var lost: LibraryArrangementDraft?
    @ObservationIgnored private var latestRead = 0
    @ObservationIgnored private var isDiscarded = false

    /// `makeClient` is asked at each load, as a sign-in that could not be read once may be read the next
    /// time. It gives `nil` for a source without a usable address. `cached` gives the arrangement the
    /// app has stored, and `store` takes each one the server answers with.
    init(
        makeClient: @escaping @MainActor () -> TaiyakuClient?,
        cached: @escaping @MainActor () -> [LibraryArrangementItem],
        store: @escaping @MainActor ([LibraryArrangementItem]) -> Void
    ) {
        self.makeClient = makeClient
        self.cached = cached
        self.store = store
        let draft = LibraryArrangementDraft(items: cached())
        self.draft = draft
        stored = draft
    }

    /// Reads the arrangement from the server. The read goes on when the caller is cancelled, as when
    /// its screen closes.
    func load() async {
        await Task { await read() }.value
    }

    /// Draws `next` and saves it. Drops an edit made from rows since replaced: saved on the new
    /// revision, it would undo another device's change. It says so even when `next` is `nil`, as the
    /// group it renames may be gone. An edit of the current rows that is `nil` changes nothing and says
    /// nothing. The version does not tell apart two edits made from the same rows, so
    /// each must be made from the current `draft`, or the later one silently replaces the earlier.
    func apply(_ next: LibraryArrangementDraft?, madeFrom version: Int) {
        guard access == .editable else { return }
        guard version == self.version else {
            lost = nil
            status = version < versionFromElsewhere ? .changedElsewhere : .notSaved(nil)
            return
        }
        guard let next else { return }
        // Its rows may be from before an answer gave a new group its id. Sent without one, the group
        // would be stored as another.
        draft = next.adoptingIDs(of: draft)
        status = .saving
        if isSaving {
            hasWaitingEdit = true
        } else {
            sendDraft()
        }
    }

    /// Called when a reader opens the screen, where "Saved." would speak of an edit made on an earlier
    /// visit. Any other status stays, as the save may have ended after the reader left.
    func beginVisit() {
        if status == .saved { status = .none }
    }

    /// Ends the queue when its account goes. No waiting edit is sent and no late answer counts, and
    /// a screen that still holds this editor shows nothing of that account.
    func discard() {
        isDiscarded = true
        hasWaitingEdit = false
        access = .loading
        status = .none
        show(LibraryArrangementDraft(items: []))
    }

    // MARK: - Saves

    private func sendDraft() {
        guard let client, let revision else { return }
        let sent = draft
        isSaving = true
        hasWaitingEdit = false
        lost = nil
        // A read begun before this save says nothing about the server after it, its failure included.
        latestRead += 1
        Task {
            // The account can go in the turn of the edit, and the client has its sign-in.
            guard !isDiscarded else { return }
            do {
                answered(try await client.saveLibraryArrangement(base: revision, items: sent.items), to: sent)
            } catch {
                await failed(sent)
            }
        }
    }

    private func answered(_ answer: LibraryArrangementAnswer, to sent: LibraryArrangementDraft) {
        guard !isDiscarded else { return }
        switch answer {
        case .stored(let arrangement):
            draft = draft.adoptingIDs(from: arrangement.items, sent: sent)
            keep(arrangement)
            if hasWaitingEdit {
                sendDraft()
            } else {
                isSaving = false
                show(stored)
                status = .saved
            }
        case .conflict(let arrangement):
            isSaving = false
            hasWaitingEdit = false
            keep(arrangement)
            show(stored)
            status = .changedElsewhere
        case .refused(let words):
            putBack(words: words)
        }
    }

    /// The save may be stored all the same, so the server is asked.
    private func failed(_ sent: LibraryArrangementDraft) async {
        guard !isDiscarded else { return }
        lost = hasWaitingEdit ? nil : sent
        putBack(words: nil)
        await read()
    }

    private func putBack(words: String?) {
        isSaving = false
        hasWaitingEdit = false
        show(stored, isFromElsewhere: false)
        status = .notSaved(words)
    }

    // MARK: - Reads

    private func read() async {
        guard !isDiscarded else { return }
        latestRead += 1
        let number = latestRead
        let client = makeClient()
        do {
            guard let client else { throw AppEnvironmentError.invalidURL }
            let arrangement = try await client.fetchLibraryArrangement()
            guard isWanted(read: number) else { return }
            if let arrangement {
                self.client = client
                access = .editable
                take(arrangement)
            } else {
                close(.unsupported)
            }
        } catch {
            guard isWanted(read: number) else { return }
            close(AppEnvironment.isConnectionFailure(error) ? .offline : .failed(error.localizedDescription))
        }
    }

    /// The answer to a save says more than a read made beside it, and a later read more than an
    /// earlier one that took longer.
    private func isWanted(read number: Int) -> Bool {
        !isDiscarded && !isSaving && number == latestRead
    }

    private func take(_ arrangement: LibraryArrangement) {
        if let revision, arrangement.revision < revision { return }
        let isLostSave = lost.map {
            $0.adoptingIDs(from: arrangement.items, sent: $0).items == arrangement.items
        } ?? false
        if isLostSave {
            lost = nil
            status = .saved
        }
        // The libraries an account sees can change without a new revision.
        let isNew = arrangement.items != stored.items || revision.map { $0 < arrangement.revision } ?? false
        guard isNew else {
            revision = arrangement.revision
            return
        }
        keep(arrangement)
        show(stored, isFromElsewhere: !isLostSave)
    }

    /// Shows the app's own copy, which a refresh may have renewed since this editor last read.
    private func close(_ access: Access) {
        self.access = access
        stored = draft.replacing(with: cached())
        show(stored)
    }

    // MARK: - Rows

    private func keep(_ arrangement: LibraryArrangement) {
        revision = arrangement.revision
        stored = draft.replacing(with: arrangement.items)
        store(arrangement.items)
    }

    private func show(_ next: LibraryArrangementDraft, isFromElsewhere: Bool = true) {
        if next.rows != draft.rows {
            version += 1
            if isFromElsewhere { versionFromElsewhere = version }
        }
        draft = next
    }
}
