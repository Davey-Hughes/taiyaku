import CoreModels
import Foundation
import Observation
import Storage
import TaiyakuAPI

/// Coordinates per-account reading-direction resolution, local persistence, legacy/older-server
/// migration, and serialized retry-safe sync with Taiyaku servers.
///
/// Reading direction is always resolved synchronously from local state without waiting on
/// network I/O. OPDS and local import sources stay strictly on device and never emit
/// reading-direction network traffic.
@MainActor
@Observable
public final class DirectionCoordinator {
    private static let stateDefaultsKey = "dev.taiyaku.directionCoordinatorState.v1"

    private struct VerifiedBinding: Codable, Hashable, Sendable {
        let normalizedServerURL: String
        let userID: Int
    }

    private enum ServerSupport: String, Codable, Sendable, Equatable {
        case unknown
        case supported
        case unsupported
    }

    private struct StagedEdit: Codable, Hashable, Sendable {
        let target: DirectionTarget
        let direction: ReadingDirection?
        var binding: VerifiedBinding? = nil
    }

    private struct SourceSyncState: Codable, Sendable {
        var verifiedBinding: VerifiedBinding?
        var previousBindings: [VerifiedBinding] = []
        var support: ServerSupport = .unknown
        var hasEverSupportedSync: Bool = false
        var preDetectionEdits: [StagedEdit] = []
        var unsupportedLocalChoices: [StagedEdit] = []
        var unsupportedLocalBinding: VerifiedBinding?
    }

    /// Monotonically incremented whenever cached choices, capability state, or device defaults change.
    public private(set) var revision: UInt64 = 0

    /// Controls whether `set(_:for:source:)` schedules an automatic background sync for Taiyaku sources.
    @ObservationIgnored public var autoSyncOnEdit: Bool = true

    @ObservationIgnored private let store: DirectionStore
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let urlSession: URLSession?
    @ObservationIgnored private var deviceDefaultProvider: @MainActor () -> ReadingDirection
    @ObservationIgnored private var credentialsProvider: @MainActor (Source) -> SourceCredentials?
    @ObservationIgnored private var sourceLookup: (@MainActor (String) -> Source?)?
    @ObservationIgnored private var accountVerified: (@MainActor (_ sourceID: String, _ userID: Int) -> Void)?

    private struct CacheKey: Hashable {
        let sourceID: String
        let kind: SourceKind
        let normalizedURL: String?
    }

    @ObservationIgnored private var sourceStates: [String: SourceSyncState]
    @ObservationIgnored private var cachedChoicesBySource: [CacheKey: [DirectionTarget: ReadingDirection]] = [:]
    @ObservationIgnored private var sourceGenerations: [String: UInt64] = [:]
    @ObservationIgnored private var inFlightSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var inFlightSyncTokens: [String: UUID] = [:]
    @ObservationIgnored private var needsAnotherSyncPass: Set<String> = []
    @ObservationIgnored private var latestSyncSource: [String: Source] = [:]

    public init(
        store: DirectionStore,
        userDefaults: UserDefaults,
        urlSession: URLSession? = nil,
        deviceDefault: @escaping @MainActor () -> ReadingDirection = { .rtl },
        credentialsProvider: @escaping @MainActor (Source) -> SourceCredentials? = { _ in nil },
        sourceLookup: (@MainActor (String) -> Source?)? = nil
    ) {
        self.store = store
        self.userDefaults = userDefaults
        self.urlSession = urlSession
        self.deviceDefaultProvider = deviceDefault
        self.credentialsProvider = credentialsProvider
        self.sourceLookup = sourceLookup
        self.sourceStates = Self.loadStates(from: userDefaults)
    }

    /// Rebinds runtime providers after `AppEnvironment` finishes two-phase initialization.
    internal func configureProviders(
        deviceDefault: @escaping @MainActor () -> ReadingDirection,
        credentialsProvider: @escaping @MainActor (Source) -> SourceCredentials?,
        sourceLookup: @escaping @MainActor (String) -> Source?,
        accountVerified: @escaping @MainActor (_ sourceID: String, _ userID: Int) -> Void
    ) {
        self.deviceDefaultProvider = deviceDefault
        self.credentialsProvider = credentialsProvider
        self.sourceLookup = sourceLookup
        self.accountVerified = accountVerified
    }

    // MARK: - Public Interface

    /// Resolves the reading direction for `context` within `source` purely from local state.
    /// Never awaits network I/O.
    public func choice(for context: DirectionContext, source: Source) -> DirectionChoice {
        _ = revision
        let choices = effectiveChoices(for: source)
        let global: ReadingDirection
        switch source.kind {
        case .taiyaku:
            global = choices[.global] ?? deviceDefaultProvider()
        case .opds, .local:
            global = deviceDefaultProvider()
        }
        return context.resolve(global: global, choices: choices)
    }

    /// Persists an explicit reading-direction override or clear (`nil`) for `target` within `source`.
    /// For supported or unprobed Taiyaku sources, triggers a serialized background sync without blocking.
    public func set(
        _ direction: ReadingDirection?,
        for target: DirectionTarget,
        source: Source
    ) throws {
        switch source.kind {
        case .opds, .local:
            guard !target.isRemote else {
                throw DirectionStoreError.invalidTarget(target)
            }
            try store.edit(target, direction: direction, scope: .local(sourceID: source.id), seed: false)
            refreshCache(for: source)
            bumpRevision()

        case .taiyaku:
            guard target.isRemote else {
                throw DirectionStoreError.localTargetInRemoteScope(target)
            }
            guard target.isValidRemoteTarget else {
                throw DirectionStoreError.invalidTarget(target)
            }
            if direction == nil && target == .global {
                throw DirectionStoreError.invalidNullDirection(target: target, seed: false)
            }

            let normalizedURL = source.baseURL.map(DirectionScope.normalizeServerURL)
            var state = sourceStates[source.id] ?? SourceSyncState()

            if state.support == .supported,
               let binding = state.verifiedBinding,
               binding.normalizedServerURL == normalizedURL
            {
                let scope = DirectionScope.remote(
                    sourceID: source.id,
                    serverURL: binding.normalizedServerURL,
                    userID: binding.userID
                )
                try store.edit(target, direction: direction, scope: scope, seed: false)
                refreshCache(for: source)
                bumpRevision()
                if autoSyncOnEdit {
                    enqueueBackgroundSync(for: source)
                }
            } else if state.support == .unsupported {
                upsertStagedEdit(target: target, direction: direction, into: &state.unsupportedLocalChoices)
                if state.unsupportedLocalBinding == nil,
                   let binding = state.verifiedBinding,
                   binding.normalizedServerURL == normalizedURL
                {
                    state.unsupportedLocalBinding = binding
                }
                sourceStates[source.id] = state
                persistStates()
                refreshCache(for: source)
                bumpRevision()
            } else {
                // Stage explicit edits before first capability detection separately from legacy seeds
                // so a supported server receives them as explicit writes while an unsupported server
                // keeps them locally and seeds only untouched targets on upgrade.
                let editBinding = state.verifiedBinding?.normalizedServerURL == normalizedURL
                    ? state.verifiedBinding
                    : nil
                upsertStagedEdit(
                    target: target,
                    direction: direction,
                    binding: editBinding,
                    into: &state.preDetectionEdits
                )
                sourceStates[source.id] = state
                persistStates()
                refreshCache(for: source)
                bumpRevision()
                if autoSyncOnEdit, source.baseURL != nil {
                    enqueueBackgroundSync(for: source)
                }
            }
        }
    }

    /// The account that the credentials now in use for `sourceID` were verified as, or `nil`
    /// until they have been, so that nothing is read or kept under another account's id. A change
    /// of password alone, for the same Basic user, keeps the id: the account is the same.
    public func verifiedUserID(forSourceID sourceID: String) -> Int? {
        _ = revision
        return sourceStates[sourceID]?.verifiedBinding?.userID
    }

    /// Returns `true` when `source` is a Taiyaku server confirmed not to support reading-direction sync
    /// (local-only mode). Temporary outages never flip this to `true`.
    public func isLocalOnly(_ source: Source) -> Bool {
        _ = revision
        guard source.kind == .taiyaku else {
            return false
        }
        return sourceStates[source.id]?.support == .unsupported
    }

    /// Serializes a sync pass for `source`: verifies `/api/me`, probes capability if needed,
    /// drains durable frozen/pending writes, and fetches the canonical server snapshot.
    /// No-op for OPDS and local sources. Never throws so catalog refresh is never blocked.
    public func sync(source: Source) async {
        guard source.kind == .taiyaku, source.baseURL != nil else {
            return
        }
        let sourceID = source.id
        latestSyncSource[sourceID] = source

        if let existing = inFlightSyncTasks[sourceID] {
            needsAnotherSyncPass.insert(sourceID)
            await existing.value
            return
        }

        let task = startSyncTask(for: source)
        await task.value
    }

    /// Awaits any currently running background sync task for `sourceID` without starting a new one.
    public func waitForInFlightSync(sourceID: String) async {
        if let existing = inFlightSyncTasks[sourceID] {
            await existing.value
        }
    }

    /// Invalidates cached verification/capability state and fences any in-flight responses for `sourceID`
    /// when its server URL or account credentials are replaced.
    ///
    /// Pass `preserveVerifiedBinding: true` only for same-username basic-auth password updates on the
    /// same server so verified choices remain usable offline while the next sync still re-verifies `/api/me`.
    public func invalidateSource(
        sourceID: String,
        removeStoredScopes: Bool = false,
        preserveVerifiedBinding: Bool = false
    ) {
        sourceGenerations[sourceID, default: 0] &+= 1
        if let existingTask = inFlightSyncTasks.removeValue(forKey: sourceID) {
            inFlightSyncTokens.removeValue(forKey: sourceID)
            existingTask.cancel()
        }
        needsAnotherSyncPass.remove(sourceID)
        latestSyncSource.removeValue(forKey: sourceID)

        if removeStoredScopes {
            try? store.removeScopes(forSourceID: sourceID)
            sourceStates.removeValue(forKey: sourceID)
        } else if !preserveVerifiedBinding {
            let existing = sourceStates[sourceID]
            var priorBindings = existing?.previousBindings ?? []
            if let oldBinding = existing?.verifiedBinding,
               !priorBindings.contains(oldBinding)
            {
                priorBindings.append(oldBinding)
            }
            if let oldUnsupported = existing?.unsupportedLocalBinding,
               !priorBindings.contains(oldUnsupported)
            {
                priorBindings.append(oldUnsupported)
            }
            var reset = SourceSyncState()
            reset.previousBindings = priorBindings
            // Keep staged edits across credential replacement, and keep unsupported local choices
            // only when bound to a verified account so the next /api/me can reconcile ownership.
            reset.preDetectionEdits = existing?.preDetectionEdits ?? []
            if let unsupportedBinding = existing?.unsupportedLocalBinding {
                reset.unsupportedLocalChoices = existing?.unsupportedLocalChoices ?? []
                reset.unsupportedLocalBinding = unsupportedBinding
            }
            sourceStates[sourceID] = reset
        }

        persistStates()
        clearCachedChoices(forSourceID: sourceID)
        bumpRevision()
    }

    /// Removes all persisted direction choices, outbox state, and sync metadata for a deleted source.
    public func removeSource(sourceID: String) {
        sourceGenerations[sourceID, default: 0] &+= 1
        if let existingTask = inFlightSyncTasks.removeValue(forKey: sourceID) {
            inFlightSyncTokens.removeValue(forKey: sourceID)
            existingTask.cancel()
        }
        needsAnotherSyncPass.remove(sourceID)
        latestSyncSource.removeValue(forKey: sourceID)
        sourceStates.removeValue(forKey: sourceID)
        try? store.removeScopes(forSourceID: sourceID)
        persistStates()
        clearCachedChoices(forSourceID: sourceID)
        bumpRevision()
    }

    /// Removes persisted local reading-direction choices for `targets` and invalidates the source cache.
    public func removeLocalTargets(_ targets: Set<DirectionTarget>, forSourceID sourceID: String) {
        guard !targets.isEmpty else { return }
        try? store.removeTargets(targets, in: .local(sourceID: sourceID))
        clearCachedChoices(forSourceID: sourceID)
        bumpRevision()
    }

    /// Drops cached choices so subsequent reads re-load directly from `DirectionStore`.
    public func reloadCache(forSourceID sourceID: String? = nil) {
        if let sourceID {
            clearCachedChoices(forSourceID: sourceID)
        } else {
            cachedChoicesBySource.removeAll(keepingCapacity: true)
        }
        bumpRevision()
    }

    /// Notifies observers that `ReaderPreferences.readingDirection` changed.
    public func notifyDeviceDefaultChanged() {
        bumpRevision()
    }

    // MARK: - Serialized Sync Engine

    private func enqueueBackgroundSync(for source: Source) {
        guard source.kind == .taiyaku, source.baseURL != nil else { return }
        let sourceID = source.id
        latestSyncSource[sourceID] = source
        if inFlightSyncTasks[sourceID] != nil {
            needsAnotherSyncPass.insert(sourceID)
            return
        }
        _ = startSyncTask(for: source)
    }

    private func startSyncTask(for initialSource: Source) -> Task<Void, Never> {
        let sourceID = initialSource.id
        let token = UUID()
        inFlightSyncTokens[sourceID] = token

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.inFlightSyncTokens[sourceID] == token {
                    self.inFlightSyncTokens.removeValue(forKey: sourceID)
                    self.inFlightSyncTasks.removeValue(forKey: sourceID)
                }
            }

            while true {
                self.needsAnotherSyncPass.remove(sourceID)
                // A caller that began before an edit still has the source as it was then.
                let source = self.sourceLookup?(sourceID)
                    ?? self.latestSyncSource[sourceID]
                    ?? initialSource
                await self.performSingleSyncPass(for: source)

                guard !Task.isCancelled,
                      self.inFlightSyncTokens[sourceID] == token,
                      self.needsAnotherSyncPass.contains(sourceID)
                else {
                    break
                }
            }
        }
        inFlightSyncTasks[sourceID] = task
        return task
    }

    private func performSingleSyncPass(for source: Source) async {
        guard source.kind == .taiyaku, let baseURL = source.baseURL else {
            return
        }

        let sourceID = source.id
        let generation = currentGeneration(for: sourceID)
        let normalizedURL = DirectionScope.normalizeServerURL(baseURL)
        let initialCredentials = credentialsProvider(source)?.taiyakuCredentials
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: initialCredentials,
            session: urlSession
        )

        func isStillValid() -> Bool {
            guard !Task.isCancelled else { return false }
            guard currentGeneration(for: sourceID) == generation else { return false }
            let liveSource: Source
            if let lookup = sourceLookup {
                guard let found = lookup(sourceID),
                      found.kind == .taiyaku,
                      let foundURL = found.baseURL,
                      DirectionScope.normalizeServerURL(foundURL) == normalizedURL
                else {
                    return false
                }
                liveSource = found
            } else {
                liveSource = source
            }
            return credentialsProvider(liveSource)?.taiyakuCredentials == initialCredentials
        }

        guard isStillValid() else { return }

        // 1. Always verify /api/me before sending writes or trusting a cached binding.
        let verifiedUserID: Int
        do {
            verifiedUserID = try await client.fetchDirectionUserID()
        } catch DirectionAPIError.unsupportedServer {
            guard isStillValid() else { return }
            var state = sourceStates[sourceID] ?? SourceSyncState()
            let hadUnverifiedReplacedIdentity = state.verifiedBinding == nil && state.unsupportedLocalBinding != nil
            state.support = .unsupported
            state.verifiedBinding = nil
            if hadUnverifiedReplacedIdentity {
                state.unsupportedLocalChoices.removeAll()
                state.unsupportedLocalBinding = nil
            }
            if !state.hasEverSupportedSync {
                for edit in state.preDetectionEdits where edit.binding == nil {
                    upsertStagedEdit(
                        target: edit.target,
                        direction: edit.direction,
                        into: &state.unsupportedLocalChoices
                    )
                }
                state.preDetectionEdits.removeAll()
                state.unsupportedLocalBinding = nil
            }
            sourceStates[sourceID] = state
            persistStates()
            refreshCache(for: source)
            bumpRevision()
            return
        } catch {
            // Temporary outages, auth failures, or 5xx responses must never mark the server unsupported.
            return
        }

        guard isStillValid() else { return }

        let newBinding = VerifiedBinding(normalizedServerURL: normalizedURL, userID: verifiedUserID)
        let remoteScope = DirectionScope.remote(
            sourceID: sourceID,
            serverURL: normalizedURL,
            userID: verifiedUserID
        )

        // 2. Reconcile verified account binding and prune stale scopes from replaced accounts.
        var state = sourceStates[sourceID] ?? SourceSyncState()
        var staleBindings = state.previousBindings
        if let existingBinding = state.verifiedBinding, existingBinding != newBinding {
            staleBindings.append(existingBinding)
            state.support = .unknown
            state.hasEverSupportedSync = false
            state.preDetectionEdits.removeAll()
            state.unsupportedLocalChoices.removeAll()
            state.unsupportedLocalBinding = nil
        }
        if let unsupportedBinding = state.unsupportedLocalBinding, unsupportedBinding != newBinding {
            staleBindings.append(unsupportedBinding)
            state.unsupportedLocalChoices.removeAll()
            state.unsupportedLocalBinding = nil
        }
        state.preDetectionEdits.removeAll { edit in
            guard let editBinding = edit.binding else { return false }
            return editBinding != newBinding
        }
        for oldBinding in Set(staleBindings) where oldBinding != newBinding {
            let oldScope = DirectionScope.remote(
                sourceID: sourceID,
                serverURL: oldBinding.normalizedServerURL,
                userID: oldBinding.userID
            )
            try? store.removeScope(oldScope)
        }
        state.previousBindings.removeAll()
        state.verifiedBinding = newBinding
        sourceStates[sourceID] = state
        persistStates()
        refreshCache(for: source)
        bumpRevision()
        accountVerified?(sourceID, verifiedUserID)

        // 3. Probe capability and migrate staged/unsupported choices when not yet known supported.
        var didFetchInitialSnapshot = false
        if state.support != .supported {
            guard isStillValid() else { return }
            let initialSnapshot: DirectionSnapshot
            do {
                initialSnapshot = try await client.fetchDirections(expectedUserID: verifiedUserID)
            } catch DirectionAPIError.unsupportedServer {
                guard isStillValid() else { return }
                var updated = sourceStates[sourceID] ?? state
                updated.support = .unsupported
                updated.verifiedBinding = newBinding
                if !updated.hasEverSupportedSync {
                    for edit in updated.preDetectionEdits {
                        upsertStagedEdit(
                            target: edit.target,
                            direction: edit.direction,
                            into: &updated.unsupportedLocalChoices
                        )
                    }
                    updated.preDetectionEdits.removeAll()
                    updated.unsupportedLocalBinding = newBinding
                }
                sourceStates[sourceID] = updated
                persistStates()
                refreshCache(for: source)
                bumpRevision()
                return
            } catch {
                // Outages, timeouts, 5xx, or snapshot owner mismatches preserve existing state.
                return
            }

            guard isStillValid() else { return }
            guard initialSnapshot.userID == verifiedUserID else { return }

            do {
                try store.replaceClean(initialSnapshot, in: remoteScope)
            } catch {
                return
            }

            var updated = sourceStates[sourceID] ?? state
            let wasNeverSupported = !updated.hasEverSupportedSync
            updated.verifiedBinding = newBinding

            let serverKnownTargets = Set(initialSnapshot.entries.map(\.target))

            // Explicit edits staged before first capability detection are real user edits (seed: false).
            var remainingPreDetection: [StagedEdit] = []
            for edit in updated.preDetectionEdits {
                if edit.direction == nil && edit.target == .global { continue }
                do {
                    try store.edit(edit.target, direction: edit.direction, scope: remoteScope, seed: false)
                } catch {
                    remainingPreDetection.append(edit)
                }
            }
            updated.preDetectionEdits = remainingPreDetection

            // Local choices saved on a never-synced unsupported server migrate as atomic seeds
            // only for the same verified account and only for targets absent from the server snapshot.
            let matchesUnsupportedIdentity = updated.unsupportedLocalBinding == newBinding
            if wasNeverSupported && matchesUnsupportedIdentity {
                var remainingUnsupported: [StagedEdit] = []
                for edit in updated.unsupportedLocalChoices {
                    guard let dir = edit.direction else { continue }
                    guard !serverKnownTargets.contains(edit.target) else { continue }
                    do {
                        try store.edit(edit.target, direction: dir, scope: remoteScope, seed: true)
                    } catch {
                        remainingUnsupported.append(edit)
                    }
                }
                updated.unsupportedLocalChoices = remainingUnsupported
                if remainingUnsupported.isEmpty {
                    updated.unsupportedLocalBinding = nil
                }
            } else {
                updated.unsupportedLocalChoices.removeAll()
                updated.unsupportedLocalBinding = nil
            }

            guard updated.preDetectionEdits.isEmpty, updated.unsupportedLocalChoices.isEmpty else {
                sourceStates[sourceID] = updated
                persistStates()
                refreshCache(for: source)
                bumpRevision()
                return
            }

            updated.support = .supported
            updated.hasEverSupportedSync = true

            // Seed missing global default atomically from this device's ReaderPreferences default.
            // DirectionStore.edit(..., seed: true) skips .global if an explicit edit or migrated seed exists.
            if !serverKnownTargets.contains(.global) {
                try? store.edit(.global, direction: deviceDefaultProvider(), scope: remoteScope, seed: true)
            }

            sourceStates[sourceID] = updated
            persistStates()
            refreshCache(for: source)
            bumpRevision()
            didFetchInitialSnapshot = true
        }

        // 4. Drain durable frozen and pending writes one at a time.
        var needsCanonicalFetch = !didFetchInitialSnapshot
        var didSeedMissingGlobal = false

        while true {
            guard isStillValid() else { return }

            let nextWrite: DirectionWrite?
            do {
                nextWrite = try store.freezeNext(in: remoteScope)
            } catch {
                return
            }

            if let write = nextWrite {
                needsCanonicalFetch = true
                do {
                    try await client.putDirection(write)
                } catch DirectionAPIError.targetRejected {
                    guard isStillValid() else { return }
                    try? store.discardFrozen(write, in: remoteScope)
                    refreshCache(for: source)
                    bumpRevision()
                    continue
                } catch DirectionAPIError.invalidWrite {
                    guard isStillValid() else { return }
                    try? store.discardFrozen(write, in: remoteScope)
                    refreshCache(for: source)
                    bumpRevision()
                    continue
                } catch {
                    // Stop on transient errors, keeping the frozen write intact for exact retry.
                    return
                }

                guard isStillValid() else { return }
                do {
                    try store.acknowledge(write, in: remoteScope)
                } catch {
                    return
                }
                refreshCache(for: source)
                bumpRevision()
                continue
            }

            // 5. Fetch the canonical server snapshot after draining (or when refreshing with an empty queue).
            guard needsCanonicalFetch else {
                break
            }
            guard isStillValid() else { return }

            let snapshot: DirectionSnapshot
            do {
                snapshot = try await client.fetchDirections(expectedUserID: verifiedUserID)
            } catch DirectionAPIError.unsupportedServer {
                guard isStillValid() else { return }
                var updated = sourceStates[sourceID] ?? state
                updated.support = .unsupported
                sourceStates[sourceID] = updated
                persistStates()
                refreshCache(for: source)
                bumpRevision()
                return
            } catch {
                return
            }

            guard isStillValid() else { return }
            guard snapshot.userID == verifiedUserID else { return }

            do {
                try store.replaceClean(snapshot, in: remoteScope)
            } catch {
                return
            }
            needsCanonicalFetch = false
            refreshCache(for: source)
            bumpRevision()

            // If the server has no global row and nothing is queued, seed once from device default.
            if !didSeedMissingGlobal,
               !snapshot.entries.contains(where: { $0.target == .global }),
               (try? store.hasPendingWrites(in: remoteScope)) == false
            {
                didSeedMissingGlobal = true
                try? store.edit(.global, direction: deviceDefaultProvider(), scope: remoteScope, seed: true)
                continue
            }

            // Drain any new edits queued concurrently while the canonical GET was in flight.
            if (try? store.hasPendingWrites(in: remoteScope)) == true {
                continue
            }
            break
        }
    }

    // MARK: - Effective Choices & Cache Helpers

    private func cacheKey(for source: Source) -> CacheKey {
        CacheKey(
            sourceID: source.id,
            kind: source.kind,
            normalizedURL: source.baseURL.map(DirectionScope.normalizeServerURL)
        )
    }

    private func clearCachedChoices(forSourceID sourceID: String) {
        cachedChoicesBySource = cachedChoicesBySource.filter { $0.key.sourceID != sourceID }
    }

    private func effectiveChoices(for source: Source) -> [DirectionTarget: ReadingDirection] {
        let key = cacheKey(for: source)
        if let cached = cachedChoicesBySource[key] {
            return cached
        }
        let loaded = computeChoices(for: source)
        cachedChoicesBySource[key] = loaded
        return loaded
    }

    private func refreshCache(for source: Source) {
        cachedChoicesBySource[cacheKey(for: source)] = computeChoices(for: source)
    }

    private func computeChoices(for source: Source) -> [DirectionTarget: ReadingDirection] {
        switch source.kind {
        case .opds, .local:
            return (try? store.choices(in: .local(sourceID: source.id))) ?? [:]

        case .taiyaku:
            let normalizedURL = source.baseURL.map(DirectionScope.normalizeServerURL)
            guard let state = sourceStates[source.id] else {
                return [:]
            }

            var result: [DirectionTarget: ReadingDirection] = [:]
            if let binding = state.verifiedBinding,
               binding.normalizedServerURL == normalizedURL
            {
                let scope = DirectionScope.remote(
                    sourceID: source.id,
                    serverURL: binding.normalizedServerURL,
                    userID: binding.userID
                )
                if state.support == .supported
                    || state.hasEverSupportedSync
                    || (try? store.hasPendingWrites(in: scope)) == true
                {
                    result = (try? store.choices(in: scope)) ?? [:]
                }
            }

            if state.support == .unsupported {
                let matchesURL = state.unsupportedLocalBinding == nil
                    || state.unsupportedLocalBinding?.normalizedServerURL == normalizedURL
                if matchesURL {
                    applyStagedEdits(state.unsupportedLocalChoices, onto: &result)
                }
            }

            let visiblePreDetectionEdits = state.preDetectionEdits.filter { edit in
                guard let editBinding = edit.binding else {
                    return true
                }
                return editBinding == state.verifiedBinding && editBinding.normalizedServerURL == normalizedURL
            }
            applyStagedEdits(visiblePreDetectionEdits, onto: &result)
            return result
        }
    }

    private func applyStagedEdits(
        _ edits: [StagedEdit],
        onto choices: inout [DirectionTarget: ReadingDirection]
    ) {
        for edit in edits {
            if let direction = edit.direction {
                choices[edit.target] = direction
            } else {
                choices.removeValue(forKey: edit.target)
            }
        }
    }

    private func upsertStagedEdit(
        target: DirectionTarget,
        direction: ReadingDirection?,
        binding: VerifiedBinding? = nil,
        into edits: inout [StagedEdit]
    ) {
        edits.removeAll { $0.target == target }
        edits.append(StagedEdit(target: target, direction: direction, binding: binding))
    }

    private func currentGeneration(for sourceID: String) -> UInt64 {
        sourceGenerations[sourceID] ?? 0
    }

    private func bumpRevision() {
        revision &+= 1
    }

    // MARK: - Persistence

    private func persistStates() {
        if let data = try? JSONEncoder().encode(sourceStates) {
            userDefaults.set(data, forKey: Self.stateDefaultsKey)
        }
    }

    private static func loadStates(from defaults: UserDefaults) -> [String: SourceSyncState] {
        guard let data = defaults.data(forKey: stateDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: SourceSyncState].self, from: data)
        else {
            return [:]
        }
        return decoded
    }
}
