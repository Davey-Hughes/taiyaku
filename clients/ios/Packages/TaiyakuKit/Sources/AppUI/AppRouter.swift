import ArchiveReader
import CoreModels
import CryptoKit
import DownloadEngine
import Foundation
import Observation
import OPDSClient
import os
import ReaderEngine
import Storage
import SwiftUI
import TaiyakuAPI

#if canImport(UIKit)
import TaiyakuDesign
import UIKit
#endif

/// Credentials stored per remote source (Taiyaku API key or HTTP Basic username/password).
public enum SourceCredentials: Sendable, Hashable, Codable {
    case apiKey(String)
    case basic(username: String, password: String)

    /// Encoded `Authorization: Basic ...` header value.
    public var authorizationHeaderValue: String {
        taiyakuCredentials.authorizationHeaderValue
    }

    /// Converts to `TaiyakuCredentials` for `TaiyakuClient`.
    public var taiyakuCredentials: TaiyakuCredentials {
        switch self {
        case .apiKey(let key):
            return .apiKey(key)
        case .basic(let username, let password):
            return .basic(username: username, password: password)
        }
    }
}

/// Auth mode options presented when creating or editing a remote source.
public enum SourceAuthMode: String, CaseIterable, Sendable, Hashable {
    case apiKey = "API Key"
    case basic = "Username & Password"
    case none = "None"
}

/// Resolves form credential inputs against any existing saved credentials so editing a source
/// without re-typing secrets preserves existing credentials rather than overwriting them.
public enum SourceCredentialResolver {
    public struct Resolution: Sendable, Equatable {
        /// Effective credentials to use for connection testing and persistence.
        public let effectiveCredentials: SourceCredentials?
        /// Whether stored credentials should be replaced when saving.
        public let shouldReplace: Bool

        public init(effectiveCredentials: SourceCredentials?, shouldReplace: Bool) {
            self.effectiveCredentials = effectiveCredentials
            self.shouldReplace = shouldReplace
        }
    }

    public static func resolve(
        mode: SourceAuthMode,
        apiKey: String,
        username: String,
        password: String,
        existing: SourceCredentials?
    ) -> Resolution {
        switch mode {
        case .none:
            return Resolution(effectiveCredentials: nil, shouldReplace: true)

        case .apiKey:
            let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKey.isEmpty {
                return Resolution(effectiveCredentials: .apiKey(trimmedKey), shouldReplace: true)
            }
            if case .apiKey = existing {
                return Resolution(effectiveCredentials: existing, shouldReplace: false)
            }
            return Resolution(effectiveCredentials: nil, shouldReplace: true)

        case .basic:
            let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !password.isEmpty {
                return Resolution(
                    effectiveCredentials: .basic(username: trimmedUser, password: password),
                    shouldReplace: true
                )
            }
            if case let .basic(savedUser, savedPassword) = existing {
                if trimmedUser.isEmpty || trimmedUser == savedUser {
                    return Resolution(effectiveCredentials: existing, shouldReplace: false)
                }
                return Resolution(
                    effectiveCredentials: .basic(username: trimmedUser, password: savedPassword),
                    shouldReplace: true
                )
            }
            if trimmedUser.isEmpty {
                return Resolution(
                    effectiveCredentials: nil,
                    shouldReplace: true
                )
            }
            return Resolution(
                effectiveCredentials: .basic(username: trimmedUser, password: ""),
                shouldReplace: true
            )
        }
    }
}

/// In-memory draft for the Add Source form so accidental modal dismissals never lose typed inputs.
public struct SourceEditorDraft: Sendable, Hashable {
    public var name: String
    public var urlText: String
    public var authMode: SourceAuthMode
    public var apiKey: String
    public var username: String
    public var password: String
    public var deviceKeyName: String
    public var browsesLive: Bool

    public init(
        name: String = "",
        urlText: String = "",
        authMode: SourceAuthMode,
        apiKey: String = "",
        username: String = "",
        password: String = "",
        deviceKeyName: String = "",
        browsesLive: Bool = false
    ) {
        self.name = name
        self.urlText = urlText
        self.authMode = authMode
        self.apiKey = apiKey
        self.username = username
        self.password = password
        self.deviceKeyName = deviceKeyName
        self.browsesLive = browsesLive
    }

    public static func defaultAuthMode(for kind: SourceKind) -> SourceAuthMode {
        kind == .taiyaku ? .apiKey : .none
    }

    /// The address typed into the form, or `nil` when it cannot be a server's.
    static func serverURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false
        else {
            return nil
        }
        return url
    }

    public static func empty(for kind: SourceKind) -> SourceEditorDraft {
        SourceEditorDraft(authMode: defaultAuthMode(for: kind))
    }

    public func hasContent(for kind: SourceKind) -> Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !apiKey.isEmpty
            || !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !password.isEmpty
            || !deviceKeyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || authMode != Self.defaultAuthMode(for: kind)
            || kind == .opds && browsesLive
    }

    /// Applies a scanned or pasted `TaiyakuConnectPayload` to this draft.
    /// Switches auth mode to `.apiKey`, populates `apiKey`, clears any typed `password`,
    /// updates `urlText` when present, and derives a default `name` from `serverURL.host`
    /// only if `name` is currently blank.
    public func applyingConnectPayload(_ payload: TaiyakuConnectPayload) -> SourceEditorDraft {
        var updated = self
        updated.authMode = .apiKey
        updated.apiKey = payload.apiKey
        updated.password = ""
        if let serverURL = payload.serverURL {
            updated.urlText = serverURL.absoluteString
            if updated.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               let host = serverURL.host,
               !host.isEmpty
            {
                updated.name = host
            }
        }
        return updated
    }
}

/// Resolved initial form state and lifecycle flags for `SourceEditorSheet`.
public struct SourceEditorInitialState: Sendable, Equatable {
    public let name: String
    public let urlText: String
    public let authMode: SourceAuthMode
    public let apiKey: String
    public let username: String
    public let password: String
    public let deviceKeyName: String
    public let browsesLive: Bool
    public let shouldPrefillExistingCredentials: Bool
    public let shouldAutoTestOnAppear: Bool

    public init(
        name: String,
        urlText: String,
        authMode: SourceAuthMode,
        apiKey: String,
        username: String,
        password: String,
        deviceKeyName: String,
        browsesLive: Bool = false,
        shouldPrefillExistingCredentials: Bool,
        shouldAutoTestOnAppear: Bool
    ) {
        self.name = name
        self.urlText = urlText
        self.authMode = authMode
        self.apiKey = apiKey
        self.username = username
        self.password = password
        self.deviceKeyName = deviceKeyName
        self.browsesLive = browsesLive
        self.shouldPrefillExistingCredentials = shouldPrefillExistingCredentials
        self.shouldAutoTestOnAppear = shouldAutoTestOnAppear
    }

    public static func resolve(
        kind: SourceKind,
        existingSource: Source?,
        initialDraft: SourceEditorDraft?,
        incomingConnectPayload: TaiyakuConnectPayload?
    ) -> SourceEditorInitialState {
        if let existingSource {
            if let payload = incomingConnectPayload {
                return SourceEditorInitialState(
                    name: existingSource.name,
                    urlText: existingSource.baseURL?.absoluteString ?? payload.serverURL?.absoluteString ?? "",
                    authMode: .apiKey,
                    apiKey: payload.apiKey,
                    username: "",
                    password: "",
                    deviceKeyName: "",
                    browsesLive: existingSource.browsesLive,
                    shouldPrefillExistingCredentials: false,
                    shouldAutoTestOnAppear: true
                )
            }
            return SourceEditorInitialState(
                name: existingSource.name,
                urlText: existingSource.baseURL?.absoluteString ?? "",
                authMode: SourceEditorDraft.defaultAuthMode(for: kind),
                apiKey: "",
                username: "",
                password: "",
                deviceKeyName: "",
                browsesLive: existingSource.browsesLive,
                shouldPrefillExistingCredentials: true,
                shouldAutoTestOnAppear: false
            )
        }

        let baseDraft = initialDraft ?? .empty(for: kind)
        if let payload = incomingConnectPayload {
            let applied = baseDraft.applyingConnectPayload(payload)
            return SourceEditorInitialState(
                name: applied.name,
                urlText: applied.urlText,
                authMode: applied.authMode,
                apiKey: applied.apiKey,
                username: applied.username,
                password: applied.password,
                deviceKeyName: applied.deviceKeyName,
                browsesLive: applied.browsesLive,
                shouldPrefillExistingCredentials: false,
                shouldAutoTestOnAppear: true
            )
        }

        return SourceEditorInitialState(
            name: baseDraft.name,
            urlText: baseDraft.urlText,
            authMode: baseDraft.authMode,
            apiKey: baseDraft.apiKey,
            username: baseDraft.username,
            password: baseDraft.password,
            deviceKeyName: baseDraft.deviceKeyName,
            browsesLive: baseDraft.browsesLive,
            shouldPrefillExistingCredentials: false,
            shouldAutoTestOnAppear: false
        )
    }
}

/// What the sheet decides about live browsing, outside the view so that tests reach it.
struct LiveBrowsingChoice: Equatable {
    let showsSwitch: Bool
    /// What the save says about live browsing. Nil for a kind that cannot be browsed live, and for an edit that leaves the
    /// switch alone: the source can have been switched elsewhere while the sheet was open, and then stays as it is.
    let valueToSave: Bool?
    /// Whether the save switches a source that is there already to live browsing, at which series can leave Library.
    let turnsLive: Bool

    /// `existing` is the source as it is stored now, and `isOnAtFirst` what the switch said when the sheet was opened.
    init(kind: SourceKind, existing: Source?, isOn: Bool, isOnAtFirst: Bool) {
        showsSwitch = kind == .opds
        valueToSave = showsSwitch && (existing == nil || isOn != isOnAtFirst) ? isOn : nil
        turnsLive = valueToSave == true && existing?.browsesLive == false
    }
}

/// What is asked before a switch to live browsing lets series leave Library.
struct LiveSwitchQuestion: Equatable {
    let title: String
    let message: String

    /// Nil when no series would leave, so there is nothing to ask. With an empty name field the question has the name
    /// that the person knows the source by.
    init?(typedName: String, storedName: String, seriesLeaving: Int) {
        guard seriesLeaving > 0 else { return nil }
        let typedName = typedName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typedName.isEmpty ? storedName : typedName
        title = "Browse “\(name)” live?"
        let leave = seriesLeaving == 1 ? "leaves" : "leave"
        message = "\(seriesLeaving) series that you haven't read or downloaded \(leave) Library. "
            + "Your places and downloads stay."
    }
}

/// Injectable secret storage abstraction so the app shell can wire iOS Keychain without `AppUI`
/// coupling directly to Security framework APIs.
public protocol CredentialProvider: Sendable {
    func credentials(for authRef: String) throws -> SourceCredentials?
    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws
    func deleteCredentials(for authRef: String) throws
}

/// Thread-safe in-memory fallback implementation of `CredentialProvider` for previews and tests.
public final class InMemoryCredentialProvider: CredentialProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: SourceCredentials] = [:]

    public init(initial: [String: SourceCredentials] = [:]) {
        self.storage = initial
    }

    public func credentials(for authRef: String) throws -> SourceCredentials? {
        lock.withLock { storage[authRef] }
    }

    public func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        lock.withLock { storage[authRef] = credentials }
    }

    public func deleteCredentials(for authRef: String) throws {
        _ = lock.withLock { storage.removeValue(forKey: authRef) }
    }
}

/// Top-level navigation destinations shared by iPhone `TabView` and iPad `NavigationSplitView`.
public enum AppTab: String, CaseIterable, Identifiable, Sendable, Hashable {
    case library
    case downloads
    case sources
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .library: return "Library"
        case .downloads: return "Downloads"
        case .sources: return "Sources"
        case .settings: return "Settings"
        }
    }

    public var systemImage: String {
        switch self {
        case .library: return "books.vertical"
        case .downloads: return "arrow.down.circle"
        case .sources: return "server.rack"
        case .settings: return "gearshape"
        }
    }
}

/// Active scope for the Library browse view (all sources, a specific Taiyaku or OPDS server library,
/// a group of a Taiyaku server's libraries, or a single non-library source).
public enum LibraryScope: Sendable, Hashable {
    case all
    case taiyakuLibrary(sourceID: String, libraryID: String)
    case taiyakuGroup(sourceID: String, groupID: String)
    case opdsLibrary(sourceID: String, libraryID: String)
    case source(sourceID: String)
}

/// Pure layout model for sidebar sections across Taiyaku, multi-library OPDS, and flat sources.
public struct SidebarLayoutModel: Sendable, Equatable {
    public struct TaiyakuSection: Sendable, Equatable, Identifiable {
        public var id: String { source.id }
        public let source: Source
        /// Without the groups that hold no library: a heading over nothing would read as a fault.
        public let entries: [TaiyakuLibraryEntry]
    }

    public struct SourceSection: Sendable, Equatable, Identifiable {
        public var id: String { source.id }
        public let source: Source
        public let libraries: [OPDSLibrary]
        public let isCollapsible: Bool
        public let defaultIsExpanded: Bool
    }

    public let taiyakuSections: [TaiyakuSection]
    public let opdsSections: [SourceSection]
    public let otherSources: [Source]

    /// Collapses a single Taiyaku server into the root "Libraries" section when no other rows exist.
    public var mergesSingleTaiyakuSectionIntoRoot: Bool {
        taiyakuSections.count == 1 && opdsSections.isEmpty && otherSources.isEmpty
    }

    /// The libraries of an OPDS source that the sidebar and the chips list.
    static func listedLibraries(of source: Source, in bySourceID: [String: [OPDSLibrary]]) -> [OPDSLibrary] {
        // A live source has one page, whatever libraries its server has.
        source.browsesLive ? [] : bySourceID[source.id] ?? []
    }

    public static func defaultOPDSExpansionState(libraryCount: Int, sourceCount: Int) -> Bool {
        !(libraryCount > 5 && sourceCount > 1)
    }

    public static func build(
        sources: [Source],
        taiyakuLibrariesBySourceID: [String: [TaiyakuLibrary]],
        taiyakuGroupsBySourceID: [String: [TaiyakuLibraryGroup]],
        opdsLibrariesBySourceID: [String: [OPDSLibrary]]
    ) -> SidebarLayoutModel {
        var taiyakuSections: [TaiyakuSection] = []
        var opdsSections: [SourceSection] = []
        var otherSources: [Source] = []

        for source in sources {
            switch source.kind {
            case .taiyaku:
                let libraries = taiyakuLibrariesBySourceID[source.id] ?? []
                if !libraries.isEmpty {
                    taiyakuSections.append(TaiyakuSection(
                        source: source,
                        entries: TaiyakuLibraryLayout.entries(
                            libraries: libraries,
                            groups: taiyakuGroupsBySourceID[source.id] ?? [],
                            keepingEmptyGroups: false
                        )
                    ))
                } else {
                    otherSources.append(source)
                }
            case .opds:
                let libraries = listedLibraries(of: source, in: opdsLibrariesBySourceID)
                // Keep 0- or 1-library OPDS servers flat in Other Sources instead of wrapping a single row.
                if libraries.count >= 2 {
                    opdsSections.append(SourceSection(
                        source: source,
                        libraries: libraries,
                        isCollapsible: true,
                        defaultIsExpanded: defaultOPDSExpansionState(
                            libraryCount: libraries.count,
                            sourceCount: sources.count
                        )
                    ))
                } else {
                    otherSources.append(source)
                }
            case .local:
                otherSources.append(source)
            }
        }

        return SidebarLayoutModel(
            taiyakuSections: taiyakuSections,
            opdsSections: opdsSections,
            otherSources: otherSources
        )
    }
}

/// Unified sidebar & tab navigation destination shared by iPad `NavigationSplitView` and iPhone `TabView`.
public enum SidebarDestination: Sendable, Hashable {
    case library(LibraryScope)
    case downloads
    case sources
    case settings

    /// Detail stack identity kept stable across library scope switches so `LibraryView` and its search bar stay mounted.
    var detailStackID: AppTab {
        switch self {
        case .library: return .library
        case .downloads: return .downloads
        case .sources: return .sources
        case .settings: return .settings
        }
    }
}

/// Errors surfaced by `AppEnvironment` user actions.
public enum AppEnvironmentError: LocalizedError, Sendable {
    case invalidURL
    case missingSource
    case missingCredentials
    case unsupportedLocalArchive(String)
    case serverSentWebPage
    case streamingUnavailable
    case importInProgress

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Enter a valid HTTP or HTTPS server URL."
        case .missingSource:
            return "The configured source for this item could not be found."
        case .missingCredentials:
            return "Enter both username and password to sign in."
        case .unsupportedLocalArchive(let name):
            return "“\(name)” does not contain readable comic pages or EPUB chapters."
        case .serverSentWebPage:
            return DownloadManager.webPageInsteadOfFileReason
        case .streamingUnavailable:
            return "This OPDS publication does not advertise page streaming. Download it to read offline."
        case .importInProgress:
            return "Another import is still running. Wait for it to finish, then choose the files again."
        }
    }
}

/// Active presentation payload for launching the full-screen comic or EPUB reader.
public struct ReaderSession: Identifiable, Sendable {
    public let id: UUID
    public let volume: Volume
    public let editions: [Edition]
    public let initialEditionKey: String?
    public let initialPage: Int
    public let explicitEditionKey: String?
    public let explicitPage: Int?
    public let source: Source?
    public let workDetail: TaiyakuWorkDetail?
    public let directPageProvider: (any PageProvider)?
    public let initialRegroupBreakpointsByEdition: [String: Set<Int>]
    public let initialLandscapePagesByEdition: [String: Set<Int>]
    public let initialCompanionEditionKey: String?
    public let initialBookLocator: BookLocator?
    public let explicitBookLocator: BookLocator?
    public let preferredMediaKind: MediaKind?
    public let landAtEnd: Bool
    public let directionContext: DirectionContext
    public let directionChoice: DirectionChoice

    public init(
        id: UUID = UUID(),
        volume: Volume,
        editions: [Edition],
        initialEditionKey: String? = nil,
        initialPage: Int = 0,
        explicitEditionKey: String? = nil,
        explicitPage: Int? = nil,
        source: Source? = nil,
        workDetail: TaiyakuWorkDetail? = nil,
        directPageProvider: (any PageProvider)? = nil,
        initialRegroupBreakpointsByEdition: [String: Set<Int>] = [:],
        initialLandscapePagesByEdition: [String: Set<Int>] = [:],
        initialCompanionEditionKey: String? = nil,
        initialBookLocator: BookLocator? = nil,
        explicitBookLocator: BookLocator? = nil,
        preferredMediaKind: MediaKind? = nil,
        landAtEnd: Bool = false,
        directionContext: DirectionContext = DirectionContext(),
        directionChoice: DirectionChoice = DirectionChoice(inherited: .rtl)
    ) {
        self.id = id
        self.volume = volume
        self.editions = editions
        self.initialEditionKey = initialEditionKey
        self.initialPage = initialPage
        self.explicitEditionKey = explicitEditionKey
        self.explicitPage = explicitPage
        self.source = source
        self.workDetail = workDetail
        self.directPageProvider = directPageProvider
        self.initialRegroupBreakpointsByEdition = initialRegroupBreakpointsByEdition
        self.initialLandscapePagesByEdition = initialLandscapePagesByEdition
        self.initialCompanionEditionKey = initialCompanionEditionKey
        self.initialBookLocator = initialBookLocator
        self.explicitBookLocator = explicitBookLocator
        self.preferredMediaKind = preferredMediaKind
        self.landAtEnd = landAtEnd
        self.directionContext = directionContext
        self.directionChoice = directionChoice
    }
}

/// Pure policy deciding whether opening `session` should hold the loading state before mounting the reader.
enum ReaderHydrationPolicy {
    static func shouldAwaitInitialHydration(
        session: ReaderSession,
        activeEdition: Edition?,
        isHandoffSession: Bool
    ) -> Bool {
        let isEPUBSession = (activeEdition?.mediaKind ?? session.preferredMediaKind ?? session.volume.mediaKind) == .epub
        let hasLocalArchive = activeEdition?.downloadState.isCompleted == true
            || (activeEdition?.remoteURL?.isFileURL == true
                && activeEdition?.remoteURL.map { FileManager.default.fileExists(atPath: $0.path) } == true)

        let needsTaiyakuHydration = session.source?.kind == .taiyaku
            && session.directPageProvider == nil
            && session.workDetail == nil
        let needsOPDSManifestHydration = session.source?.kind == .opds
            && session.directPageProvider == nil
            && !hasLocalArchive
            && activeEdition?.streamMetadata?.needsManifestFetch == true

        let isHandoffComic = isHandoffSession && !isEPUBSession
        return isEPUBSession
            || (!hasLocalArchive && (needsTaiyakuHydration || isHandoffComic))
            || needsOPDSManifestHydration
    }
}

/// Races a local book's server preparation against a short opening window so a downloaded or
/// cached book opens at its stored place without cancelling the in-flight server check.
enum LocalBookOpeningRace {
    /// Grace window before opening a local book while its server has not answered yet.
    static let defaultGracePeriod: Duration = .milliseconds(1500)

    enum InitialOutcome: Sendable {
        case prepared(TaiyakuReaderPreparation)
        case failed(Error)
        case timedOut(pending: Task<TaiyakuReaderPreparation, Error>)
    }

    @MainActor
    static func awaitInitialOutcome(
        gracePeriod: Duration = defaultGracePeriod,
        prepare: @escaping @MainActor () async throws -> TaiyakuReaderPreparation
    ) async -> InitialOutcome {
        let prepTask = Task { @MainActor in
            try await prepare()
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumed = OSAllocatedUnfairLock<Bool>(initialState: false)
                @Sendable func finish(_ outcome: InitialOutcome) {
                    let shouldResume = resumed.withLock { already -> Bool in
                        guard !already else { return false }
                        already = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(returning: outcome)
                    }
                }

                let timerTask = Task {
                    do {
                        try await Task.sleep(for: gracePeriod)
                        finish(.timedOut(pending: prepTask))
                    } catch {
                        // Cancelled once preparation finishes or the caller cancels.
                    }
                }

                Task { @MainActor in
                    let result = await prepTask.result
                    timerTask.cancel()
                    switch result {
                    case .success(let prep):
                        finish(.prepared(prep))
                    case .failure(let error):
                        finish(.failed(error))
                    }
                }
            }
        } onCancel: {
            prepTask.cancel()
        }
    }

    @MainActor
    static func run(
        gracePeriod: Duration = defaultGracePeriod,
        prepare: @escaping @MainActor () async throws -> TaiyakuReaderPreparation,
        onPrepared: @MainActor (TaiyakuReaderPreparation) async -> Void,
        openLocal: @MainActor () async -> Bool,
        onLatePrepared: @MainActor (TaiyakuReaderPreparation) async -> Void,
        onOpenedWithoutAnswer: @MainActor () -> Void
    ) async {
        let outcome = await awaitInitialOutcome(gracePeriod: gracePeriod, prepare: prepare)

        switch outcome {
        case .prepared(let prep):
            guard !Task.isCancelled else { return }
            await onPrepared(prep)
        case .failed:
            guard !Task.isCancelled else { return }
            if await openLocal() {
                onOpenedWithoutAnswer()
            }
        case .timedOut(let pending):
            defer { pending.cancel() }
            guard !Task.isCancelled else { return }
            await withTaskCancellationHandler {
                guard await openLocal() else { return }
                guard !Task.isCancelled else { return }
                do {
                    let prep = try await pending.value
                    guard !Task.isCancelled else { return }
                    await onLatePrepared(prep)
                } catch {
                    guard !Task.isCancelled else { return }
                    onOpenedWithoutAnswer()
                }
            } onCancel: {
                pending.cancel()
            }
        }
    }
}

/// Pure-Swift staging state machine keeping the outgoing reader session visible on top while an
/// incoming volume hydrates and renders its first page behind it, eliminating switch flashes.
struct ReaderSessionHandoffState: Sendable {
    struct Entry: Identifiable, Sendable {
        let session: ReaderSession
        let previousVolumeShortLabel: String?

        var id: UUID { session.id }
    }

    private(set) var mountedEntries: [Entry]
    private(set) var activeSessionID: UUID
    private(set) var stagingSessionID: UUID?
    private(set) var fadingOutSessionID: UUID?
    private(set) var previousSession: ReaderSession?
    private(set) var pendingPreviousSnapshot: ReaderSession?

    init(initialSession: ReaderSession) {
        self.mountedEntries = [Entry(session: initialSession, previousVolumeShortLabel: nil)]
        self.activeSessionID = initialSession.id
    }

    var activeSession: ReaderSession {
        mountedEntries.first(where: { $0.id == activeSessionID })?.session
            ?? mountedEntries.first!.session
    }

    @discardableResult
    mutating func beginHandoff(
        previousSnapshot: ReaderSession?,
        previousVolumeShortLabel: String?,
        nextSession: ReaderSession
    ) -> Bool {
        guard stagingSessionID == nil else { return false }
        if let fadingID = fadingOutSessionID {
            mountedEntries.removeAll { $0.id == fadingID }
            fadingOutSessionID = nil
        }
        pendingPreviousSnapshot = previousSnapshot
        stagingSessionID = nextSession.id
        mountedEntries.append(
            Entry(session: nextSession, previousVolumeShortLabel: previousVolumeShortLabel)
        )
        return true
    }

    @discardableResult
    mutating func promoteReadySession(
        _ sessionID: UUID,
        animateOutgoingFade: Bool
    ) -> (promoted: Bool, fadingOutID: UUID?) {
        guard stagingSessionID == sessionID else { return (false, nil) }
        let outgoingID = activeSessionID
        previousSession = pendingPreviousSnapshot
        pendingPreviousSnapshot = nil
        stagingSessionID = nil
        activeSessionID = sessionID

        if animateOutgoingFade {
            fadingOutSessionID = outgoingID
            return (true, outgoingID)
        } else {
            mountedEntries.removeAll { $0.id == outgoingID }
            fadingOutSessionID = nil
            return (true, nil)
        }
    }

    @discardableResult
    mutating func promoteFailedSession(_ sessionID: UUID) -> Bool {
        guard stagingSessionID == sessionID else { return false }
        let outgoingID = activeSessionID
        previousSession = pendingPreviousSnapshot
        pendingPreviousSnapshot = nil
        stagingSessionID = nil
        activeSessionID = sessionID
        mountedEntries.removeAll { $0.id == outgoingID }
        fadingOutSessionID = nil
        return true
    }

    mutating func finishFadeOut(of sessionID: UUID) {
        guard fadingOutSessionID == sessionID else { return }
        mountedEntries.removeAll { $0.id == sessionID }
        fadingOutSessionID = nil
    }

    @discardableResult
    mutating func cancelStaging() -> Bool {
        guard let stagedID = stagingSessionID else { return false }
        mountedEntries.removeAll { $0.id == stagedID }
        stagingSessionID = nil
        pendingPreviousSnapshot = nil
        return true
    }

    func zIndex(for sessionID: UUID) -> Double {
        if sessionID == fadingOutSessionID { return 2 }
        if sessionID == activeSessionID { return 1 }
        return 0
    }

    func isInteractive(_ sessionID: UUID) -> Bool {
        sessionID == activeSessionID && stagingSessionID == nil
    }
}

/// Result of reconciling remote Taiyaku sidecar details and reading progress when opening a volume.
public struct TaiyakuReaderPreparation: Sendable {
    public let detail: TaiyakuWorkDetail?
    public let comicEditions: [Edition]
    public let bookEditions: [Edition]
    public let isBookTarget: Bool
    public let resolvedEditionKey: String?
    public let resolvedPageIndex: Int
    public let resolvedBookLocator: BookLocator?
    /// The server positions that replaced this device's, by edition key.
    public let adoptedProgress: [String: ReadingProgress]
    /// Newer server positions in editions that also hold a turn the server was never compared with. The
    /// turn was left in place, for the reader to choose.
    public let conflictingProgress: [String: ReadingProgress]
    /// `false` when the server could not say what it holds, or it could not be mapped to pages.
    public let didReadServerPositions: Bool
    /// Editions with a server position that the work detail cannot map to a page.
    public let unmappedEditionKeys: Set<String>
    /// Ordered server positions returned by `GET /api/works/{slug}/progress`: newest first among the editions
    /// the work has, then any on a key it no longer has.
    public let remotePositions: [TaiyakuPositionDTO]
    /// Optional active server clear id returned by `GET /api/works/{slug}/progress`.
    public let remoteClearedID: String?
    /// `true` when the server supports checked position saves (`save` ids on positions).
    public let usesCheckedSaves: Bool
    /// Persisted/detected conflict offers keyed by the edition whose waiting turn conflicted.
    public let pendingOffersByEdition: [String: PendingPositionOffer]
    /// Highest confirmed save sequence observed when reading server positions for this preparation.
    public let observationSeqFloor: Int64
    /// `true` when this device already knew the volume was finished before preparing this open.
    public let priorWasFinished: Bool
    /// A finished position newly adopted from another device when `priorWasFinished` is `false`.
    public let adoptedFinishPosition: ReadingProgress?
    /// Checked-save offer payload for `adoptedFinishPosition`; never persisted to `pending_position_offers`.
    public let adoptedFinishOffer: PendingPositionOffer?

    public var didAdoptRemoteProgress: Bool {
        !adoptedProgress.isEmpty
    }

    func didReadServerPosition(in editionKey: String?) -> Bool {
        didReadServerPositions && !(editionKey.map(unmappedEditionKeys.contains) ?? false)
    }

    func mappedProgress(for position: TaiyakuPositionDTO, volumeID: String) -> ReadingProgress? {
        guard let detail, detail.editions[position.edition] != nil else { return nil }
        let allEditions = comicEditions + bookEditions
        var remote = TaiyakuClient.readingProgress(from: position, detail: detail, volumeID: volumeID)
        let edition = allEditions.first(where: { $0.key == position.edition })
        if remote.totalPages == 0 {
            remote.totalPages = edition?.pageCount ?? 0
        }
        if (edition?.mediaKind == .epub || detail.editions[position.edition]?.isBook == true),
           remote.bookLocator == nil,
           remote.totalPages > 0
        {
            remote.bookLocator = AppEnvironment.proportionalBookLocator(
                pageIndex: remote.pageIndex,
                totalPages: remote.totalPages
            )
        }
        return remote
    }

    public init(
        detail: TaiyakuWorkDetail?,
        comicEditions: [Edition],
        bookEditions: [Edition] = [],
        isBookTarget: Bool = false,
        resolvedEditionKey: String?,
        resolvedPageIndex: Int,
        resolvedBookLocator: BookLocator? = nil,
        adoptedProgress: [String: ReadingProgress],
        conflictingProgress: [String: ReadingProgress],
        didReadServerPositions: Bool,
        unmappedEditionKeys: Set<String>,
        remotePositions: [TaiyakuPositionDTO] = [],
        remoteClearedID: String? = nil,
        usesCheckedSaves: Bool = false,
        pendingOffersByEdition: [String: PendingPositionOffer] = [:],
        observationSeqFloor: Int64 = 0,
        priorWasFinished: Bool = false,
        adoptedFinishPosition: ReadingProgress? = nil,
        adoptedFinishOffer: PendingPositionOffer? = nil
    ) {
        self.detail = detail
        self.comicEditions = comicEditions
        self.bookEditions = bookEditions
        self.isBookTarget = isBookTarget
        self.resolvedEditionKey = resolvedEditionKey
        self.resolvedPageIndex = resolvedPageIndex
        self.resolvedBookLocator = resolvedBookLocator
        self.adoptedProgress = adoptedProgress
        self.conflictingProgress = conflictingProgress
        self.didReadServerPositions = didReadServerPositions
        self.unmappedEditionKeys = unmappedEditionKeys
        self.remotePositions = remotePositions
        self.remoteClearedID = remoteClearedID
        self.usesCheckedSaves = usesCheckedSaves
        self.pendingOffersByEdition = pendingOffersByEdition
        self.observationSeqFloor = observationSeqFloor
        self.priorWasFinished = priorWasFinished
        self.adoptedFinishPosition = adoptedFinishPosition
        self.adoptedFinishOffer = adoptedFinishOffer
    }
}

/// Outcome of loading a Taiyaku volume's structured `/book` payload for the reader.
public enum TaiyakuBookLoadOutcome: Sendable, Equatable {
    case loaded(book: TaiyakuBookDocument, fromCache: Bool, isOffline: Bool)
    case fallback(reason: TaiyakuBookUnavailableReason?, errorMessage: String?)
}

enum TaiyakuBookRevalidationOutcome: Sendable, Equatable {
    case updated(TaiyakuBookDocument)
    case notModified
    case unavailable(TaiyakuBookUnavailableReason)
    case offline
    case failed
}

struct TaiyakuBookOpenResolution: Equatable, Sendable {
    let targetEditionKey: String?
    let requestedEditionKey: String?
    let isOffline: Bool
    let shouldFallbackToArchive: Bool
}

enum TaiyakuBookOpenPolicy {
    static func resolveInitialOpen(
        book: TaiyakuBookDocument,
        editions: [Edition],
        requestedEditionKey: String?,
        isOffline: Bool
    ) -> TaiyakuBookOpenResolution {
        let selectable = TaiyakuBookPolicy.selectableEditions(
            from: editions,
            in: book,
            isOffline: isOffline
        )
        guard !selectable.isEmpty else {
            return TaiyakuBookOpenResolution(
                targetEditionKey: nil,
                requestedEditionKey: requestedEditionKey,
                isOffline: isOffline,
                shouldFallbackToArchive: true
            )
        }
        let targetKey = requestedEditionKey.flatMap { key in
            selectable.contains(where: { $0.key == key }) ? key : nil
        } ?? selectable[0].key
        return TaiyakuBookOpenResolution(
            targetEditionKey: targetKey,
            requestedEditionKey: targetKey == requestedEditionKey ? nil : requestedEditionKey,
            isOffline: isOffline,
            shouldFallbackToArchive: false
        )
    }

    static func resolveAfterRevalidation(
        outcome: TaiyakuBookRevalidationOutcome,
        currentBook: TaiyakuBookDocument,
        editions: [Edition],
        currentEditionKey: String?,
        currentIsOffline: Bool,
        requestedEditionKey: String?,
        userChangedEdition: Bool
    ) -> TaiyakuBookOpenResolution {
        switch outcome {
        case .updated(let updatedBook):
            let selectable = TaiyakuBookPolicy.selectableEditions(
                from: editions,
                in: updatedBook,
                isOffline: false
            )
            let desired = userChangedEdition ? currentEditionKey : (requestedEditionKey ?? currentEditionKey)
            let nextKey = desired.flatMap { key in
                selectable.contains(where: { $0.key == key }) ? key : nil
            } ?? selectable.first?.key
            return TaiyakuBookOpenResolution(
                targetEditionKey: nextKey,
                requestedEditionKey: nil,
                isOffline: false,
                shouldFallbackToArchive: selectable.isEmpty
            )

        case .notModified:
            let selectable = TaiyakuBookPolicy.selectableEditions(
                from: editions,
                in: currentBook,
                isOffline: false
            )
            let desired = userChangedEdition ? currentEditionKey : (requestedEditionKey ?? currentEditionKey)
            let nextKey = desired.flatMap { key in
                selectable.contains(where: { $0.key == key }) ? key : nil
            } ?? selectable.first?.key
            return TaiyakuBookOpenResolution(
                targetEditionKey: nextKey,
                requestedEditionKey: nil,
                isOffline: false,
                shouldFallbackToArchive: selectable.isEmpty
            )

        case .offline:
            let selectable = TaiyakuBookPolicy.selectableEditions(
                from: editions,
                in: currentBook,
                isOffline: true
            )
            guard !selectable.isEmpty else {
                return TaiyakuBookOpenResolution(
                    targetEditionKey: nil,
                    requestedEditionKey: nil,
                    isOffline: true,
                    shouldFallbackToArchive: true
                )
            }
            let nextKey = currentEditionKey.flatMap { key in
                selectable.contains(where: { $0.key == key }) ? key : nil
            } ?? selectable[0].key
            return TaiyakuBookOpenResolution(
                targetEditionKey: nextKey,
                requestedEditionKey: nil,
                isOffline: true,
                shouldFallbackToArchive: false
            )

        case .unavailable, .failed:
            return TaiyakuBookOpenResolution(
                targetEditionKey: currentEditionKey,
                requestedEditionKey: requestedEditionKey,
                isOffline: currentIsOffline,
                shouldFallbackToArchive: false
            )
        }
    }
}

/// Pending `taiyaku://connect` deep-link request queued for user confirmation in the source editor.
public struct PendingConnectRequest: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let payload: TaiyakuConnectPayload
    public let existingSource: Source?
    public let draft: SourceEditorDraft

    public init(
        id: UUID = UUID(),
        payload: TaiyakuConnectPayload,
        existingSource: Source?,
        draft: SourceEditorDraft
    ) {
        self.id = id
        self.payload = payload
        self.existingSource = existingSource
        self.draft = draft
    }
}

/// What the server of an OPDS source found.
struct OPDSSearchAnswer: Sendable {
    let hits: [OPDSSearchHit]
    /// The series of each book among the hits that the library has, by the publication's ID.
    let savedSeriesIDs: [String: String]
}

extension OPDSSearchAnswer {
    /// Looks up which of the books the library has by now.
    init(hits: [OPDSSearchHit], sourceID: String, catalog: CatalogStore) async throws {
        let books = hits.compactMap { hit -> (id: String, listing: String)? in
            guard case .book(let publication) = hit else { return nil }
            return (publication.id, OPDSAdapter.volumeID(of: publication, sourceID: sourceID))
        }
        let seriesIDs = try await catalog.seriesIDs(ofListings: books.map { $0.listing }, sourceID: sourceID)
        let saved = books.compactMap { book in seriesIDs[book.listing].map { (book.id, $0) } }
        self.init(hits: hits, savedSeriesIDs: Dictionary(saved, uniquingKeysWith: { first, _ in first }))
    }
}

/// Central observable application state coordinating storage, sync, downloads, and reader launch.
@MainActor
@Observable
public final class AppEnvironment {
    private static let preferencesDefaultsKey = "dev.taiyaku.readerPreferences.v1"
    static let unshownPositionsDefaultsKey = "dev.taiyaku.unshownServerPositions.v1"
    private static let opdsRefreshDefaultsKey = "dev.taiyaku.opdsRefreshes.v1"
    private static let opdsSearchSupportDefaultsKey = "taiyaku.opdsSearchSupport"
    private static let readSearchFilesDefaultsKey = "taiyaku.opdsSearchFiles"
    private static let opdsVersionsDefaultsKey = "taiyaku.opdsVersions"
    static let taiyakuSyncDatesDefaultsKey = "dev.taiyaku.taiyakuSyncDates.v1"
    private static let unfinishedFirstReadsDefaultsKey = "dev.taiyaku.unfinishedFirstReads.v1"
    private static let formerAddressesDefaultsKey = "dev.taiyaku.opdsFormerAddresses.v1"
    private static let pendingServerMoveDefaultsKey = "dev.taiyaku.opdsPendingServerMove.v1"
    public static let librarySortOrderDefaultsKey = "taiyaku.librarySortOrder"

    public let database: DatabaseManager
    public let catalogStore: CatalogStore
    public let progressStore: ProgressStore
    public let readerLayoutStore: ReaderLayoutStore
    /// One for the app: what one reader measured is there for the next, and the next volume's reader, which opens before
    /// the last one has closed, measures no second pair beside it.
    public let pageMeasurer: PageMeasurer
    public let directionStore: DirectionStore
    public let directionCoordinator: DirectionCoordinator
    public let downloadStore: DownloadStore
    public let downloadManager: DownloadManager
    public let bookCacheStore: BookCacheStore
    public let credentials: any CredentialProvider
    public let coverCache: CoverImageCache
    public static let defaultEPUBCacheLimitBytes: Int64 = 512 * 1024 * 1024

    public let localStorageDirectory: URL
    public let epubCacheDirectory: URL
    public let epubCacheLimitBytes: Int64

    public var selectedDestination: SidebarDestination = .library(.all) {
        didSet {
            if case .library(let scope) = selectedDestination,
               selectedLibraryScope != scope
            {
                selectedLibraryScope = scope
            }
        }
    }

    public var selectedLibraryScope: LibraryScope = .all {
        didSet {
            if oldValue != selectedLibraryScope {
                searchAllLibraries = false
                endSearchIfChosenPageHasNone()
            }
            if case .library(let currentScope) = selectedDestination,
               currentScope != selectedLibraryScope
            {
                selectedDestination = .library(selectedLibraryScope)
            }
        }
    }

    public var selectedTab: AppTab {
        get { selectedDestination.detailStackID }
        set {
            switch newValue {
            case .library:
                selectedDestination = .library(selectedLibraryScope)
            case .downloads:
                selectedDestination = .downloads
            case .sources:
                selectedDestination = .sources
            case .settings:
                selectedDestination = .settings
            }
        }
    }

    public var preferences: ReaderPreferences {
        didSet {
            persistPreferences()
            if preferences.imageCacheLimitMB != oldValue.imageCacheLimitMB {
                coverCache.updateLimit(megabytes: preferences.imageCacheLimitMB)
            }
            if preferences.readingDirection != oldValue.readingDirection {
                directionCoordinator.notifyDeviceDefaultChanged()
            }
        }
    }

    /// The measurer a reader gets: none while page matching is turned off.
    var readerPageMeasurer: PageMeasurer? {
        preferences.pageMatching ? pageMeasurer : nil
    }

    public var librarySortOrder: LibrarySortOrder {
        didSet {
            guard librarySortOrder != oldValue else { return }
            userDefaults.set(librarySortOrder.rawValue, forKey: Self.librarySortOrderDefaultsKey)
        }
    }

    public private(set) var sources: [Source] = []
    /// The sources that a refresh reads.
    var refreshableSources: [Source] { sources.filter(\.isReadByRefresh) }
    public private(set) var taiyakuLibraries: [TaiyakuLibrary] = []
    public private(set) var taiyakuLibraryGroups: [TaiyakuLibraryGroup] = []
    public private(set) var opdsLibraries: [OPDSLibrary] = []
    public private(set) var opdsLibrariesBySourceID: [String: [OPDSLibrary]] = [:]
    private var sidebarExpansionOverrides: [String: Bool] = [:]
    let libraryGroupCollapse: LibraryGroupCollapse
    let libraryArrangements = LibraryArrangements()
    public private(set) var series: [Series] = []
    public private(set) var continueReading: [Volume] = []
    public private(set) var isRefreshing: Bool = false
    public var autoRefreshCooldown: TimeInterval = 60
    public private(set) var lastAutoRefreshDate: Date?
    /// What came of the last refresh of each OPDS source, by source ID.
    private(set) var opdsRefreshRecords: [String: OPDSRefreshRecord] = [:] {
        didSet {
            userDefaults.set(try? JSONEncoder().encode(opdsRefreshRecords), forKey: Self.opdsRefreshDefaultsKey)
        }
    }
    /// When the last good refresh of each Taiyaku source ended, by source ID.
    private(set) var taiyakuSyncDates: [String: Date] = [:] {
        didSet { userDefaults.set(taiyakuSyncDates, forKey: Self.taiyakuSyncDatesDefaultsKey) }
    }
    /// How each OPDS source is searched, by source ID. A source without an entry was not checked.
    private(set) var opdsSearchSupport: [String: OPDSSearchSupport] = [:] {
        didSet {
            userDefaults.set(try? JSONEncoder().encode(opdsSearchSupport), forKey: Self.opdsSearchSupportDefaultsKey)
            // The page has no field from now on, so nobody could see or change what was typed.
            if let source = liveSourceOnScreen, opdsSearchSupport[source.id]?.canSearch == false {
                librarySearchText = ""
            }
        }
    }
    /// The sources whose search was found gone from its address since the app began or the source was last edited, by
    /// source ID. That took the entry out of `opdsSearchSupport`. One that has come since counts for more.
    private(set) var sourcesWithGoneSearch: Set<String> = []
    /// The OpenSearch file that an entry of `opdsSearchSupport` was read from, by source ID. Stored too, because the
    /// first list of a source that is browsed live names the file again after a launch.
    @ObservationIgnored private var readSearchFiles: [String: URL] = [:] {
        didSet {
            guard readSearchFiles != oldValue else { return }
            userDefaults.set(try? JSONEncoder().encode(readSearchFiles), forKey: Self.readSearchFilesDefaultsKey)
        }
    }
    /// The version of OPDS that each source that is browsed live answers with, by source ID. That of any other is in its
    /// refresh record.
    private(set) var opdsVersions: [String: OPDSVersion] = [:] {
        didSet {
            userDefaults.set(try? JSONEncoder().encode(opdsVersions), forKey: Self.opdsVersionsDefaultsKey)
        }
    }
    /// What came of the last refresh of a source that the person asked for in its row, or of its last connection test, by
    /// source ID. A new read takes it out, because the row would show it as what came of that read, and so does the
    /// first list of a source that is browsed live, which has no other read. An edit or a deletion does too, because it
    /// is about the source from before.
    private(set) var sourceResults: [String: SourceResult] = [:]
    /// How many reads of each source have begun, and edits been made to it, by source ID. One of either makes a
    /// connection test that is under way old.
    @ObservationIgnored private var readsAndEdits: [String: Int] = [:]
    public private(set) var dataVersion: Int = 0
    public private(set) var cachedMediaKindsBySeriesID: [String: Set<MediaKind>] = [:]
    public private(set) var cachedStandaloneVolumesBySeriesID: [String: Volume] = [:]
    public private(set) var loadedLibraryMetadataVersion: Int?
    public private(set) var cachedDownloadMetadataByKey: [String: DownloadItemMetadata] = [:]
    public private(set) var cachedDownloadMetadataVersion: Int = 0
    private var libraryMembershipVersion = 0
    private var librarySearchSourceVersion = 0
    var librarySearchText = "" {
        didSet {
            if searchAllLibraries && librarySearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                searchAllLibraries = false
            }
        }
    }

    // Widen the results without changing the sidebar destination that clearing should restore.
    var searchAllLibraries = false {
        didSet {
            if oldValue, !searchAllLibraries { endSearchIfChosenPageHasNone() }
        }
    }
    /// Counts the times that another page of the app has led to a source in Library, which closes what is open there.
    var libraryShowings = 0
    var displayedLibraryScope: LibraryScope {
        searchAllLibraries ? .all : selectedLibraryScope
    }

    /// The ID of the library that a refresh of this source reads first: the one chosen in Library, also while a book or
    /// another tab is open. Nil for the order of the catalog.
    func libraryToReadFirst(ofSourceID sourceID: String) -> String? {
        guard case .opdsLibrary(sourceID: sourceID, libraryID: let libraryID) = displayedLibraryScope else { return nil }
        return libraryID
    }

    let librarySearch = LibrarySearch()
    var librarySearchRequest: LibrarySearch.Request {
        LibrarySearch.Request(
            query: librarySearchText,
            scope: displayedLibraryScope,
            dataVersion: dataVersion,
            membershipVersion: libraryMembershipVersion,
            sourceVersion: librarySearchSourceVersion
        )
    }
    public var lastErrorMessage: String? {
        didSet {
            // One that waited behind a sheet was not on the screen.
            guard oldValue != nil, lastErrorMessage == nil, !heldBackMessages.isEmpty || !heldBackFailures.isEmpty,
                  !isModalInTheWay else { return }
            // Closing the alert can clear this twice, so a message put here at once could be lost unseen.
            isAwaitingRootAlertDismiss = true
            scheduleRootAlertDismissCompletion()
        }
    }
    /// The last message that came with a heading of its own.
    private var headedMessage: (heading: String, message: String)?
    /// What became of the last import, for Sources to show. Goes away when it is no longer true.
    public private(set) var localImportReport: LocalImportReport?
    /// Every control that starts an import is disabled while one runs: there is room for one result only, and it
    /// would be taken for that of the files chosen last.
    public private(set) var isImportingLocalArchives = false
    public var activeReaderSession: ReaderSession? {
        didSet {
            // A cover that still has to go reloads Library as it goes.
            guard oldValue != nil, activeReaderSession == nil, !isAwaitingReaderDismiss else { return }
            // Not at once, because whoever closes the reader can reload Library right after this.
            Task { showSavedBatches() }
        }
    }
    /// The volume that the reader has moved on to from the one in `activeReaderSession`.
    @ObservationIgnored var volumeIDReachedInReader: String?
    /// Monotonic counter incremented on every reader-open request so slow async OPDS opens
    /// cannot replace or hijack a newer reader session.
    @ObservationIgnored private var readerOpenGeneration: UInt64 = 0
    /// Asked whenever a book is about to open. A book that is open stays open, and so does moving on inside the reader.
    public let readingLock: ReadingLock
    /// What the root presents over a book that may not open, or for Settings.
    var lockScreen: LockScreenRequest?
    /// A lock screen that waits until every child modal has gone, such as the edition picker in which the book was chosen.
    /// SwiftUI would hold it back itself, but not let go of it: a sheet whose item goes while it waits can still come up,
    /// and the picker's dismissal is then never told.
    private(set) var deferredLockScreen: LockScreenRequest?
    /// The book that waited behind the lock screen, from the unlock until nothing is in the way of its reader, and the
    /// `readerOpenGeneration` of the unlock. A link or another book that comes in between raises that, and wins.
    @ObservationIgnored private var unlockedBook: (request: ReadingRequest, generation: UInt64)?
    /// Whether the lock screen has appeared and has not gone yet. SwiftUI presents it only after `lockScreen` is set.
    @ObservationIgnored private(set) var isLockScreenUp = false
    /// Whether the system's sheet for a code is open over the lock screen. The screen stays under it, because the sheet can
    /// still have its confirmation to show when the unlock arrives. The system sets this to false when it dismisses the
    /// sheet.
    var isCodeSheetOverLockScreen = false {
        didSet {
            if !isCodeSheetOverLockScreen, isUnlockedUnderCodeSheet { closeLockScreen() }
        }
    }
    /// Whether the lock screen has only the sheet for a code to wait for. Not Now closes it all the same.
    @ObservationIgnored private var isUnlockedUnderCodeSheet = false
    public var progressSyncDebounceInterval: Duration
    public private(set) var sourceEditorDrafts: [SourceKind: SourceEditorDraft] = [:]
    public var pendingConnectRequest: PendingConnectRequest?
    public private(set) var deferredConnectRequest: PendingConnectRequest?
    public private(set) var modalDismissGeneration: UInt64 = 0
    /// Incremented on explicit refresh or cache-clear actions so failed covers retry their `.task(id:)`.
    public private(set) var coverRefreshToken: Int = 0
    public private(set) var activeChildModalIDs: Set<UUID> = []
    public private(set) var isAwaitingReaderDismiss: Bool = false
    public private(set) var isAwaitingConnectSheetDismiss: Bool = false
    public private(set) var isAwaitingRootAlertDismiss: Bool = false
    public var rootAlertDismissDelay: Duration = .milliseconds(350)
    @ObservationIgnored internal var directionDownloadLookupCount: Int = 0

    public func sourceEditorDraft(for kind: SourceKind) -> SourceEditorDraft {
        sourceEditorDrafts[kind] ?? .empty(for: kind)
    }

    public func hasSourceEditorDraft(for kind: SourceKind) -> Bool {
        sourceEditorDrafts[kind]?.hasContent(for: kind) ?? false
    }

    public func saveSourceEditorDraft(_ draft: SourceEditorDraft, for kind: SourceKind) {
        if draft.hasContent(for: kind) {
            sourceEditorDrafts[kind] = draft
        } else {
            sourceEditorDrafts.removeValue(forKey: kind)
        }
    }

    public func clearSourceEditorDraft(for kind: SourceKind) {
        sourceEditorDrafts.removeValue(forKey: kind)
    }

    // MARK: - Deep Link Routing

    /// Normalizes a server URL into a canonical comparison key for matching existing Taiyaku sources.
    public nonisolated static func normalizedServerURLKey(_ url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let scheme = components.scheme?.lowercased(),
              !scheme.isEmpty,
              let host = components.host?.lowercased(),
              !host.isEmpty
        else {
            return nil
        }

        let portSuffix: String
        if let port = components.port,
           !((scheme == "http" && port == 80) || (scheme == "https" && port == 443))
        {
            portSuffix = ":\(port)"
        } else {
            portSuffix = ""
        }

        var path = components.percentEncodedPath
        while path.hasSuffix("/") {
            path.removeLast()
        }

        let querySuffix: String
        if let query = components.percentEncodedQuery, !query.isEmpty {
            querySuffix = "?\(query)"
        } else {
            querySuffix = ""
        }

        return "\(scheme)://\(host)\(portSuffix)\(path)\(querySuffix)"
    }

    /// Finds the first configured `.taiyaku` source whose `baseURL` matches `serverURL` after normalization.
    public func matchingTaiyakuSource(for serverURL: URL) -> Source? {
        guard let targetKey = Self.normalizedServerURLKey(serverURL) else {
            return nil
        }
        return sources.first { source in
            guard source.kind == .taiyaku, let baseURL = source.baseURL else {
                return false
            }
            return Self.normalizedServerURLKey(baseURL) == targetKey
        }
    }

    /// Whether `RootNavigationView` can safely present the root error alert without colliding
    /// with active or dismissing covers, connect sheets, root alerts, or child modal sheets.
    public var canPresentRootAlert: Bool {
        lastErrorMessage != nil && !isModalInTheWay
    }

    /// Whether a cover, sheet or alert is open, about to open or not gone yet.
    private var isModalInTheWay: Bool {
        activeReaderSession != nil
            || lockScreen != nil
            || pendingConnectRequest != nil
            || deferredConnectRequest != nil
            || isAwaitingReaderDismiss
            || isAwaitingConnectSheetDismiss
            || isAwaitingRootAlertDismiss
            || !activeChildModalIDs.isEmpty
    }

    /// The heading of the root alert. Any message set without one gets the general heading.
    public var rootAlertTitle: String {
        guard let headedMessage, lastErrorMessage == nil || lastErrorMessage == headedMessage.message else {
            return "Something Went Wrong"
        }
        return headedMessage.heading
    }

    /// Shows `message` in the root alert once nothing is in its way, such as an alert that is up.
    func tell(_ message: String) {
        heldBackMessages.append(message)
        tellHeldBackFailures()
    }

    public func presentRootAlert(title: String, message: String) {
        headedMessage = (title, message)
        lastErrorMessage = message
    }

    public func dismissLocalImportReport() {
        localImportReport = nil
    }

    /// Registers an active child modal sheet so root deep-link sheets and alerts wait until it dismisses.
    public func registerChildModal(_ id: UUID) {
        activeChildModalIDs.insert(id)
    }

    /// Unregisters a child modal sheet after dismissal and promotes any deferred connect request or lock screen.
    public func unregisterChildModal(_ id: UUID) {
        activeChildModalIDs.remove(id)
        presentDeferredConnectRequestIfNeeded()
        presentDeferredLockScreenIfNeeded()
        tellHeldBackFailures()
    }

    func registerChildModal(into slot: inout UUID?) {
        guard slot == nil else { return }
        let id = UUID()
        slot = id
        registerChildModal(id)
    }

    func unregisterChildModal(from slot: inout UUID?) {
        guard let id = slot else { return }
        slot = nil
        unregisterChildModal(id)
    }

    /// Arms reader dismissal tracking when `RootNavigationView` presents `activeReaderSession`.
    public func didPresentReaderSession() {
        isAwaitingReaderDismiss = true
    }

    /// Marks the full-screen reader cover dismissal complete and promotes any deferred connect request.
    public func didDismissReaderSession() {
        isAwaitingReaderDismiss = false
        presentDeferredConnectRequestIfNeeded()
        tellHeldBackFailures()
        showSavedBatches()
    }

    /// Arms connect sheet dismissal tracking when `RootNavigationView` presents `pendingConnectRequest`.
    public func didPresentConnectSheet() {
        isAwaitingConnectSheetDismiss = true
    }

    /// Marks the root connect sheet dismissal complete and promotes any deferred connect request.
    public func didDismissConnectSheet() {
        isAwaitingConnectSheetDismiss = false
        presentDeferredConnectRequestIfNeeded()
        tellHeldBackFailures()
    }

    /// Shows the lock screen that waited for the child modals, or opens its book if the unlock came first.
    private func presentDeferredLockScreenIfNeeded() {
        guard activeChildModalIDs.isEmpty else { return }
        if let deferred = deferredLockScreen {
            deferredLockScreen = nil
            lockScreen = deferred
        } else if unlockedBook != nil, !isLockScreenUp {
            didDismissLockScreen()
        }
    }

    /// Shows the lock screen without a book, for Settings. A copy that sells nothing has nothing to show there.
    func showLockScreen() {
        guard readingLock.access != .notForSale else { return }
        presentLockScreen(for: nil)
    }

    /// Shows the lock screen in place of the book, if reading is locked. Returns whether it did.
    private func holdBack(_ book: ReadingRequest) -> Bool {
        guard !readingLock.access.mayRead else { return false }
        presentLockScreen(for: book)
        return true
    }

    private func presentLockScreen(for book: ReadingRequest?) {
        // A slower opening that is under way would put its reader over the screen.
        readerOpenGeneration &+= 1
        readingLock.clearMessage()
        if lockScreen != nil {
            lockScreen?.book = book
        } else if activeChildModalIDs.isEmpty {
            lockScreen = LockScreenRequest(book: book)
        } else {
            deferredLockScreen = LockScreenRequest(book: book)
        }
    }

    /// Notes that the lock screen really appeared, so that the book behind it waits for its dismissal.
    func didPresentLockScreen() {
        // SwiftUI can bring up a screen that was taken away meanwhile, and need not tell of its dismissal.
        guard lockScreen != nil else { return }
        isLockScreenUp = true
    }

    /// Closes the lock screen once reading is allowed and no sheet for a code is over it. Nothing else lets the book behind
    /// it open: the screen also goes by Not Now, a swipe or a link.
    func readingLockDidChange() {
        guard readingLock.access.mayRead, let screen = lockScreen ?? deferredLockScreen else { return }
        unlockedBook = screen.book.map { ($0, readerOpenGeneration) }
        if isCodeSheetOverLockScreen, lockScreen != nil {
            isUnlockedUnderCodeSheet = true
        } else {
            closeLockScreen()
        }
    }

    private func closeLockScreen() {
        isUnlockedUnderCodeSheet = false
        lockScreen = nil
        if deferredLockScreen != nil {
            // The book needs the child modals gone as much as the screen did.
            deferredLockScreen = nil
        } else if !isLockScreenUp {
            // A screen that has not appeared never will, and no dismissal follows.
            didDismissLockScreen()
        }
    }

    /// Opens the book that waited, now that the lock screen has gone. UIKit drops a cover that is presented over a sheet
    /// on its way out. `unregisterChildModal` does what else follows a dismissal.
    ///
    /// Returns the task that opens a publication, for which tests wait.
    @discardableResult
    func didDismissLockScreen() -> Task<Void, Never>? {
        isLockScreenUp = false
        // In this order, because the end of the sheet would otherwise close the screen once more.
        isUnlockedUnderCodeSheet = false
        isCodeSheetOverLockScreen = false
        readingLock.clearMessage()
        guard let (book, generation) = unlockedBook else { return nil }
        unlockedBook = nil
        guard generation == readerOpenGeneration else { return nil }
        switch book {
        case .volume(let volume, let editionKey, let page):
            openReader(volume: volume, editionKey: editionKey, page: page)
            return nil
        case .download(let record, let catalogVolume):
            openDownloadedRecord(record, catalogVolume: catalogVolume)
            return nil
        case .publication(let publication, let source, let list):
            return Task {
                // A link or another book can come before the task begins.
                guard generation == readerOpenGeneration else { return }
                do {
                    try await openOPDSPublication(publication, source: source, from: list)
                } catch {
                    // The opening itself raises the number once. Any more is a link, another book or another lock
                    // screen, and whoever went on to that no longer waits for this book.
                    guard readerOpenGeneration == generation &+ 1, !Self.isCancellationError(error) else { return }
                    tell(error.localizedDescription)
                }
            }
        }
    }

    /// Marks root error alert dismissal complete and promotes any deferred connect request.
    public func didDismissRootAlert() {
        rootAlertDismissTask?.cancel()
        rootAlertDismissTask = nil
        isAwaitingRootAlertDismiss = false
        presentDeferredConnectRequestIfNeeded()
        tellHeldBackFailures()
    }

    private func scheduleRootAlertDismissCompletion() {
        rootAlertDismissTask?.cancel()
        let delay = rootAlertDismissDelay
        rootAlertDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.didDismissRootAlert()
        }
    }

    /// Routes an incoming `taiyaku://` deep link into a pending or deferred connect confirmation request.
    @discardableResult
    public func handleIncomingURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "taiyaku" else {
            return false
        }
        readerOpenGeneration &+= 1
        // At once and not only by `modalDismissGeneration`, so that an unlock before the view follows opens nothing.
        lockScreen = nil
        deferredLockScreen = nil

        let payload: TaiyakuConnectPayload
        let serverURL: URL
        do {
            let parsed = try TaiyakuConnectPayload.parse(url.absoluteString)
            guard let parsedServerURL = parsed.serverURL else {
                throw TaiyakuConnectPayloadError.invalidServerURL
            }
            payload = parsed
            serverURL = parsedServerURL
        } catch {
            deferredConnectRequest = nil
            if activeReaderSession != nil {
                isAwaitingReaderDismiss = true
                activeReaderSession = nil
            }
            if pendingConnectRequest != nil {
                isAwaitingConnectSheetDismiss = true
                pendingConnectRequest = nil
            }
            if !activeChildModalIDs.isEmpty {
                modalDismissGeneration &+= 1
            }
            lastErrorMessage = error.localizedDescription
            return true
        }

        let wasShowingRootAlert = canPresentRootAlert
        lastErrorMessage = nil
        if wasShowingRootAlert {
            isAwaitingRootAlertDismiss = true
            scheduleRootAlertDismissCompletion()
        }

        let existingSource = matchingTaiyakuSource(for: serverURL)
        let draft: SourceEditorDraft
        if let existingSource {
            draft = SourceEditorDraft(
                name: existingSource.name,
                urlText: existingSource.baseURL?.absoluteString ?? serverURL.absoluteString,
                authMode: .apiKey,
                apiKey: payload.apiKey
            )
        } else {
            draft = SourceEditorDraft.empty(for: .taiyaku).applyingConnectPayload(payload)
        }

        let request = PendingConnectRequest(
            payload: payload,
            existingSource: existingSource,
            draft: draft
        )

        let isConnectSheetDismissing = isAwaitingConnectSheetDismiss && pendingConnectRequest == nil

        if activeChildModalIDs.isEmpty {
            selectedTab = .sources
        }
        if activeReaderSession != nil
            || isAwaitingReaderDismiss
            || isConnectSheetDismissing
            || isAwaitingRootAlertDismiss
            || !activeChildModalIDs.isEmpty
            || deferredConnectRequest != nil
        {
            deferredConnectRequest = request
            if activeReaderSession != nil {
                isAwaitingReaderDismiss = true
                activeReaderSession = nil
            }
            if !activeChildModalIDs.isEmpty {
                modalDismissGeneration &+= 1
            }
        } else {
            deferredConnectRequest = nil
            pendingConnectRequest = request
        }
        return true
    }

    /// Promotes any deferred connect request once all active or dismissing modals have cleared.
    public func presentDeferredConnectRequestIfNeeded() {
        guard activeReaderSession == nil,
              !isAwaitingReaderDismiss,
              !isAwaitingConnectSheetDismiss,
              !isAwaitingRootAlertDismiss,
              activeChildModalIDs.isEmpty,
              pendingConnectRequest == nil,
              let deferred = deferredConnectRequest
        else {
            return
        }
        selectedTab = .sources
        readerOpenGeneration &+= 1
        deferredConnectRequest = nil
        pendingConnectRequest = deferred
    }

    @ObservationIgnored private var rootAlertDismissTask: Task<Void, Never>?
    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored let customURLSession: URLSession?
    /// Tests of a server that fails on purpose set this, so that they wait through no pause.
    @ObservationIgnored internal var opdsCrawlPatience: OPDSCrawlPatience = .standard
    /// The clock by which the answers of servers are noted that say that a book is gone. Tests set this.
    @ObservationIgnored internal var clockOfGoneBooks: @Sendable () -> Date = { Date() }
    private enum ProgressSyncOutcome: Sendable {
        case done(adoptedServerPosition: Bool)
        case unreachable
    }

    @ObservationIgnored private var progressSyncTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var progressSyncGeneration: [String: UInt64] = [:]
    @ObservationIgnored private var pendingRowSends: [String: Task<ProgressSyncOutcome, Never>] = [:]
    @ObservationIgnored private var progressHolds: [String: ProgressHold] = [:]
    @ObservationIgnored private var turnBaselines: [String: TurnBaseline] = [:]
    @ObservationIgnored private var sentPositions: [String: SentPositions] = [:]
    /// Sources known to run a server that omits `save` ids on positions, keeping timestamp/sent-list fallback.
    @ObservationIgnored private var oldServerSources: Set<String> = []
    /// Sources confirmed to return `save` ids on positions (or `409`), so pre-PUT `GET` checks can be skipped.
    @ObservationIgnored private var checkedSaveSources: Set<String> = []
    /// Sources that returned `404` on `POST /api/library/marks`, keeping legacy `PUT /api/works/{slug}/progress`.
    @ObservationIgnored private var legacyMarksSources: Set<String> = []
    @ObservationIgnored private var libraryMarkTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var libraryMarkGeneration: [String: UInt64] = [:]
    @ObservationIgnored private var libraryMarkSourceByVolume: [String: String] = [:]

    private enum LibraryMarkSendOutcome: Sendable {
        /// The server took the mark.
        case applied
        /// The server did not take the mark, but may take the next one: this one was refused, goes out as a position, or
        /// gave way to a newer tap or an edit of the source.
        case notApplied
        /// No answer came. The marks after this one would get none either, and all of them wait for the next flush.
        case unreachable
    }

    private struct InFlightLibraryMarkSend {
        let id: UUID
        let task: Task<Void, Never>
    }

    @ObservationIgnored private var inFlightLibraryMarkSends: [String: InFlightLibraryMarkSend] = [:]

    private struct ActiveReaderRegistration {
        let owner: UUID
        weak var session: ReaderProgressSession?
    }

    @ObservationIgnored private var activeReaderSessions: [String: ActiveReaderRegistration] = [:]
    /// The latest time seen on a position in each edition, whether the server's or one given to a turn here.
    @ObservationIgnored private var latestPositionTimes: [String: Date] = [:]
    /// How many positions and marks the server has confirmed taking for each volume, by its answer or by having the
    /// position when it is read again.
    @ObservationIgnored private var confirmedSends: [String: Int] = [:]
    /// The last mark that the server has taken for each volume, with what it brought `confirmedSends` to.
    @ObservationIgnored private var confirmedMarks: [String: (send: Int, action: LibraryMarkAction)] = [:]
    /// Keys of the editions whose stored row is a server position nobody has been shown: no reader has
    /// opened at it or answered an offer of it. Such a row looks no newer than what the server holds, so
    /// without the key a turn in that edition would go out over it.
    ///
    /// Saved, because iOS can end the app before the edition is opened. A key goes when its position is
    /// shown, when the server holds a later one from this device, and when its source is deleted, so there
    /// are never more keys than rows.
    @ObservationIgnored private var unshownPositions: Set<String> {
        didSet {
            // Every turn marks its edition as shown.
            guard unshownPositions != oldValue else { return }
            userDefaults.set(Array(unshownPositions), forKey: Self.unshownPositionsDefaultsKey)
        }
    }
    private struct CachedSourceAuth {
        let credentials: SourceCredentials?
        let authorizationHeader: String?
    }

    private struct EndingRefresh {
        let task: Task<Void, any Error>
        /// When the person asked. The end can come much later, because iOS can suspend the app before it.
        let cancelledAt: Date
    }

    private struct ActivePendingSync {
        let revision: Int?
        /// The `departuresInFront` of the gate when a pass that sends progress began. A flush of marks has none.
        var departures: Int?
        let task: Task<Void, Never>
    }

    @ObservationIgnored private var workDetailCache: [String: TaiyakuWorkDetail] = [:]
    @ObservationIgnored private var bookProgressRevisions: [String: [String: String]] = [:]
    @ObservationIgnored private var credentialsCache: [String: CachedSourceAuth] = [:]
    @ObservationIgnored private var activePendingProgressSyncTasks: [String: ActivePendingSync] = [:]
    @ObservationIgnored private var activePendingMarkFlushTasks: [String: ActivePendingSync] = [:]
    /// The requests for a volume to go on with, after the reader closes, a mark or a refresh.
    @ObservationIgnored private var nextVolumeTasks: [UUID: Task<Void, Never>] = [:]
    /// Those of `nextVolumeTasks` that a refresh began, by source ID: one for each source at most, so that an older one
    /// does not ask beside the next.
    @ObservationIgnored private var nextVolumeRounds: [String: UUID] = [:]
    /// The lists that are read on after one of their books was opened or queued. Each stays until its task has ended.
    @ObservationIgnored var seriesListReadings: [UUID: SeriesListReading] = [:]
    @ObservationIgnored private(set) var activeForegroundActivation: ActiveRefresh?
    @ObservationIgnored internal var localBookPreparationGracePeriod: Duration = LocalBookOpeningRace.defaultGracePeriod
    /// The last edit of each source that is not saved yet, by source ID.
    @ObservationIgnored private var sourceEdits: [String: Task<Source, any Error>] = [:]
    @ObservationIgnored private var activeRefreshCount: Int = 0
    @ObservationIgnored private var activeRefreshAll: ActiveRefresh?
    @ObservationIgnored private var shouldReportActiveRefreshAllErrors: Bool = false
    @ObservationIgnored private var activeOPDSRefreshes: [String: Task<Void, any Error>] = [:] {
        didSet {
            updateScreenAwake()
            updateBackgroundRefresh()
        }
    }
    /// The refreshes that a person cancelled and that have not ended yet, by source ID. A read that follows waits for
    /// them, because an older one can still write. The screens observe this through `canCancelRefresh`.
    private var endingOPDSRefreshes: [String: EndingRefresh] = [:]
    /// How often a person cancelled the refresh of each OPDS source, by source ID.
    @ObservationIgnored private var cancelsOfSources: [String: Int] = [:]
    /// The sources that the refresh of all under way does not read any more, because a person cancelled them. Whoever
    /// asks for all sources after the cancel has these read beside it, so nothing asked for before a cancel outlives
    /// it.
    @ObservationIgnored private var leftOutOfRefreshAll: Set<String> = []
    /// The sources of which the refresh of all under way has read no more than a rotation does. Whoever asks for all
    /// sources has these read beside it. A source is among them until that read has ended well, so that everyone who asks
    /// meanwhile waits for it.
    @ObservationIgnored private var rotatedInRefreshAll: Set<String> = []
    /// The sources that the refresh of all under way has not come to yet. It can pass over them, and come back to them once
    /// a person asks.
    @ObservationIgnored private var leftInRefreshAll: Set<String> = []
    /// The sources that a person is about to have read beside it.
    @ObservationIgnored private var leftBesideRefreshAll: Set<String> = []
    /// The refreshes of Taiyaku sources that are part of a refresh of several sources, by source ID. The refresh of one
    /// source alone is not among them.
    @ObservationIgnored private var activeTaiyakuRefreshes: [String: ActiveTaiyakuRefresh] = [:]
    @ObservationIgnored private var activePull: ActivePull?
    /// The OPDS sources whose refresh a person is waiting for. The screens observe this through `isReadingEverything`.
    private(set) var opdsRefreshesAskedFor: Set<String> = [] {
        didSet {
            updateScreenAwake()
            updateBackgroundRefresh()
            // Looked up first, so that Info does not hear of a change where there is none.
            if !fullReadsDueByRequest.isSubset(of: opdsRefreshesAskedFor) {
                fullReadsDueByRequest.formIntersection(opdsRefreshesAskedFor)
            }
        }
    }
    /// Those of `opdsRefreshesAskedFor` that have a full read due only because a person asked for everything. Info says
    /// nothing of that, because it tells nothing of the server. Not stored: a request that is cut off leaves a full read
    /// that really is due.
    private(set) var fullReadsDueByRequest: Set<String> = []
    /// The reads of OPDS sources that are under way, by source ID. Observed as `opdsRefreshesAskedFor` is.
    private(set) var opdsReadsUnderWay: [String: OPDSReadUnderWay] = [:]
    /// The batches of the first reads that are under way, by source ID.
    @ObservationIgnored private(set) var firstReadBatches: [String: FirstReadBatches] = [:]
    /// Whether Library is scrolled away from its top, so that series put in above would move what the person looks at.
    @ObservationIgnored var isLibraryScrolledDown = false
    /// How the batches of a first read wait. Tests set this, so that they need no real time.
    @ObservationIgnored internal var firstReadBatchSleep: @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
    }
    /// The OPDS sources whose catalog was read, but whose save failed after it began while the gate was closed, or the
    /// gate closed during it.
    @ObservationIgnored private var interruptedOPDSRefreshes: Set<String> = []
    /// The OPDS sources whose notice is new since VoiceOver last said it, or was asked for again.
    @ObservationIgnored private var unsaidNotices: Set<String> = []
    /// The sources whose first read has not been saved yet, by ID.
    ///
    /// Saved, because iOS can end the app before the read is done. Observed, because Info goes by it, and it changes
    /// after the record of the refresh.
    private(set) var unfinishedFirstReads: Set<String> {
        didSet {
            guard unfinishedFirstReads != oldValue else { return }
            userDefaults.set(Array(unfinishedFirstReads), forKey: Self.unfinishedFirstReadsDefaultsKey)
        }
    }
    /// Why reads of Taiyaku sources failed that a person asked for, by source ID, until it is told. Each waits until
    /// nothing is in the way of the alert, and in an absence until the return has read the source or left it out. A read
    /// that is saved drops it.
    @ObservationIgnored private var heldBackFailures: [String: String] = [:]
    /// What `tell` still has to show.
    @ObservationIgnored private var heldBackMessages: [String] = []
    /// How often there was news of each source that makes the loss of an earlier read not worth telling: a read was
    /// saved, a read failed for another reason, a failure was told, or the source was edited or deleted. By ID, and never
    /// reset, because a read under way compares it with the number from its start.
    @ObservationIgnored private var newsOfSources: [String: Int] = [:]
    /// How often a read of each source was saved, or the source was edited or deleted. By ID, and never reset. A read that
    /// began before the last of these can fail for a reason that is no longer true. Apart from `newsOfSources`, because a
    /// failure that was told does not make another one untrue.
    @ObservationIgnored private var changesOfSources: [String: Int] = [:]
    /// The failure last told of each source, by ID, with the number in `newsOfSources` that it got.
    @ObservationIgnored private var lastToldFailures: [String: (message: String, news: Int)] = [:]
    /// How often the app had left when a return last chose which sources it reads. The gate has another number while the
    /// app is away, and from then until the next return has chosen.
    @ObservationIgnored private var departuresAnswered = 0
    /// The reads that are under way, by source ID. There is one number for each: how often the app had left when it
    /// began, or nil if the app was away then.
    ///
    /// A source can have several, because OPDS callers that share a crawl each count, a Taiyaku source can be read
    /// again before an earlier read has ended, and a save counts beside the read it starts. An edit drops those from
    /// before it.
    @ObservationIgnored private var activeReads: [String: [Int?]] = [:] {
        didSet {
            for sourceID in progressOfReads.keys where activeReads[sourceID] == nil {
                progressOfReads[sourceID] = nil
            }
        }
    }
    /// How far the read of each source in `activeReads` is, by source ID. The screens observe this, so it changes only
    /// when a source enters or leaves, not with each read.
    private var progressOfReads: [String: SourceReadProgress] = [:]
    /// Counts the edits of each source. A new password leaves the stored source as it was.
    @ObservationIgnored private let sourceRevisions = OSAllocatedUnfairLock<[String: Int]>(initialState: [:])
    /// Bumped when a source is deleted or changes URL, kind, or credentials so in-flight responses drop.
    @ObservationIgnored private var sourceSessionEpoch: [String: UInt64] = [:]
    @ObservationIgnored private let taiyakuCatalogWriteOrder = OSAllocatedUnfairLock<
        (nextTicket: UInt64, latestCommitted: [String: UInt64])
    >(initialState: (0, [:]))
    private struct ScopedSeriesCacheKey: Hashable {
        let scope: LibraryScope
        let sortOrder: LibrarySortOrder
        let statusFilter: LibraryStatusFilter
    }

    private struct ScopedContinueReadingCacheKey: Hashable {
        let scope: LibraryScope
        let statusFilter: LibraryStatusFilter
    }

    @ObservationIgnored private var scopedSeriesCache: (dataVersion: Int, entries: [ScopedSeriesCacheKey: [Series]]) = (-1, [:])
    @ObservationIgnored private var scopedContinueReadingCache: (dataVersion: Int, entries: [ScopedContinueReadingCacheKey: [Volume]]) = (-1, [:])
    @ObservationIgnored private var activeLibraryMetadataTask: (dataVersion: Int, task: Task<Void, Never>)?
    @ObservationIgnored private var loadedDownloadMetadataKey: (dataVersion: Int, volumeIDs: [String])?
    @ObservationIgnored private var downloadMetadataLoadToken: UInt64 = 0
    @ObservationIgnored let foregroundGate = ForegroundGate()
    @ObservationIgnored let backgroundRefresh = BackgroundRefresh()
    /// Not told by the gate, which a background task keeps open during an absence.
    @ObservationIgnored private var isInFront = true {
        // The gate can stay as it is.
        didSet { updateScreenAwake() }
    }
    /// When the app last left with a background task running, which the gate does not count as a departure.
    @ObservationIgnored private var lastLeaveWithTask: Date?
    /// How long the spinner of a pull in the Library stays open for a refresh that goes on. Tests set this, so that
    /// how fast the Mac is does not decide which end comes first.
    @ObservationIgnored internal var longestPull: Duration = .seconds(1)
    @ObservationIgnored internal var screenAwake = ScreenAwake()
    @ObservationIgnored private var inFlightEPUBCacheTasks: [String: InFlightEPUBCacheDownload] = [:]
    /// Makes the paths that earlier versions stored relative to the app's directories.
    @ObservationIgnored private(set) var storedPathRewrite: Task<Void, Never>?

    public init(
        database: DatabaseManager,
        downloadManager: DownloadManager? = nil,
        credentials: any CredentialProvider = InMemoryCredentialProvider(),
        coverCache: CoverImageCache = .shared,
        localStorageDirectory: URL? = nil,
        epubCacheDirectory: URL? = nil,
        epubCacheLimitBytes: Int64 = AppEnvironment.defaultEPUBCacheLimitBytes,
        userDefaults: UserDefaults,
        urlSession: URLSession? = nil,
        progressSyncDebounceInterval: Duration = .milliseconds(450),
        readingLock: ReadingLock = .open
    ) {
        self.database = database
        self.readingLock = readingLock
        let localDirectory = localStorageDirectory ?? Self.defaultLocalStorageDirectory()
        let resolvedDownloadsDirectory = downloadManager?.downloadsDirectory ?? DownloadManager.defaultDownloadsDirectory()
        let resolvedEPUBCacheDirectory = epubCacheDirectory ?? Self.defaultEPUBCacheDirectory()
        let files = AppFileDirectories(
            downloads: resolvedDownloadsDirectory,
            localLibrary: localDirectory
        )
        let catStore = CatalogStore(database: database, files: files)
        self.catalogStore = catStore
        self.progressStore = ProgressStore(database: database)
        self.readerLayoutStore = ReaderLayoutStore(database: database)
        self.pageMeasurer = PageMeasurer(cache: PageMatchCache(store: PageMatchStore(database: database)))
        let dirStore = DirectionStore(database: database)
        self.directionStore = dirStore
        let loadedPreferences = Self.loadPreferences(from: userDefaults)
        let coordinator = DirectionCoordinator(
            store: dirStore,
            userDefaults: userDefaults,
            urlSession: urlSession,
            deviceDefault: { loadedPreferences.readingDirection }
        )
        self.directionCoordinator = coordinator
        let dlStore = DownloadStore(database: database, files: files)
        self.downloadStore = dlStore
        let dlManager = downloadManager ?? DownloadManager(
            downloadStore: dlStore,
            authHeaderProvider: { sourceID in
                guard let sources = try? catStore.fetchSources(),
                      let source = sources.first(where: { $0.id == sourceID }),
                      source.kind != .local
                else {
                    return nil
                }
                let header = source.authRef.flatMap {
                    try? credentials.credentials(for: $0)?.authorizationHeaderValue
                }
                return SourceAuthorization(
                    headerValue: header,
                    sourceURL: source.baseURL,
                    keepsCookies: true
                )
            }
        )
        self.downloadManager = dlManager
        // Derive both book cache tiers from configured roots so custom test directories stay isolated.
        let pinnedBookRoot = resolvedDownloadsDirectory.appendingPathComponent("BookPinned", isDirectory: true)
        let streamedBookRoot = resolvedEPUBCacheDirectory
            .deletingLastPathComponent()
            .appendingPathComponent("BookCache", isDirectory: true)
        self.bookCacheStore = BookCacheStore(
            database: database,
            pinnedRootDirectory: pinnedBookRoot,
            streamedRootDirectory: streamedBookRoot
        )
        self.credentials = credentials
        self.coverCache = coverCache
        self.localStorageDirectory = localDirectory
        self.epubCacheDirectory = resolvedEPUBCacheDirectory
        self.epubCacheLimitBytes = max(0, epubCacheLimitBytes)
        self.userDefaults = userDefaults
        self.libraryGroupCollapse = LibraryGroupCollapse(userDefaults: userDefaults)
        self.unshownPositions = Set(userDefaults.stringArray(forKey: Self.unshownPositionsDefaultsKey) ?? [])
        self.unfinishedFirstReads = Set(userDefaults.stringArray(forKey: Self.unfinishedFirstReadsDefaultsKey) ?? [])
        self.customURLSession = urlSession
        self.progressSyncDebounceInterval = progressSyncDebounceInterval

        self.preferences = loadedPreferences
        self.librarySortOrder = userDefaults.string(forKey: Self.librarySortOrderDefaultsKey)
            .flatMap(LibrarySortOrder.init(rawValue:)) ?? .default
        self.coverCache.updateLimit(megabytes: loadedPreferences.imageCacheLimitMB)
        if let data = userDefaults.data(forKey: Self.opdsRefreshDefaultsKey),
           let records = try? JSONDecoder().decode([String: OPDSRefreshRecord].self, from: data)
        {
            self.opdsRefreshRecords = records
        }
        if let data = userDefaults.data(forKey: Self.opdsSearchSupportDefaultsKey),
           let support = try? JSONDecoder().decode([String: OPDSSearchSupport].self, from: data)
        {
            self.opdsSearchSupport = support
        }
        if let data = userDefaults.data(forKey: Self.readSearchFilesDefaultsKey),
           let files = try? JSONDecoder().decode([String: URL].self, from: data)
        {
            self.readSearchFiles = files
        }
        if let data = userDefaults.data(forKey: Self.opdsVersionsDefaultsKey),
           let versions = try? JSONDecoder().decode([String: OPDSVersion].self, from: data)
        {
            self.opdsVersions = versions
        }
        if let dates = userDefaults.dictionary(forKey: Self.taiyakuSyncDatesDefaultsKey) {
            self.taiyakuSyncDates = dates.compactMapValues { $0 as? Date }
        }

        if readingLock !== ReadingLock.open {
            readingLock.didChange = { [weak self] in self?.readingLockDidChange() }
        }
        foregroundGate.didChange = { [weak self] in self?.updateScreenAwake() }
        backgroundRefresh.didChange = { [weak self] in
            guard let self, !isInFront else { return }
            if backgroundRefresh.isRunning {
                foregroundGate.open()
            } else {
                foregroundGate.close()
            }
        }

        coordinator.configureProviders(
            deviceDefault: { [weak self] in
                self?.preferences.readingDirection ?? .rtl
            },
            credentialsProvider: { [weak self] source in
                self?.credentials(for: source)
            },
            sourceLookup: { [weak self] sourceID in
                self?.source(id: sourceID)
            },
            accountVerified: { [weak self] sourceID, userID in
                self?.libraryGroupCollapse.keepChoices(sourceID: sourceID, userID: userID)
            }
        )
        dlManager.setPostVerificationHook { [weak self] record, mediaKind in
            guard let self else { return .completed }
            return await self.pinTaiyakuBookForDownload(record: record, mediaKind: mediaKind)
        }

        // Nothing is open in the reader yet. What fails here is tried again at the next start.
        for source in (try? catStore.fetchSources()) ?? [] where source.browsesLive {
            _ = try? catStore.removeUnusedSeries(sourceID: source.id, openVolumeIDs: [])
        }
        reloadFromStore()
        // Reading resolves both forms, so nothing has to wait for this.
        storedPathRewrite = Task.detached(priority: .utility) {
            try? catStore.storeRelativePaths()
            try? dlStore.storeRelativePaths()
        }
    }

    public static func defaultLocalStorageDirectory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("LocalLibrary", isDirectory: true)
    }

    public static func defaultEPUBCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("EPUBCache", isDirectory: true)
    }

    public func makeOPDSAdapter(sessions: AuthenticatedSessionPool = .shared) -> OPDSAdapter {
        OPDSAdapter(session: customURLSession, sessions: sessions, patience: opdsCrawlPatience)
    }

    /// Number of downloads currently queued or actively transferring.
    public var activeDownloadCount: Int {
        downloadManager.activeQueueRecords.reduce(0) { count, record in
            switch record.state {
            case .queued, .downloading:
                return count + 1
            default:
                return count
            }
        }
    }

    // MARK: - Store Reload & Lookup

    public func reloadFromStore() {
        reloadFromStore(preservingLibraryMembership: false)
    }

    func reloadFromStore(preservingLibraryMembership: Bool) {
        let start = ContinuousClock.now
        credentialsCache.removeAll(keepingCapacity: true)
        if !preservingLibraryMembership {
            libraryMembershipVersion &+= 1
        }
        dataVersion &+= 1
        if localImportReport?.isCurrent == false {
            localImportReport = nil
        }
        do {
            let updatedSources = try catalogStore.fetchSources()
            if sources != updatedSources {
                librarySearchSourceVersion &+= 1
            }
            sources = updatedSources
            taiyakuLibraries = try catalogStore.fetchTaiyakuLibraries()
            taiyakuLibraryGroups = try catalogStore.fetchTaiyakuLibraryGroups()
            let updatedOPDSLibraries = try catalogStore.fetchOPDSLibraries()
            opdsLibraries = updatedOPDSLibraries
            opdsLibrariesBySourceID = Dictionary(grouping: updatedOPDSLibraries, by: \.sourceID)
            series = try catalogStore.fetchSeries(sourceID: nil, includeEPUBOnly: true)
            continueReading = try catalogStore.fetchContinueReading(limit: 20, includeEPUB: true)
            scopedSeriesCache = (
                dataVersion,
                [ScopedSeriesCacheKey(scope: .all, sortOrder: .default, statusFilter: .all): series]
            )
            scopedContinueReadingCache = (
                dataVersion,
                [ScopedContinueReadingCacheKey(scope: .all, statusFilter: .all): continueReading]
            )
            reconcileSelectedLibraryScope()
            directionCoordinator.reloadCache()
            let duration = ContinuousClock.now - start
            for batches in firstReadBatches.values { batches.libraryDidReload(in: duration) }
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    /// Reloads Library once for all that the batches of first reads have saved, and returns how long that took. Returns
    /// nil when the reload fails. Does nothing and returns nil while a book is open or Library is scrolled down, or when
    /// Library shows all of it.
    @discardableResult
    func showSavedBatches() -> Duration? {
        guard activeReaderSession == nil, !isLibraryScrolledDown,
              firstReadBatches.values.contains(where: \.hasUnshownSeries) else { return nil }
        let duration = ContinuousClock().measure { reloadFromStore(preservingLibraryMembership: true) }
        // They are told of a reload only when it could read the store.
        return firstReadBatches.values.contains(where: \.hasUnshownSeries) ? nil : duration
    }

    private func reconcileSelectedLibraryScope() {
        switch selectedLibraryScope {
        case .all:
            break
        case .source(let sourceID):
            if !sources.contains(where: { $0.id == sourceID }) {
                librarySearchText = ""
                selectedLibraryScope = .all
            } else if sidebarLayout.mergesSingleTaiyakuSectionIntoRoot {
                // The only server's page is All Libraries, and has neither a row nor a chip of its own.
                selectedLibraryScope = .all
            }
        case .taiyakuLibrary(let sourceID, let libraryID):
            let hasSource = sources.contains { $0.id == sourceID }
            let hasLibrary = taiyakuLibraries.contains { $0.id == libraryID && $0.sourceID == sourceID }
            if !hasSource || !hasLibrary {
                librarySearchText = ""
                selectedLibraryScope = .all
            }
        case .taiyakuGroup(let sourceID, let groupID):
            if usableTaiyakuGroup(id: groupID, sourceID: sourceID) == nil {
                librarySearchText = ""
                selectedLibraryScope = .all
            }
        case .opdsLibrary(let sourceID, let libraryID):
            let hasSource = sources.contains { $0.id == sourceID }
            if !hasSource {
                librarySearchText = ""
                selectedLibraryScope = .all
            } else if !opdsLibraries.contains(where: { $0.id == libraryID && $0.sourceID == sourceID }) {
                librarySearchText = ""
                selectedLibraryScope = .source(sourceID: sourceID)
            }
        }
    }

    public func source(id: String) -> Source? {
        sources.first { $0.id == id }
    }

    /// How a comic archive on this device lists its pages. An archive whose source is not
    /// configured has no server to agree with, so it keeps every page the device can draw.
    func pageListing(forSourceID sourceID: String) -> ArchivePageListing {
        source(id: sourceID)?.kind == .taiyaku ? .server : .device
    }

    func gridSource(for item: Series) -> Source? {
        guard displayedLibraryScope == .all, sources.count > 1 else { return nil }
        return source(id: item.sourceID)
    }

    public func taiyakuLibraries(for sourceID: String) -> [TaiyakuLibrary] {
        taiyakuLibraries.filter { $0.sourceID == sourceID }
    }

    public func taiyakuLibrary(id: String) -> TaiyakuLibrary? {
        taiyakuLibraries.first { $0.id == id }
    }

    public func opdsLibraries(for sourceID: String) -> [OPDSLibrary] {
        opdsLibrariesBySourceID[sourceID] ?? []
    }

    public func opdsLibrary(id: String) -> OPDSLibrary? {
        opdsLibraries.first { $0.id == id }
    }

    /// Names OPDS for a source of any kind, because devices hold choices under it.
    public static func sidebarExpandedDefaultsKey(for sourceID: String) -> String {
        "taiyaku.opdsSidebarExpanded.\(sourceID)"
    }

    public func isSidebarSectionExpanded(for sourceID: String) -> Bool {
        if let override = sidebarExpansionOverrides[sourceID] {
            return override
        }
        if let stored = userDefaults.object(forKey: Self.sidebarExpandedDefaultsKey(for: sourceID)) as? Bool {
            return stored
        }
        // A Taiyaku server has no OPDS library to count, so it starts open however many libraries it has.
        return SidebarLayoutModel.defaultOPDSExpansionState(
            libraryCount: opdsLibraries(for: sourceID).count,
            sourceCount: sources.count
        )
    }

    public func setSidebarSectionExpanded(_ expanded: Bool, for sourceID: String) {
        sidebarExpansionOverrides[sourceID] = expanded
        userDefaults.set(expanded, forKey: Self.sidebarExpandedDefaultsKey(for: sourceID))
    }

    func searchLibrary(target: LibrarySearchLookup.Target, query: String) async throws -> TaiyakuLibraryGridDTO? {
        guard let source = source(id: target.sourceID), source.kind == .taiyaku, let baseURL = source.baseURL else {
            throw AppEnvironmentError.invalidURL
        }
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        return try await client.searchLibrary(query: query, libraryID: target.libraryID, groupID: target.groupID)
    }

    /// Where the source's server answers a query. Nil when it has no search. Finds out how the server is searched if
    /// that is not known, which can take reading its OpenSearch file, and stores it. Throws `CancellationError` when the
    /// source is edited or removed meanwhile, because the address is then of the source from before.
    func opdsSearchURL(sourceID: String, query: String) async throws -> URL? {
        guard let source = source(id: sourceID), source.kind == .opds, let baseURL = source.baseURL else {
            throw AppEnvironmentError.invalidURL
        }
        let revision = sourceRevision(for: sourceID)
        let adapter = makeOPDSAdapter()
        let authorization = authHeader(for: source)
        /// The state that this started from, or itself stored last.
        var known = opdsSearchSupport[sourceID]
        func store(_ support: OPDSSearchSupport?, readFrom file: URL? = nil) {
            // After an edit or a removal, what is learned here is about the source from before. A refresh changes no
            // revision, and what it stored since is newer than what this went by.
            guard sourceRevision(for: sourceID) == revision, opdsSearchSupport[sourceID] == known else { return }
            if support == nil, known?.canSearch == true { sourcesWithGoneSearch.insert(sourceID) }
            setSearch(support, readFrom: file, ofSourceID: sourceID)
            known = support
        }
        var support: OPDSSearchSupport
        do {
            if let known {
                support = known
            } else {
                support = try await adapter.searchSupport(rootURL: baseURL, authHeader: authorization)
                store(support)
            }
            if case .description(let file) = support {
                support = try await adapter.resolved(support, authHeader: authorization)
                store(support, readFrom: file)
            }
        } catch {
            if Self.isGone(error) { store(nil) }
            try checkUnchanged(source, since: revision)
            throw error
        }
        try checkUnchanged(source, since: revision)
        guard case .template(let template) = support else { return nil }
        guard let url = OPDSAdapter.searchURL(template: template, query: query) else {
            throw OPDSError.invalidURL(template)
        }
        return url
    }

    /// Forgets how a server is searched when it has nothing more at `url`, which `opdsSearchURL` gave for the query. It
    /// may have moved its search since that was learned, so the next search looks again. `revision` is that of the source
    /// when the search began.
    func forgetOPDSSearch(
        ofSourceID sourceID: String, at url: URL, query: String, since revision: Int?, after error: any Error
    ) {
        // What was stored since, after an edit or by a refresh, is newer than what the search went by.
        guard Self.isGone(error), sourceRevision(for: sourceID) == revision,
              case .template(let template) = opdsSearchSupport[sourceID],
              OPDSAdapter.searchURL(template: template, query: query) == url
        else { return }
        sourcesWithGoneSearch.insert(sourceID)
        setSearch(nil, ofSourceID: sourceID)
    }

    /// `file` is the OpenSearch file that `support` was read from.
    private func setSearch(_ support: OPDSSearchSupport?, readFrom file: URL? = nil, ofSourceID sourceID: String) {
        // Taken out first and put in last, so that an app that is ended in between only reads the file once more.
        readSearchFiles[sourceID] = nil
        opdsSearchSupport[sourceID] = support
        if let file { readSearchFiles[sourceID] = file }
    }

    private static func isGone(_ error: any Error) -> Bool {
        guard case OPDSError.httpStatus(let code, _) = error else { return false }
        return code == 404 || code == 410
    }

    /// Asks the server of an OPDS source. Nil when it has no search. Throws `CancellationError` when the source is
    /// edited or removed before the answer is here, because the answer is then about the source from before.
    func searchOPDS(sourceID: String, query: String) async throws -> OPDSSearchAnswer? {
        guard let source = source(id: sourceID) else { throw AppEnvironmentError.invalidURL }
        let revision = sourceRevision(for: sourceID)
        let authorization = authHeader(for: source)
        guard let url = try await opdsSearchURL(sourceID: sourceID, query: query) else { return nil }
        let answer: OPDSSearchAnswer
        do {
            let hits = try await makeOPDSAdapter().search(at: url, authHeader: authorization)
            answer = try await OPDSSearchAnswer(hits: hits, sourceID: sourceID, catalog: catalogStore)
        } catch {
            forgetOPDSSearch(ofSourceID: sourceID, at: url, query: query, since: revision, after: error)
            try checkUnchanged(source, since: revision)
            throw error
        }
        try checkUnchanged(source, since: revision)
        return answer
    }

    /// Stores what the first feed of a source that is browsed live says of its server, because no refresh finds it out.
    func noteFirstFeed(_ feed: OPDSFeed, version: OPDSVersion, ofSourceID sourceID: String) {
        opdsVersions[sourceID] = version
        dropResult(of: sourceID)
        let support = OPDSSearchSupport(rootFeed: feed)
        // What was read from the file says more than its address, and the next search would have to read it again.
        if case .description(let file) = support, readSearchFiles[sourceID] == file { return }
        setSearch(support, ofSourceID: sourceID)
    }

    public func scopedSeries(
        for scope: LibraryScope,
        sortOrder: LibrarySortOrder? = nil,
        statusFilter: LibraryStatusFilter = .all
    ) -> [Series] {
        let effectiveSortOrder = sortOrder ?? librarySortOrder
        let key = ScopedSeriesCacheKey(
            scope: scope,
            sortOrder: effectiveSortOrder,
            statusFilter: statusFilter
        )
        let currentVersion = dataVersion
        if scopedSeriesCache.dataVersion == currentVersion,
           let cached = scopedSeriesCache.entries[key]
        {
            return cached
        }
        let fetched: [Series]
        switch scope {
        case .all:
            fetched = (try? catalogStore.fetchSeries(
                sourceID: nil,
                taiyakuLibraryID: nil,
                includeEPUBOnly: true,
                sortOrder: effectiveSortOrder,
                statusFilter: statusFilter
            )) ?? (statusFilter == .all && effectiveSortOrder == .default ? series : [])
        case .source(let sourceID):
            fetched = (try? catalogStore.fetchSeries(
                sourceID: sourceID,
                taiyakuLibraryID: nil,
                includeEPUBOnly: true,
                sortOrder: effectiveSortOrder,
                statusFilter: statusFilter
            )) ?? []
        case .taiyakuLibrary(let sourceID, let libraryID):
            fetched = (try? catalogStore.fetchSeries(
                sourceID: sourceID,
                taiyakuLibraryID: libraryID,
                includeEPUBOnly: true,
                sortOrder: effectiveSortOrder,
                statusFilter: statusFilter
            )) ?? []
        case .taiyakuGroup(let sourceID, let groupID):
            fetched = (try? catalogStore.fetchSeries(
                sourceID: sourceID,
                taiyakuGroupID: groupID,
                includeEPUBOnly: true,
                sortOrder: effectiveSortOrder,
                statusFilter: statusFilter
            )) ?? []
        case .opdsLibrary(let sourceID, let libraryID):
            fetched = (try? catalogStore.fetchSeries(
                sourceID: sourceID,
                taiyakuLibraryID: nil,
                opdsLibraryID: libraryID,
                includeEPUBOnly: true,
                sortOrder: effectiveSortOrder,
                statusFilter: statusFilter
            )) ?? []
        }
        if scopedSeriesCache.dataVersion != currentVersion {
            scopedSeriesCache = (currentVersion, [key: fetched])
        } else {
            scopedSeriesCache.entries[key] = fetched
        }
        return fetched
    }

    public func scopedContinueReading(
        for scope: LibraryScope,
        statusFilter: LibraryStatusFilter = .all
    ) -> [Volume] {
        let key = ScopedContinueReadingCacheKey(scope: scope, statusFilter: statusFilter)
        let currentVersion = dataVersion
        if scopedContinueReadingCache.dataVersion == currentVersion,
           let cached = scopedContinueReadingCache.entries[key]
        {
            return cached
        }
        let fetched: [Volume]
        switch scope {
        case .all:
            fetched = (try? catalogStore.fetchContinueReading(
                limit: 20,
                sourceID: nil,
                taiyakuLibraryID: nil,
                includeEPUB: true,
                statusFilter: statusFilter
            )) ?? (statusFilter == .all ? continueReading : [])
        case .source(let sourceID):
            fetched = (try? catalogStore.fetchContinueReading(
                limit: 20,
                sourceID: sourceID,
                taiyakuLibraryID: nil,
                includeEPUB: true,
                statusFilter: statusFilter
            )) ?? []
        case .taiyakuLibrary(let sourceID, let libraryID):
            fetched = (try? catalogStore.fetchContinueReading(
                limit: 20,
                sourceID: sourceID,
                taiyakuLibraryID: libraryID,
                includeEPUB: true,
                statusFilter: statusFilter
            )) ?? []
        case .taiyakuGroup(let sourceID, let groupID):
            fetched = (try? catalogStore.fetchContinueReading(
                limit: 20,
                sourceID: sourceID,
                taiyakuGroupID: groupID,
                includeEPUB: true,
                statusFilter: statusFilter
            )) ?? []
        case .opdsLibrary(let sourceID, let libraryID):
            fetched = (try? catalogStore.fetchContinueReading(
                limit: 20,
                sourceID: sourceID,
                taiyakuLibraryID: nil,
                opdsLibraryID: libraryID,
                includeEPUB: true,
                statusFilter: statusFilter
            )) ?? []
        }
        if scopedContinueReadingCache.dataVersion != currentVersion {
            scopedContinueReadingCache = (currentVersion, [key: fetched])
        } else {
            scopedContinueReadingCache.entries[key] = fetched
        }
        return fetched
    }

    /// Loads media-kind sets and standalone book volumes off the main actor when `dataVersion` has
    /// changed since the last load. Returning to the library with an unchanged `dataVersion` does
    /// no database work.
    public func loadLibraryMetadataIfNeeded() async {
        let targetVersion = dataVersion
        guard loadedLibraryMetadataVersion != targetVersion else { return }
        if let active = activeLibraryMetadataTask, active.dataVersion == targetVersion {
            await active.task.value
            return
        }
        let seriesSnapshot = series
        let store = catalogStore
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.activeLibraryMetadataTask?.dataVersion == targetVersion {
                    self?.activeLibraryMetadataTask = nil
                }
            }
            guard let loaded = try? await store.fetchLibraryMetadataAsync(
                for: seriesSnapshot,
                includeEPUB: true
            ) else {
                return
            }
            guard let self, self.dataVersion == targetVersion else { return }
            self.cachedMediaKindsBySeriesID = loaded.mediaKindsBySeriesID
            self.cachedStandaloneVolumesBySeriesID = loaded.standaloneVolumesBySeriesID
            self.loadedLibraryMetadataVersion = targetVersion
        }
        activeLibraryMetadataTask = (targetVersion, task)
        await task.value
    }

    /// Loads catalog labels for only the specified download `volumeIDs` off the main actor in a
    /// fixed number of queries, skipping database work when neither `dataVersion` nor `volumeIDs`
    /// has changed.
    public func loadDownloadMetadataIfNeeded(forVolumeIDs volumeIDs: [String]) async {
        downloadMetadataLoadToken &+= 1
        let token = downloadMetadataLoadToken
        let targetVersion = dataVersion
        let sortedIDs = Array(Set(volumeIDs)).sorted()
        if let loaded = loadedDownloadMetadataKey,
           loaded.dataVersion == targetVersion,
           loaded.volumeIDs == sortedIDs
        {
            return
        }
        guard !sortedIDs.isEmpty else {
            if !cachedDownloadMetadataByKey.isEmpty {
                cachedDownloadMetadataByKey = [:]
                cachedDownloadMetadataVersion &+= 1
            }
            loadedDownloadMetadataKey = (targetVersion, sortedIDs)
            return
        }
        let store = catalogStore
        guard let fetched = try? await store.fetchVolumesWithSeriesAsync(
            volumeIDs: sortedIDs,
            includeEPUB: true
        ) else {
            return
        }
        guard !Task.isCancelled, dataVersion == targetVersion, downloadMetadataLoadToken == token else { return }
        let rebuilt = DownloadsMetadataIndexBuilder.build(from: fetched)
        if rebuilt != cachedDownloadMetadataByKey {
            cachedDownloadMetadataByKey = rebuilt
            cachedDownloadMetadataVersion &+= 1
        }
        loadedDownloadMetadataKey = (targetVersion, sortedIDs)
    }

    private func cachedAuth(for authRef: String) -> CachedSourceAuth? {
        if let cached = credentialsCache[authRef] {
            return cached
        }
        do {
            let loaded = try credentials.credentials(for: authRef)
            let entry = CachedSourceAuth(
                credentials: loaded,
                authorizationHeader: loaded?.authorizationHeaderValue
            )
            credentialsCache[authRef] = entry
            return entry
        } catch {
            return nil
        }
    }

    public func credentials(for source: Source) -> SourceCredentials? {
        guard let authRef = source.authRef else { return nil }
        return cachedAuth(for: authRef)?.credentials
    }

    public func authHeader(for sourceID: String) -> SourceAuthorization? {
        guard let source = source(id: sourceID) else { return nil }
        return authHeader(for: source)
    }

    public func authHeader(for source: Source) -> SourceAuthorization? {
        SourceAuthorization(
            headerValue: source.authRef.flatMap { cachedAuth(for: $0)?.authorizationHeader },
            sourceURL: source.baseURL,
            keepsCookies: source.kind != .local
        )
    }

    /// Whether `source` is no longer at the address it names, because it was edited or deleted since.
    ///
    /// Work that waits before it looks up the credential still has the source it began with. That address
    /// may be another device's by now, and the stored credential is for the new one. So such work asks here
    /// when it goes on, and ends as if it were cancelled: nothing is sent, stored or shown as an error.
    ///
    /// The path counts too: one host can run two servers under different paths, and a position sent to the
    /// old one would never reach the new one. So does a trailing slash, which an OPDS address can need.
    func hasMoved(_ source: Source) -> Bool {
        let stored = ((try? catalogStore.fetchSources()) ?? sources).first { $0.id == source.id }
        return stored?.baseURL != source.baseURL
    }

    public func liveDownloadState(sourceID: String, volumeID: String, editionKey: String) -> DownloadState {
        downloadManager.state(sourceID: sourceID, volumeID: volumeID, editionKey: editionKey)
    }

    public func effectiveEditions(for volume: Volume) -> [Edition] {
        volume.editions.map { edition in
            var copy = edition
            let liveState = downloadManager.state(
                sourceID: volume.sourceID,
                volumeID: volume.id,
                editionKey: edition.key
            )
            if liveState != .remote || edition.downloadState != .remote {
                copy.downloadState = liveState
            }
            return copy
        }
    }

    public func isEditionAvailableOffline(volume: Volume, edition: Edition) -> Bool {
        if edition.downloadState.isCompleted {
            return true
        }
        if liveDownloadState(sourceID: volume.sourceID, volumeID: volume.id, editionKey: edition.key).isCompleted {
            return true
        }
        if let remoteURL = edition.remoteURL, remoteURL.isFileURL {
            return FileManager.default.fileExists(atPath: remoteURL.path)
        }
        return false
    }

    public func preferredCoverURL(for record: DownloadRecord, fallback: URL?) -> URL? {
        if let fallback, CoverImageSizing.isTaiyakuCustomCoverURL(fallback) {
            return fallback
        }
        return downloadManager.thumbnailURL(
            sourceID: record.sourceID,
            volumeID: record.volumeID,
            editionKey: record.editionKey
        ) ?? fallback
    }

    public func fallbackCoverURL(for record: DownloadRecord, remoteFallback: URL?) -> URL? {
        let localThumb = downloadManager.thumbnailURL(
            sourceID: record.sourceID,
            volumeID: record.volumeID,
            editionKey: record.editionKey
        )
        if let remoteFallback, CoverImageSizing.isTaiyakuCustomCoverURL(remoteFallback) {
            return localThumb
        }
        return localThumb != nil ? remoteFallback : nil
    }

    public func preferredCoverURL(for volume: Volume) -> URL? {
        if let remoteURL = volume.coverURL, CoverImageSizing.isTaiyakuCustomCoverURL(remoteURL) {
            return remoteURL
        }
        return localCoverThumbnailURL(for: volume) ?? volume.coverURL
    }

    public func fallbackCoverURL(for volume: Volume) -> URL? {
        let localThumb = localCoverThumbnailURL(for: volume)
        if let remoteURL = volume.coverURL, CoverImageSizing.isTaiyakuCustomCoverURL(remoteURL) {
            return localThumb
        }
        return localThumb != nil ? volume.coverURL : nil
    }

    func standaloneBookTileCoverURL(for item: Series, volume: Volume?, scope: LibraryScope) -> URL? {
        if scope.hasOwnTiles {
            if let remoteURL = item.coverURL, CoverImageSizing.isTaiyakuCustomCoverURL(remoteURL) {
                return remoteURL
            }
            return volume.flatMap { localCoverThumbnailURL(for: $0) } ?? item.coverURL
        }
        return volume.flatMap { preferredCoverURL(for: $0) } ?? item.coverURL
    }

    func standaloneBookTileFallbackCoverURL(for item: Series, volume: Volume?, scope: LibraryScope) -> URL? {
        let localThumb = volume.flatMap { localCoverThumbnailURL(for: $0) }
        if scope.hasOwnTiles {
            if let remoteURL = item.coverURL, CoverImageSizing.isTaiyakuCustomCoverURL(remoteURL) {
                return localThumb
            }
            return localThumb != nil ? item.coverURL : nil
        }
        return volume.flatMap { fallbackCoverURL(for: $0) }
    }

    func seriesDetailHeaderCoverURL(for series: Series, firstVolume: Volume?, scope: LibraryScope) -> URL? {
        series.coverURL ?? firstVolume.flatMap { volume in
            // Scoped remote artwork is already projected onto the series.
            if scope.hasOwnTiles {
                return localCoverThumbnailURL(for: volume)
            }
            return preferredCoverURL(for: volume)
        }
    }

    func seriesDetailHeaderFallbackCoverURL(for series: Series, firstVolume: Volume?, scope: LibraryScope) -> URL? {
        if series.coverURL != nil {
            return firstVolume.flatMap { localCoverThumbnailURL(for: $0) }
        }
        if scope.hasOwnTiles {
            return nil
        }
        return firstVolume.flatMap { fallbackCoverURL(for: $0) }
    }

    private func localCoverThumbnailURL(for volume: Volume) -> URL? {
        downloadManager.localThumbnailURL(
            forVolumeID: volume.id,
            preferredEditionKey: volume.progress?.editionKey ?? volume.editions.first(where: \.isDefault)?.key
        )
    }

    // MARK: - Source Management & Sync

    /// Default label for auto-minted Taiyaku API keys when the user leaves the device name blank.
    public static var defaultDeviceKeyName: String {
        #if canImport(UIKit)
        let model = UIDevice.current.model.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.isEmpty ? "Taiyaku iOS" : "Taiyaku \(model)"
        #else
        return "Taiyaku iOS"
        #endif
    }

    /// Mints a revocable `tyk_` API key via `POST /api/keys` using HTTP Basic credentials.
    public func mintTaiyakuAPIKey(
        baseURL: URL,
        username: String,
        password: String,
        deviceName: String
    ) async throws -> String {
        let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedDevice = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedKeyName = trimmedDevice.isEmpty ? Self.defaultDeviceKeyName : trimmedDevice
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: .basic(username: trimmedUser, password: password),
            session: customURLSession,
            sessions: AuthenticatedSessionPool()
        )
        return try await client.mintAPIKey(name: resolvedKeyName)
    }

    /// Saves a Taiyaku source. When `authMode == .basic` with a username and password, mints a
    /// revocable `tyk_` API key via `POST /api/keys` first and stores only `.apiKey(secret)` —
    /// never persisting the raw password.
    @discardableResult
    public func saveTaiyakuSourceWithAutoMint(
        existingID: String? = nil,
        name: String,
        baseURL: URL,
        authMode: SourceAuthMode,
        apiKey: String = "",
        username: String = "",
        password: String = "",
        deviceKeyName: String = ""
    ) async throws -> Source {
        let existingCredentials = existingID
            .flatMap { source(id: $0) }
            .flatMap { credentials(for: $0) }

        switch authMode {
        case .none:
            return try await saveSource(
                existingID: existingID,
                kind: .taiyaku,
                name: name,
                baseURL: baseURL,
                sourceCredentials: nil,
                replaceCredentials: true
            )

        case .apiKey:
            let resolution = SourceCredentialResolver.resolve(
                mode: .apiKey,
                apiKey: apiKey,
                username: "",
                password: "",
                existing: existingCredentials
            )
            return try await saveSource(
                existingID: existingID,
                kind: .taiyaku,
                name: name,
                baseURL: baseURL,
                sourceCredentials: resolution.effectiveCredentials,
                replaceCredentials: resolution.shouldReplace
            )

        case .basic:
            let trimmedUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedUser.isEmpty && !password.isEmpty {
                let mintedKey = try await mintTaiyakuAPIKey(
                    baseURL: baseURL,
                    username: trimmedUser,
                    password: password,
                    deviceName: deviceKeyName
                )
                return try await saveSource(
                    existingID: existingID,
                    kind: .taiyaku,
                    name: name,
                    baseURL: baseURL,
                    sourceCredentials: .apiKey(mintedKey),
                    replaceCredentials: true
                )
            }

            if let existingCredentials {
                let isBlankSwitch = trimmedUser.isEmpty && password.isEmpty
                let isUnchangedLegacyBasic: Bool
                if case .basic(let savedUser, _) = existingCredentials,
                   password.isEmpty,
                   trimmedUser == savedUser
                {
                    isUnchangedLegacyBasic = true
                } else {
                    isUnchangedLegacyBasic = false
                }

                if isBlankSwitch || isUnchangedLegacyBasic {
                    return try await saveSource(
                        existingID: existingID,
                        kind: .taiyaku,
                        name: name,
                        baseURL: baseURL,
                        sourceCredentials: existingCredentials,
                        replaceCredentials: false
                    )
                }
            }

            throw AppEnvironmentError.missingCredentials
        }
    }

    public func testConnection(
        kind: SourceKind,
        baseURL: URL,
        sourceCredentials: SourceCredentials?
    ) async throws -> String {
        switch kind {
        case .taiyaku:
            let client = TaiyakuClient(
                baseURL: baseURL,
                credentials: sourceCredentials?.taiyakuCredentials,
                session: customURLSession,
                sessions: AuthenticatedSessionPool()
            )
            let snapshot = try await client.fetchCatalogSnapshot(sourceID: "connection-test")
            let seriesCount = snapshot.series.filter { $0.itemKind == .series }.count
            let bookCount = snapshot.series.filter { $0.itemKind == .book }.count
            var parts = ["Connected"]
            if !snapshot.libraries.isEmpty {
                parts.append("\(snapshot.libraries.count) \(snapshot.libraries.count == 1 ? "library" : "libraries")")
            }
            if seriesCount > 0 || bookCount == 0 {
                parts.append("\(seriesCount) series")
            }
            if bookCount > 0 {
                parts.append("\(bookCount) \(bookCount == 1 ? "book" : "books")")
            }
            return parts.joined(separator: " • ")
        case .opds:
            let adapter = makeOPDSAdapter(sessions: AuthenticatedSessionPool())
            let (version, feed) = try await adapter.detectAndFetchFeed(
                url: baseURL,
                authHeader: SourceAuthorization(
                    headerValue: sourceCredentials?.authorizationHeaderValue,
                    sourceURL: baseURL,
                    keepsCookies: true
                ),
                allowCookies: true
            )
            let versionLabel = version == .v2 ? "OPDS 2.0" : "OPDS 1.2"
            return "Connected (\(versionLabel)) • \(feed.title)"
        case .local:
            return "Local device storage"
        }
    }

    /// Saves a new source, or an edit of the one with `existingID`.
    ///
    /// When the edit changes the server, the user name or the password, the source's running downloads are
    /// stopped first: see `DownloadManager.changeSource`. Meanwhile another edit of the source waits, since
    /// the one that is saved last decides. An edit of a source that is gone throws and changes nothing.
    ///
    /// `browsesLive` switches an OPDS source between a copy and live browsing. Nil keeps what an existing one has. At the
    /// switch to live Library lets the series go that are not in use when the edit is stored.
    @discardableResult
    public func saveSource(
        existingID: String? = nil,
        kind: SourceKind,
        name: String,
        baseURL: URL?,
        sourceCredentials: SourceCredentials?,
        replaceCredentials: Bool = true,
        browsesLive: Bool? = nil
    ) async throws -> Source {
        let save = {
            try self.storeSource(
                existingID: existingID,
                kind: kind,
                name: name,
                baseURL: baseURL,
                sourceCredentials: sourceCredentials,
                replaceCredentials: replaceCredentials,
                browsesLive: browsesLive
            )
        }
        guard let existingID else { return try save() }
        let earlier = sourceEdits[existingID]
        let edit = Task {
            _ = await earlier?.result
            return try await self.editSource(
                id: existingID,
                baseURL: baseURL,
                sourceCredentials: sourceCredentials,
                replaceCredentials: replaceCredentials,
                save: save
            )
        }
        sourceEdits[existingID] = edit
        defer {
            if sourceEdits[existingID] == edit {
                sourceEdits[existingID] = nil
            }
        }
        return try await edit.value
    }

    /// How many series would leave Library if the source were browsed live now. 0 for one that is live.
    func seriesLeaving(whenLive source: Source) -> Int {
        guard !source.browsesLive else { return 0 }
        return (try? catalogStore.unusedSeriesCount(sourceID: source.id, openVolumeIDs: volumeIDsInReader)) ?? 0
    }

    /// Saves a source, then starts its refresh as one that a person asked for, but for one that is browsed live. The
    /// refresh goes on when the caller is gone.
    ///
    /// `save` runs in the caller's task, so that nothing is saved when that is cancelled first, also while `save` asks
    /// for a key.
    @discardableResult
    public func saveAndRefresh(_ save: () async throws -> Source) async throws -> Source {
        try Task.checkCancellation()
        let source = try await save()
        guard !source.browsesLive else { return source }
        // The refresh begins only after this has returned. A screen drawn before that would ask the person to refresh.
        let read = beginRead(of: source)
        Task {
            await self.refreshSourceReportingError(source)
            self.endRead(read)
        }
        return source
    }

    private func editSource(
        id: String,
        baseURL: URL?,
        sourceCredentials: SourceCredentials?,
        replaceCredentials: Bool,
        save: () throws -> Source
    ) async throws -> Source {
        guard let previous = source(id: id) else { throw AppEnvironmentError.missingSource }
        let newCredentials = replaceCredentials ? sourceCredentials : credentials(for: previous)
        let before = authHeader(for: previous)
        let after = SourceAuthorization(
            headerValue: newCredentials?.authorizationHeaderValue,
            sourceURL: baseURL,
            keepsCookies: previous.kind != .local
        )
        guard before?.origin != after?.origin || before?.headerValue != after?.headerValue else {
            return try save()
        }
        return try await downloadManager.changeSource(
            previous.id,
            movesAddress: before?.origin != after?.origin,
            save: save
        )
    }

    private func storeSource(
        existingID: String?,
        kind: SourceKind,
        name: String,
        baseURL: URL?,
        sourceCredentials: SourceCredentials?,
        replaceCredentials: Bool,
        browsesLive: Bool?
    ) throws -> Source {
        let sourceID = existingID ?? "\(kind.rawValue)-\(UUID().uuidString.lowercased())"
        let previous = existingID.flatMap { source(id: $0) }
        // It can be deleted while its downloads stop, and would come back with its password.
        if existingID != nil, previous == nil { throw AppEnvironmentError.missingSource }
        let previousCredentials = previous.flatMap { credentials(for: $0) }
        let previousAuthHeader = previous.flatMap { authHeader(for: $0) }
        let authRef: String?
        if replaceCredentials {
            if let sourceCredentials {
                let ref = "source.\(sourceID)"
                try credentials.saveCredentials(sourceCredentials, for: ref)
                credentialsCache[ref] = CachedSourceAuth(
                    credentials: sourceCredentials,
                    authorizationHeader: sourceCredentials.authorizationHeaderValue
                )
                authRef = ref
            } else {
                let ref = "source.\(sourceID)"
                try? credentials.deleteCredentials(for: ref)
                credentialsCache.removeValue(forKey: ref)
                authRef = nil
            }
        } else {
            authRef = previous?.authRef
        }
        if replaceCredentials {
            librarySearchSourceVersion &+= 1
        }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmedName.isEmpty ? (baseURL?.host ?? kind.rawValue.capitalized) : trimmedName
        let source = Source(
            id: sourceID,
            kind: kind,
            name: resolvedName,
            baseURL: baseURL,
            authRef: authRef,
            browsesLive: kind == .opds && (browsesLive ?? previous?.browsesLive ?? false)
        )
        let wasLive = previous?.browsesLive == true
        let turnsLive = previous != nil && !wasLive && source.browsesLive
        // Only now, because when the password cannot be saved the source stays as it was, and its refresh goes on.
        // Nothing can come between: this does not wait.
        endWorkOnSource(id: sourceID, recordAfterwards: kind == .opds ? opdsRefreshRecords[sourceID]?.afterEdit : nil)
        let opdsServerChanged = previous?.kind == .opds && kind == .opds
            && previous?.baseURL.flatMap(WebOrigin.init) != baseURL.flatMap(WebOrigin.init)
        let previousURL = previous?.baseURL.map(DirectionScope.normalizeServerURL)
        let updatedURL = baseURL.map(DirectionScope.normalizeServerURL)
        let urlOrKindChanged = previous.map { $0.kind != kind || previousURL != updatedURL } ?? false
        let updatedCredentials = credentials(for: source)
        let updatedAuthHeader = authHeader(for: source)
        let credentialsActuallyChanged =
            previousCredentials != updatedCredentials || previousAuthHeader != updatedAuthHeader
        let sameBasicUsername: Bool
        if !urlOrKindChanged,
           case .basic(let oldUser, _) = previousCredentials,
           case .basic(let newUser, _) = updatedCredentials,
           !oldUser.isEmpty,
           oldUser == newUser
        {
            sameBasicUsername = true
        } else {
            sameBasicUsername = false
        }
        let accountMayChange = previous != nil
            && (urlOrKindChanged || (replaceCredentials && credentialsActuallyChanged))
        do {
            if kind == .opds, let formerAddress = previous?.baseURL, formerAddress != baseURL {
                if try !catalogStore.hasSeries(sourceID: sourceID) {
                    // A refresh notes its address before it stores a book, so one that this edit cut off can leave an
                    // address without books. It leads to none, and would keep the next first read from having batches.
                    formerAddresses[sourceID] = nil
                } else if wasLive || formerAddresses[sourceID] == nil {
                    // A refresh notes the address at which it finds books. Books without a noted address are from a
                    // version of the app that notes none, which most likely found them at the one that is replaced now.
                    // No refresh reads a live source, so nothing else notes where its books were opened.
                    noteAddress(formerAddress, ofSourceID: sourceID)
                }
            }
            let serversToMark: Set<WebOrigin>? = if opdsServerChanged,
                pendingServerMove(ofSourceID: sourceID)?.isConfirmed != false
            {
                try catalogStore.volumeServers(sourceID: sourceID)
            } else {
                nil
            }
            if accountMayChange {
                // Before the writes below, because a grid asked for with the old sign-in can reach the store ahead
                // of each of them.
                libraryArrangements.moveEpoch(forSourceID: sourceID)
                // A group id means nothing to another account. Dropped before the source is written, so
                // that the new account is never stored beside the old one's groups.
                if !sameBasicUsername {
                    try catalogStore.clearLibraryGroups(sourceID: sourceID)
                }
            }
            if let previous, turnsLive {
                // The entries go in the same write, so that a crash leaves the whole copy or a live source.
                try catalogStore.storeAsLive(
                    source, openVolumeIDs: volumeIDsInReader, directions: directionsFromLibraries(of: previous)
                )
            } else {
                if previous?.kind == .opds {
                    // The signals went with the record. A refresh for the address from before was cancelled above, so it
                    // stores no entry after this.
                    try catalogStore.deleteOPDSEntries(sourceID: sourceID)
                }
                try catalogStore.upsertSources([source])
            }
            if kind != .opds {
                clearServerMove(ofSourceID: sourceID)
            } else if let serversToMark {
                setPendingServerMove(
                    PendingServerMove(servers: serversToMark, isConfirmed: false),
                    ofSourceID: sourceID
                )
            }
        } catch {
            if replaceCredentials {
                // The source still has the address from before, which must not get the new password.
                let ref = "source.\(sourceID)"
                if let previousCredentials {
                    try? credentials.saveCredentials(previousCredentials, for: ref)
                } else {
                    try? credentials.deleteCredentials(for: ref)
                }
                credentialsCache.removeValue(forKey: ref)
            }
            throw error
        }
        if source.isReadByRefresh, previous == nil || wasLive {
            unfinishedFirstReads.insert(sourceID)
            if wasLive {
                if (try? catalogStore.hasSeries(sourceID: sourceID)) == false {
                    // Where the source was before leads to no book then, and would keep this read from having batches.
                    formerAddresses[sourceID] = nil
                    clearServerMove(ofSourceID: sourceID)
                } else if let address = previous?.baseURL {
                    // Books were opened there. A read that ends early may note no address, and an edit of a copy notes
                    // none if another is noted.
                    noteAddress(address, ofSourceID: sourceID)
                }
            }
        } else if turnsLive {
            unfinishedFirstReads.remove(sourceID)
            // Only now, because a source whose switch could not be stored is still a copy and needs it.
            if opdsRefreshRecords[sourceID] != nil { opdsRefreshRecords[sourceID] = nil }
            // No refresh does it later. A download whose context stays as it was still opens in the series' direction.
            try? refreshSavedDownloadDirectionContexts(for: source)
        }
        AuthenticatedSessionPool.shared.invalidate(authHeader: previousAuthHeader)
        if let previous {
            if urlOrKindChanged {
                coverCache.removeEntries(forSourceID: source.id)
                removeEPUBCache(forSourceID: source.id)
            } else if replaceCredentials && previousAuthHeader != updatedAuthHeader {
                coverCache.removeEntries(forSourceID: source.id, authHeader: previousAuthHeader)
                if previousAuthHeader?.headerValue == nil {
                    coverCache.removeEntries(forSourceID: source.id, authHeader: nil)
                }
            }
            legacyMarksSources.remove(source.id)
            if urlOrKindChanged || (replaceCredentials && previousAuthHeader != updatedAuthHeader) {
                oldServerSources.remove(source.id)
                checkedSaveSources.remove(source.id)
                clearWorkDetailCache(for: source.id)
                try? bookCacheStore.removeAll(forSourceID: source.id)
                clearSyncMemory(forSourceID: source.id)
                try? catalogStore.clearPendingLibraryMarks(sourceID: source.id)
                try? catalogStore.clearServerReadState(
                    forSourceID: source.id,
                    clearRemoteWorkIDs: urlOrKindChanged
                )
                try? progressStore.clearCheckedSaveState(
                    forSourceID: source.id,
                    resetPendingKnewToEmpty: true
                )
            }
            if accountMayChange {
                sourceSessionEpoch[source.id, default: 0] &+= 1
                libraryArrangements.discard(sourceID: source.id)
                cancelProgressSyncTasks(forSourceID: source.id)
                // The choices for an OPDS library are never sent, and the next refresh tells whose they are.
                let isSameOPDSLibrary = previous.kind == .opds && kind == .opds
                directionCoordinator.invalidateSource(
                    sourceID: source.id,
                    removeStoredScopes: urlOrKindChanged && !isSameOPDSLibrary,
                    preserveVerifiedBinding: sameBasicUsername
                )
                if urlOrKindChanged {
                    libraryGroupCollapse.forgetSource(id: source.id)
                } else if !sameBasicUsername {
                    libraryGroupCollapse.forgetChoicesOfUnknownAccount(sourceID: source.id)
                }
            }
        }
        reloadFromStore()
        // What was typed while the source had Library's own search would stand in a field that its page does not have.
        if turnsLive { endSearchIfChosenPageHasNone() }
        return source
    }

    /// The directions that the series of an OPDS source have from its libraries, by series ID. Libraries that disagree
    /// give none, as in `DirectionContext.resolve`.
    private func directionsFromLibraries(of source: Source) throws -> [String: ReadingDirection] {
        var found: [String: Set<ReadingDirection>] = [:]
        for library in try catalogStore.fetchOPDSLibraries(sourceID: source.id) {
            let context = DirectionContext(target: .localLibrary(library.remoteKey))
            guard let direction = directionCoordinator.choice(for: context, source: source).override else { continue }
            for series in try catalogStore.fetchSeries(opdsLibraryID: library.id) {
                found[series.id, default: []].insert(direction)
            }
        }
        return found.compactMapValues { $0.count == 1 ? $0.first : nil }
    }

    public func deleteSource(_ source: Source) throws {
        if source.kind == .local, isImportingLocalArchives {
            throw AppEnvironmentError.importInProgress
        }
        // Delete any downloaded files belonging to this source first.
        let matchingDownloads = downloadManager.downloads.values.filter { $0.sourceID == source.id }
        for record in matchingDownloads {
            try? downloadManager.deleteDownload(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey
            )
        }
        if source.kind == .local {
            localImportReport = nil
            let localDir = localStorageDirectory.appendingPathComponent(source.id, isDirectory: true)
            if FileManager.default.fileExists(atPath: localDir.path) {
                try? FileManager.default.removeItem(at: localDir)
            }
        }
        let previousAuthHeader = authHeader(for: source)
        let matchingSyncKeys = progressSyncKeys(forSourceID: source.id)
        let matchingMemoryVolumeIDs = syncMemoryVolumeIDs(forSourceID: source.id)
        // Interrupts the write of a batch, which the deletion would wait for on the main actor. If the deletion fails, the
        // final save still brings what the batches lack.
        firstReadBatches[source.id]?.cancel()
        // Until this succeeds the source stays, and needs its refresh and its password.
        try catalogStore.deleteSource(id: source.id)
        sourceSessionEpoch[source.id, default: 0] &+= 1
        libraryArrangements.discard(sourceID: source.id)
        cancelProgressSyncTasks(matchingKeys: matchingSyncKeys)
        endWorkOnSource(id: source.id, recordAfterwards: nil)
        unfinishedFirstReads.remove(source.id)
        formerAddresses[source.id] = nil
        clearServerMove(ofSourceID: source.id)
        if let authRef = source.authRef {
            try? credentials.deleteCredentials(for: authRef)
            credentialsCache.removeValue(forKey: authRef)
        }
        if let previousAuthHeader {
            AuthenticatedSessionPool.shared.invalidate(authHeader: previousAuthHeader)
        }
        coverCache.removeEntries(forSourceID: source.id)
        removeEPUBCache(forSourceID: source.id)
        try? bookCacheStore.removeAll(forSourceID: source.id)
        clearWorkDetailCache(for: source.id, knownVolumeIDs: matchingMemoryVolumeIDs)
        oldServerSources.remove(source.id)
        checkedSaveSources.remove(source.id)
        legacyMarksSources.remove(source.id)
        clearSyncMemory(forSourceID: source.id, knownVolumeIDs: matchingMemoryVolumeIDs)
        try? progressStore.clearCheckedSaveState(forSourceID: source.id, resetPendingKnewToEmpty: false)
        directionCoordinator.removeSource(sourceID: source.id)
        sidebarExpansionOverrides.removeValue(forKey: source.id)
        userDefaults.removeObject(forKey: Self.sidebarExpandedDefaultsKey(for: source.id))
        libraryGroupCollapse.forgetSource(id: source.id)
        reloadFromStore()
    }

    /// The screen stays on while the app is in front and reads a source for a person who is waiting. A refresh keeps its
    /// entry during an absence, whether it waits or goes on.
    private func updateScreenAwake() {
        let holds = isInFront && foregroundGate.isOpen
            && opdsRefreshesAskedFor.contains { activeOPDSRefreshes[$0] != nil }
        screenAwake.set(.refresh, holds: holds)
    }

    /// Whether the app may begin a refresh by itself. A background task keeps the gate open during an absence, but only
    /// for what is under way or what a person asked for. Without a task the gate is open only in front.
    private var isOpenInFront: Bool {
        foregroundGate.isOpen && (isInFront || !backgroundRefresh.isRunning)
    }

    /// Lets a refresh of an OPDS source that a person asked for go on while the app is away, for as long as `system`
    /// allows it.
    public func allowBackgroundRefresh(through system: any BackgroundTaskSystem) {
        backgroundRefresh.system = system
    }

    private func updateBackgroundRefresh() {
        // An interrupted source keeps its mark until the app has done it again by itself, and Apple allows the task only
        // for what a person began.
        let asked = sources.filter {
            opdsRefreshesAskedFor.contains($0.id) && !interruptedOPDSRefreshes.contains($0.id)
        }
        backgroundRefresh.update(
            asked: asked.map {
                .init(
                    id: $0.id, name: $0.name,
                    expectedLists: nextRead(of: $0, at: Date()) == .full
                        ? opdsRefreshRecords[$0.id]?.listsOfLastFullRead : nil
                )
            },
            active: Set(activeOPDSRefreshes.keys)
        )
    }

    /// Keeps a refresh that began before a source is edited or deleted from writing to it afterwards.
    private func endWorkOnSource(id: String, recordAfterwards record: OPDSRefreshRecord?) {
        sourceRevisions.withLock { $0[id, default: 0] += 1 }
        // Before the removal, which can end the task.
        backgroundRefresh.forget(id)
        opdsReadsUnderWay[id] = nil
        rotatedInRefreshAll.remove(id)
        leftInRefreshAll.remove(id)
        leftBesideRefreshAll.remove(id)
        activeOPDSRefreshes.removeValue(forKey: id)?.cancel()
        endingOPDSRefreshes[id] = nil
        activeTaiyakuRefreshes[id] = nil
        cancelNextVolumeRound(ofSourceID: id)
        for reading in seriesListReadings.values where reading.sourceID == id { reading.task.cancel() }
        activeReads[id] = nil
        readsAndEdits[id, default: 0] += 1
        dropResult(of: id)
        noteChange(of: id)
        setSearch(nil, ofSourceID: id)
        sourcesWithGoneSearch.remove(id)
        if opdsVersions[id] != nil { opdsVersions[id] = nil }
        if taiyakuSyncDates[id] != nil { taiyakuSyncDates[id] = nil }
        // An edit is followed by a request of its own or needs none, and a deleted source has none to make.
        opdsRefreshesAskedFor.remove(id)
        interruptedOPDSRefreshes.remove(id)
        unsaidNotices.remove(id)
        if opdsRefreshRecords[id] != nil {
            opdsRefreshRecords[id] = record
        }
        let affectedVolumeIDs = libraryMarkSourceByVolume.compactMap { $0.value == id ? $0.key : nil }
        for volumeID in affectedVolumeIDs {
            libraryMarkTasks.removeValue(forKey: volumeID)?.cancel()
            libraryMarkGeneration[volumeID] = (libraryMarkGeneration[volumeID] ?? 0) &+ 1
            libraryMarkSourceByVolume.removeValue(forKey: volumeID)
        }
        cancelInFlightEPUBCacheTasks(forSourceID: id)
    }

    func sourceRevision(for id: String) -> Int? {
        sourceRevisions.withLock { $0[id] }
    }

    private func sessionEpoch(for sourceID: String) -> UInt64 {
        sourceSessionEpoch[sourceID] ?? 0
    }

    private func volumeID(fromSyncKey key: String) -> String? {
        key.split(separator: "\0", maxSplits: 1).first.map(String.init)
    }

    private func matchingVolumeIDs(forSourceID sourceID: String, from candidateVolumeIDs: [String]) -> Set<String> {
        let unique = Set(candidateVolumeIDs)
        guard !unique.isEmpty else { return [] }
        let workPrefix = "\(sourceID):work:"
        let volPrefix = "\(sourceID):vol:"
        var matched: Set<String> = []
        var unprefixed: [String] = []
        for volumeID in unique {
            if volumeID.hasPrefix(workPrefix) || volumeID.hasPrefix(volPrefix) {
                matched.insert(volumeID)
            } else {
                unprefixed.append(volumeID)
            }
        }
        if !unprefixed.isEmpty,
           let sourceIDByVolumeID = try? catalogStore.fetchSourceIDs(forVolumeIDs: unprefixed)
        {
            for volumeID in unprefixed where sourceIDByVolumeID[volumeID] == sourceID {
                matched.insert(volumeID)
            }
        }
        return matched
    }

    private func syncMemoryVolumeIDs(forSourceID sourceID: String) -> Set<String> {
        var candidates: [String] = []
        candidates.append(contentsOf: sentPositions.keys.compactMap(volumeID(fromSyncKey:)))
        candidates.append(contentsOf: turnBaselines.keys.compactMap(volumeID(fromSyncKey:)))
        candidates.append(contentsOf: latestPositionTimes.keys.compactMap(volumeID(fromSyncKey:)))
        candidates.append(contentsOf: unshownPositions.compactMap(volumeID(fromSyncKey:)))
        candidates.append(contentsOf: confirmedSends.keys)
        candidates.append(contentsOf: workDetailCache.keys)
        return matchingVolumeIDs(forSourceID: sourceID, from: candidates)
    }

    private func progressSyncKeys(forSourceID sourceID: String) -> Set<String> {
        let allKeys = Set(progressSyncTasks.keys).union(pendingRowSends.keys)
        guard !allKeys.isEmpty else { return [] }
        let matchedVolumeIDs = matchingVolumeIDs(
            forSourceID: sourceID,
            from: allKeys.compactMap(volumeID(fromSyncKey:))
        )
        return Set(allKeys.filter { key in
            volumeID(fromSyncKey: key).map(matchedVolumeIDs.contains) ?? false
        })
    }

    private func cancelProgressSyncTasks(matchingKeys keys: Set<String>) {
        for key in keys {
            progressSyncTasks.removeValue(forKey: key)?.cancel()
            pendingRowSends[key]?.cancel()
            progressSyncGeneration[key] = (progressSyncGeneration[key] ?? 0) &+ 1
        }
    }

    private func cancelProgressSyncTasks(forSourceID sourceID: String) {
        cancelProgressSyncTasks(matchingKeys: progressSyncKeys(forSourceID: sourceID))
    }

    private func nextTaiyakuCatalogTicket() -> UInt64 {
        taiyakuCatalogWriteOrder.withLock { state in
            state.nextTicket &+= 1
            return state.nextTicket
        }
    }

    /// The addresses at which refreshes found the books of OPDS sources, by source ID, those of the present ones
    /// included. After a server has moved, they tell which path it was under. An address that a person mistyped
    /// is not among them, because it would tell a wrong one. No refresh reads a live source, so of that one each address
    /// that it left is among them, and the one at which it became a copy again.
    private var formerAddresses: [String: [String]] {
        get { userDefaults.dictionary(forKey: Self.formerAddressesDefaultsKey) as? [String: [String]] ?? [:] }
        set { userDefaults.set(newValue, forKey: Self.formerAddressesDefaultsKey) }
    }

    private func noteAddress(_ address: URL, ofSourceID id: String) {
        guard let address = Self.serverAndPath(of: address), formerAddresses[id]?.contains(address) != true else {
            return
        }
        formerAddresses[id, default: []].append(address)
    }

    private struct PendingServerMove {
        let servers: Set<WebOrigin>
        let isConfirmed: Bool
    }

    /// For each OPDS source whose server was changed by an edit and has not yet completed a refresh,
    /// the servers that its library held volumes on before the edit and whether a partial refresh has
    /// already recognised a pre-move book.
    private var pendingServerMoves: [String: Any] {
        get { userDefaults.dictionary(forKey: Self.pendingServerMoveDefaultsKey) ?? [:] }
        set { userDefaults.set(newValue, forKey: Self.pendingServerMoveDefaultsKey) }
    }

    private func pendingServerMove(ofSourceID id: String) -> PendingServerMove? {
        guard let stored = pendingServerMoves[id] else { return nil }
        if let entry = stored as? [String: Any], let rawServers = entry["servers"] as? [String] {
            let servers = Set(rawServers.compactMap(URL.init(string:)).compactMap(WebOrigin.init))
            let isConfirmed = entry["confirmed"] as? Bool ?? false
            return PendingServerMove(servers: servers, isConfirmed: isConfirmed)
        }
        if let rawServers = stored as? [String] {
            let servers = Set(rawServers.compactMap(URL.init(string:)).compactMap(WebOrigin.init))
            return PendingServerMove(servers: servers, isConfirmed: false)
        }
        return nil
    }

    private func setPendingServerMove(_ move: PendingServerMove, ofSourceID id: String) {
        var all = pendingServerMoves
        all[id] = [
            "servers": move.servers.map(\.description).sorted(),
            "confirmed": move.isConfirmed,
        ] as [String: Any]
        pendingServerMoves = all
    }

    private func clearServerMove(ofSourceID id: String) {
        var all = pendingServerMoves
        guard all.removeValue(forKey: id) != nil else { return }
        pendingServerMoves = all
    }

    /// An address without the rest, which can hold a password.
    private static func serverAndPath(of address: URL) -> String? {
        var components = URLComponents(url: address, resolvingAgainstBaseURL: true)
        components?.user = nil
        components?.password = nil
        components?.query = nil
        components?.fragment = nil
        return components?.string
    }

    /// Returns `true` when an error represents Swift concurrency or `URLSession` task cancellation.
    nonisolated public static func isCancellationError(_ error: Error) -> Bool {
        var stack: [Error] = [error]
        var remainingSteps = 16
        while let current = stack.popLast(), remainingSteps > 0 {
            remainingSteps -= 1
            if current is CancellationError {
                return true
            }
            if let urlError = current as? URLError, urlError.code == .cancelled {
                return true
            }
            let nsError = current as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
                return true
            }
            if nsError.domain == String(reflecting: CancellationError.self) {
                return true
            }
            if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
                stack.append(underlying)
            }
            for underlying in nsError.underlyingErrors {
                stack.append(underlying)
            }
        }
        return false
    }

    public func refreshAllSources() async {
        await refreshAllSources(reportErrors: true, timestamp: Date())
    }

    public func bumpCoverRefreshToken() {
        coverRefreshToken &+= 1
    }

    public func refresh(scope: LibraryScope) async {
        switch scope {
        case .all:
            await refreshAllSources()
        case .taiyakuLibrary(let sourceID, _), .taiyakuGroup(let sourceID, _), .opdsLibrary(let sourceID, _),
             .source(let sourceID):
            guard let target = source(id: sourceID) else {
                reloadFromStore()
                bumpCoverRefreshToken()
                return
            }
            if !target.isReadByRefresh {
                reloadFromStore()
                bumpCoverRefreshToken()
                return
            }
            // SwiftUI's .refreshable cancels its task when isRefreshing updates the view body.
            await Task { @MainActor [weak self] in
                await self?.refreshSourceReportingError(target)
            }.value
        }
    }

    public func refreshCurrentScope() async {
        await refresh(scope: displayedLibraryScope)
    }

    /// The refresh of a pull. Returns when it has ended, and earlier in two cases, in which the refresh goes on and the
    /// button in the toolbar tells of the rest. After `longestPull`, because the spinner of the pull stands in the
    /// middle while it is open, and a large catalog takes minutes. And when the app leaves, because iOS drops the
    /// animation of that spinner then, so it would stand still from the return to the end of the refresh.
    ///
    /// Whoever pulls again meanwhile waits for the same refresh, because a second one would only slow down a server
    /// that is slow already. Not after an absence, in which the refresh has probably lost its connection, nor after an
    /// edit of the source, whose old refresh saves nothing, nor after a change of the libraries' arrangement, for which
    /// the old refresh leaves the groups and their series as they are, nor after a cancel, because the old refresh does
    /// not read that source again.
    func refreshCurrentScopeForPull() async {
        let scope = displayedLibraryScope
        let departures = foregroundGate.departuresInFront
        // An edit can leave the arrangement as it was, so each is asked for by itself.
        let revision = scope.sourceID.flatMap(sourceRevision(for:))
        let sourceIDs = Set(sources(in: scope).map(\.id))
        let cancels = cancelsOfSources.filter { sourceIDs.contains($0.key) }
        let refresh: Task<Void, Never>
        if let earlier = activePull,
           earlier.scope == scope, earlier.departures == departures, earlier.revision == revision,
           earlier.arrangementIsCurrent?() != false, earlier.cancels == cancels {
            refresh = earlier.task
        } else {
            let id = UUID()
            refresh = Task {
                await self.refresh(scope: scope)
                // By then a later pull can have taken its place.
                if activePull?.id == id { activePull = nil }
            }
            activePull = ActivePull(
                id: id, scope: scope, departures: departures, revision: revision,
                arrangementIsCurrent: scope.sourceID.map(libraryArrangements.currentEpochCheck(forSourceID:)),
                cancels: cancels, task: refresh
            )
        }
        await foregroundGate.waitUntilDeparture(orEndOf: refresh, atMost: longestPull)
    }

    /// Returns when the work of a pull has ended or the app leaves, and then the work goes on. For pages that have no
    /// other sign of loading, so it has no limit in time.
    func waitForPull(_ work: Task<Void, Never>) async {
        await foregroundGate.waitUntilDeparture(orEndOf: work)
    }

    /// Syncs reading-direction preferences for configured Taiyaku sources without touching OPDS or local sources.
    public func syncReadingDirections(for sourceID: String? = nil) async {
        let allSources = (try? catalogStore.fetchSources()) ?? sources
        let taiyakuSources = allSources.filter {
            $0.kind == .taiyaku && (sourceID == nil || $0.id == sourceID)
        }
        for source in taiyakuSources {
            await directionCoordinator.sync(source: source)
        }
    }

    /// A refresh of several sources, or an activation, which can begin one.
    struct ActiveRefresh {
        let task: Task<Void, Never>
        let startDate: Date
        /// The `departuresInFront` of the gate when it began.
        let departures: Int?
        /// Whether it is an activation that found the app gone and left out its refresh.
        var skippedRefresh = false
        /// Whether it is a refresh of the interrupted sources alone.
        var isOnlyInterrupted = false
    }

    /// The refresh of a pull, which goes on after the pull has ended.
    private struct ActivePull {
        let id: UUID
        let scope: LibraryScope
        /// The `departuresInFront` of the gate when it began.
        let departures: Int?
        /// The revision of the only source in the scope.
        let revision: Int?
        /// Whether the arrangement of that source's libraries is still the one from when it began.
        let arrangementIsCurrent: (() -> Bool)?
        /// How often the refresh of each source in the scope had been cancelled when it began, by source ID. Not the
        /// sum, which can be the same again after a source is deleted.
        let cancels: [String: Int]
        let task: Task<Void, Never>
    }

    /// What came of a read of one source.
    private struct SourceOutcome {
        let sourceID: String
        let succeeded: Bool
        /// Why it failed. Nil also when there is nothing to tell: the read was cancelled, or a notice tells of it, as
        /// for OPDS sources.
        let message: String?
        /// Whether the connection was lost and the gate has closed since the read began. The next return can then still
        /// read the source.
        let wasLostInAnAbsence: Bool
        /// The number in `newsOfSources` when the read began.
        let newsBefore: Int
        /// The number in `changesOfSources` when the read began.
        let changesBefore: Int
    }

    private struct ActiveTaiyakuRefresh {
        let task: Task<SourceOutcome, Never>
        /// The `departuresInFront` of the gate when it began.
        let departures: Int?
    }

    /// Runs pending progress flushes and throttled foreground refreshes without letting one
    /// unreachable source delay other sources, and coalesces repeated foreground activations.
    public func handleForegroundActivation(now: Date = Date()) async {
        isInFront = true
        // An activation still under way can be waiting for a refresh that waits for this.
        foregroundGate.open(at: now)
        downloadManager.handleWillEnterForeground()
        if let existing = activeForegroundActivation {
            // An OPDS refresh can keep it under way through a whole absence, and what it did for the other sources
            // is from before that.
            async let pendingSync: Void = syncPendingProgress()
            // One that found the app gone read nothing, so this return does it instead. Only the first one does.
            activeForegroundActivation?.skippedRefresh = false
            async let foregroundRefresh: Void = existing.skippedRefresh
                ? refreshIfNeeded(now: now)
                : refreshTaiyakuSources(beside: existing, now: now)
            _ = await (pendingSync, foregroundRefresh, existing.task.value)
            return
        }
        let task = Task { @MainActor [weak self] in
            defer { self?.activeForegroundActivation = nil }
            guard let self else { return }
            // Always run pending progress sync concurrently: per-source coalescing avoids double work
            // during normal refreshes while ensuring an in-flight interrupted-OPDS refresh cannot skip it.
            async let pendingSync: Void = self.syncPendingProgress()
            async let foregroundRefresh: Void = self.refreshIfNeeded(now: now)
            _ = await (pendingSync, foregroundRefresh)
        }
        activeForegroundActivation = ActiveRefresh(
            task: task, startDate: now, departures: foregroundGate.departuresInFront
        )
        await task.value
    }

    func isCoolingDown(at now: Date, since last: Date?) -> Bool {
        guard let last else { return false }
        // A refresh from the future means that the clock was set back.
        return now >= last && now.timeIntervalSince(last) < autoRefreshCooldown
    }

    /// Refreshes the Taiyaku sources while an earlier refresh is under way, if that began before the app was last back
    /// and the cooldown is over.
    private func refreshTaiyakuSources(beside earlier: ActiveRefresh?, now: Date) async {
        guard let earlier,
              foregroundGate.departures != earlier.departures
                || lastLeaveWithTask.map({ $0 > earlier.startDate }) == true
        else { return }
        // The earlier refresh is noted only at its end.
        let isTooEarly = isCoolingDown(at: now, since: earlier.startDate)
            || isCoolingDown(at: now, since: lastAutoRefreshDate)
        let chosen = isTooEarly ? [] : sources.filter { $0.kind == .taiyaku && !hasReliableRead(of: $0) }
        noteChoiceOfReturn(of: chosen)
        await refreshSeparately(chosen, now: now)
    }

    /// Reads the sources whose first read is not done, because they show nothing until it is.
    private func refreshUnfinishedFirstReads(now: Date) async {
        let chosen = refreshableSources.filter { source in
            unfinishedFirstReads.contains(source.id)
                && isDueForRefresh(source, at: now, onlyInterrupted: false)
                // The pass for the interrupted sources has those.
                && !interruptedOPDSRefreshes.contains(source.id)
                && !hasReliableRead(of: source)
        }
        noteChoiceOfReturn(of: chosen)
        await refreshSeparately(chosen, now: now)
    }

    /// Call when a return has chosen its sources, and begin their reads before anything is awaited. After that a source
    /// is being read, or this return does not read it. Tells the failures of those it does not read. Every return has to
    /// come here unless the app leaves again first, because no failure is told before.
    private func noteChoiceOfReturn(of chosen: [Source]) {
        guard isOpenInFront else { return }
        departuresAnswered = foregroundGate.departures
        tellHeldBackFailures(exceptOf: chosen)
    }

    /// Tells why reads failed, except of sources that are being read or that the next return can still read. Those in
    /// `failed` are told all the same: a person who asked does not wait for a read that something else began.
    ///
    /// Waits while something is in the way of the alert. In a sheet the person can be correcting the address, and an
    /// alert that is up keeps the text and heading it opened with, whatever is written to `lastErrorMessage`.
    private func tellHeldBackFailures(exceptOf chosen: [Source] = [], evenOf failed: Set<String> = []) {
        guard lastErrorMessage == nil, !isModalInTheWay else { return }
        if !heldBackMessages.isEmpty {
            lastErrorMessage = heldBackMessages.joined(separator: "\n")
            heldBackMessages = []
            return
        }
        guard departuresAnswered == foregroundGate.departures else { return }
        let due = heldBackFailures.filter { id, _ in
            failed.contains(id) || activeReads[id] == nil && !chosen.contains { $0.id == id }
        }
        guard !due.isEmpty else { return }
        for (id, message) in due {
            noteNews(of: id)
            lastToldFailures[id] = (message, newsOfSources[id, default: 0])
        }
        lastErrorMessage = due.values.sorted().joined(separator: "\n")
    }

    /// Tells of failed reads, at once or when `tellHeldBackFailures` can.
    private func report(_ outcomes: [SourceOutcome]) {
        var failed: Set<String> = []
        for outcome in outcomes {
            // Two reads of a source at the same time fail alike.
            guard let message = outcome.message, !hasChanged(outcome.sourceID, since: outcome.changesBefore),
                  !wasToldMeanwhile(outcome)
            else {
                continue
            }
            if !outcome.wasLostInAnAbsence {
                noteNews(of: outcome.sourceID)
                failed.insert(outcome.sourceID)
            } else if outcome.newsBefore != newsOfSources[outcome.sourceID, default: 0] {
                continue
            }
            heldBackFailures[outcome.sourceID] = message
        }
        tellHeldBackFailures(evenOf: failed)
    }

    /// Whether the same message about the source was told since the read began. Another message, such as that of a
    /// wrong password, is news to the person.
    private func wasToldMeanwhile(_ outcome: SourceOutcome) -> Bool {
        guard let last = lastToldFailures[outcome.sourceID] else { return false }
        return last.news > outcome.newsBefore && last.message == outcome.message
    }

    /// Whether a read of the source was saved, or the source was edited or deleted, since `changesOfSources` had the
    /// number `changes`.
    private func hasChanged(_ sourceID: String, since changes: Int) -> Bool {
        changesOfSources[sourceID, default: 0] != changes
    }

    /// Call when a read of the source was saved. One of a Taiyaku source is always a full read, and the record of an
    /// OPDS source already has the time.
    private func noteSavedRead(of source: Source) {
        noteChange(of: source.id)
        if source.kind == .taiyaku { taiyakuSyncDates[source.id] = .now }
    }

    /// Call when a read of the source was saved, and when it is edited or deleted.
    private func noteChange(of sourceID: String) {
        changesOfSources[sourceID, default: 0] += 1
        noteNews(of: sourceID)
    }

    /// Drops the message held back for the source.
    private func noteNews(of sourceID: String) {
        newsOfSources[sourceID, default: 0] += 1
        heldBackFailures[sourceID] = nil
    }

    /// Whether a read is under way that a return can rely on. An OPDS read goes on after an absence, but a Taiyaku read
    /// from before the gate last closed has probably lost its connection.
    private func hasReliableRead(of source: Source) -> Bool {
        source.kind == .opds
            ? activeOPDSRefreshes[source.id] != nil
            : activeReads[source.id]?.contains(foregroundGate.departures) == true
    }

    /// Not in `activeRefreshAll`, because whoever asks for all sources meanwhile joins that, and would wait for these
    /// before the others are read.
    private func refreshSeparately(_ sources: [Source], now: Date) async {
        guard !sources.isEmpty else { return }
        beginRefresh()
        defer {
            endRefresh()
            bumpCoverRefreshToken()
        }
        let departures = foregroundGate.departures
        guard await refreshTogether(sources, timestamp: now) > 0 else { return }
        noteRefresh(at: refreshDate(startedAt: now, departures: departures))
    }

    /// Keeps the later time that another refresh has noted by now. One from the future means that the clock was set back.
    private func noteRefresh(at date: Date) {
        if let last = lastAutoRefreshDate, last > date, last <= Date() { return }
        lastAutoRefreshDate = date
    }

    /// The time to note for a refresh: when it began, or when the gate last opened if it closed during the refresh.
    /// What was read after a long wait would otherwise be due again at once.
    private func refreshDate(startedAt date: Date, departures: Int) -> Date {
        foregroundGate.departures == departures ? date : max(date, foregroundGate.lastReturnDate)
    }

    /// Only the refresh of a return, for tests. The app goes through `handleForegroundActivation`.
    func refreshOnForegroundIfNeeded(now: Date = Date()) async {
        isInFront = true
        foregroundGate.open(at: now)
        await refreshIfNeeded(now: now)
    }

    /// Does nothing when the app has left again between the return and the task of its activation: the next return does
    /// it, also while that activation is still under way. One that waited from here would note the time from before the
    /// absence.
    private func refreshIfNeeded(now: Date) async {
        guard isOpenInFront else {
            activeForegroundActivation?.skippedRefresh = true
            return
        }
        guard !refreshableSources.isEmpty else {
            // Also with nothing to read, because a failure of the first source added after this would not be told.
            noteChoiceOfReturn(of: [])
            return
        }
        let departures = foregroundGate.departures
        if isCoolingDown(at: now, since: lastAutoRefreshDate) {
            async let directions: Void = syncReadingDirections()
            async let firstReads: Void = refreshUnfinishedFirstReads(now: now)
            await refreshInterruptedSources(startedAt: now, departures: departures)
            // That can have joined a refresh of all, which reads no source twice.
            await refreshInterruptedSources(startedAt: now, departures: departures)
            _ = await (directions, firstReads)
        } else {
            // The refresh below joins this one, which can have read the Taiyaku sources before the app left.
            let earlier = activeRefreshAll
            if let earlier, earlier.isOnlyInterrupted, earlier.departures == departures {
                // The refresh of an earlier return can begin it just before this one, which then reads what it reads.
                noteChoiceOfReturn(of: sources.filter { interruptedOPDSRefreshes.contains($0.id) })
            }
            async let taiyakuRefresh: Void = refreshTaiyakuSources(beside: earlier, now: now)
            await refreshAllSources(reportErrors: false, timestamp: now)
            await refreshInterruptedSources(startedAt: now, departures: departures)
            await taiyakuRefresh
        }
    }

    /// Does the refreshes again that could not be saved while the app was away, because they said nothing.
    private func refreshInterruptedSources(startedAt date: Date, departures: Int) async {
        guard isOpenInFront, !interruptedOPDSRefreshes.isEmpty else { return }
        let timestamp = refreshDate(startedAt: date, departures: departures)
        await refreshAllSources(reportErrors: false, timestamp: timestamp, onlyInterrupted: true)
    }

    /// Call when the app leaves the foreground. The system soon suspends it there and drops its connections, unless a
    /// background task runs. While one does, the refresh goes on through the open gate, but the spinner of a pull has to
    /// close all the same.
    public func didEnterBackground() {
        isInFront = false
        if backgroundRefresh.isRunning {
            lastLeaveWithTask = Date()
            foregroundGate.endWaitsForDeparture()
        } else {
            foregroundGate.close()
        }
        downloadManager.handleDidEnterBackground()
    }

    private func refreshAllSources(reportErrors: Bool, timestamp: Date, onlyInterrupted: Bool = false) async {
        if reportErrors {
            noteRequest(for: refreshableSources.filter { $0.kind == .opds })
        }
        let refresh: ActiveRefresh
        if let existing = activeRefreshAll {
            refresh = existing
            if reportErrors {
                shouldReportActiveRefreshAllErrors = true
                // One that is being read again shares that read, so that whoever asks waits for it too.
                let cancelled = sources.filter {
                    leftOutOfRefreshAll.contains($0.id) || endingOPDSRefreshes[$0.id] != nil
                        || opdsRefreshRecords[$0.id]?.cancelledAt != nil
                }
                // Also those cancelled before it began, which it would otherwise read a second time.
                leftOutOfRefreshAll.formUnion(cancelled.map(\.id))
                let rotated = sources.filter { rotatedInRefreshAll.contains($0.id) && !cancelled.contains($0) }
                leftBesideRefreshAll.formUnion((cancelled + rotated).map(\.id))
                await refreshSeparately(cancelled + rotated, now: timestamp)
            }
        } else {
            shouldReportActiveRefreshAllErrors = reportErrors
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                defer {
                    self.activeRefreshAll = nil
                    self.shouldReportActiveRefreshAllErrors = false
                    // Someone can have asked since for a source that the run had already read, or that was added after
                    // it began. The run does not read it for them, and it would count as asked for in its next refresh.
                    self.opdsRefreshesAskedFor.formIntersection(
                        Set(self.activeOPDSRefreshes.keys).union(self.endingOPDSRefreshes.keys)
                            .union(self.interruptedOPDSRefreshes)
                            // A read beside the run may be about to begin.
                            .union(self.leftOutOfRefreshAll).union(self.rotatedInRefreshAll)
                    )
                    self.leftOutOfRefreshAll = []
                    self.rotatedInRefreshAll = []
                    self.leftInRefreshAll = []
                }
                await self.runRefreshAllSources(timestamp: timestamp, onlyInterrupted: onlyInterrupted)
            }
            refresh = ActiveRefresh(
                task: task, startDate: timestamp, departures: foregroundGate.departuresInFront,
                isOnlyInterrupted: onlyInterrupted
            )
            activeRefreshAll = refresh
            leftInRefreshAll = Set(sources.map(\.id))
        }
        await refresh.task.value
    }

    private func runRefreshAllSources(timestamp: Date, onlyInterrupted: Bool) async {
        beginRefresh()
        defer {
            endRefresh()
            bumpCoverRefreshToken()
        }

        var waitingSources = refreshableSources
        // Before the check below, because the last source can be deleted between the return and here.
        if !onlyInterrupted { noteChoiceOfReturn(of: waitingSources) }
        guard !waitingSources.isEmpty else {
            reloadFromStore()
            return
        }

        let departures = foregroundGate.departures
        var failures: [SourceOutcome] = []
        var lostReads: [SourceOutcome] = []
        var succeededCount = 0

        // By itself the run chooses once, and passes over a source that is being read, which would hold up whoever
        // joins it. Later that source would seem due again: a read or a cancel meanwhile is noted with a time after
        // that of the run, as if the clock had been set back. The pass for the interrupted sources looks at them each
        // time.
        var canChoose = true

        // A person can ask for a refresh while one runs by itself, and then also wants the sources it passed over,
        // because they were not due or were being read. Not those in `leftOutOfRefreshAll`, which are read beside the
        // run.
        while true {
            let dueSources = waitingSources.filter { source in
                guard !leftOutOfRefreshAll.contains(source.id) else { return false }
                return shouldReportActiveRefreshAllErrors
                    || (onlyInterrupted || canChoose && !hasReliableRead(of: source))
                    && isDueForRefresh(source, at: timestamp, onlyInterrupted: onlyInterrupted)
            }
            canChoose = false
            guard !dueSources.isEmpty else { break }
            waitingSources.removeAll { dueSources.contains($0) }

            succeededCount += await refreshTogether(dueSources, timestamp: timestamp) { failure in
                guard failure.wasLostInAnAbsence else {
                    failures.append(failure)
                    return
                }
                lostReads.append(failure)
                // Not only at the end, because another source can hold that up long after the return.
                if shouldReportActiveRefreshAllErrors { report([failure]) }
            }
        }

        if succeededCount > 0 {
            noteRefresh(at: refreshDate(startedAt: timestamp, departures: departures))
        }
        guard shouldReportActiveRefreshAllErrors else { return }
        // The end of a read here can have told a message held back from an earlier refresh. And the slowest source can end
        // minutes after another failed, whose password the person has corrected by then.
        let first = failures.first { !hasChanged($0.sourceID, since: $0.changesBefore) && !wasToldMeanwhile($0) }
        // Someone can have asked for the refresh after the others were lost. Those that were told since are not told again.
        report((first.map { [$0] } ?? []) + lostReads)
    }

    private func isDueForRefresh(_ source: Source, at now: Date, onlyInterrupted: Bool) -> Bool {
        if onlyInterrupted {
            return interruptedOPDSRefreshes.contains(source.id)
        }
        guard source.kind == .opds else { return true }
        // Its record does not say that it was cancelled before the read has ended.
        return endingOPDSRefreshes[source.id] == nil && opdsRefreshRecords[source.id]?.isDue(at: now) ?? true
    }

    /// Returns how many reads succeeded. The others with a message go to `didFail`, each as soon as it has ended.
    private func refreshTogether(
        _ sources: [Source], timestamp: Date, didFail: (SourceOutcome) -> Void = { _ in }
    ) async -> Int {
        var succeededCount = 0
        // They count as being read from here on, though a refresh can first wait for one from before an absence. A
        // message held back would otherwise be told between the two.
        let reads = sources.map(beginRead(of:))
        await withTaskGroup(of: SourceOutcome.self) { group in
            for (source, read) in zip(sources, reads) {
                group.addTask {
                    await self.refreshSingleSourceForGroup(source, read: read, timestamp: timestamp)
                }
            }

            for await outcome in group {
                if outcome.succeeded {
                    succeededCount += 1
                } else if outcome.message != nil {
                    didFail(outcome)
                }
            }
        }
        return succeededCount
    }

    private func refreshSingleSourceForGroup(
        _ source: Source, read: ActiveRead, timestamp: Date
    ) async -> SourceOutcome {
        // Not left to the group, which would do it only after the screens have heard of the new series.
        defer { endRead(read) }
        // Nothing comes between this and the look for a read that is under way.
        leftInRefreshAll.remove(source.id)
        leftBesideRefreshAll.remove(source.id)
        guard source.kind == .taiyaku else { return await tryToRefresh(source, timestamp: timestamp) }
        // A return can ask for one whose refresh from before the absence is still under way.
        if let earlier = activeTaiyakuRefreshes[source.id] {
            let isReliable = earlier.departures == foregroundGate.departuresInFront
            let outcome = await earlier.task.value
            // There is no message when it was saved, nor when an edit or a deletion overtook it, nor when it got its
            // answer after a later read. If it lost its connection beside a later read, the source is read once more
            // than needed.
            guard !isReliable, outcome.message != nil else { return outcome }
            // Whoever began it clears it too, but nothing says that they wake first, and it would be taken for the next
            // one here. Another who waited can have begun that already.
            if activeTaiyakuRefreshes[source.id]?.task == earlier.task {
                activeTaiyakuRefreshes[source.id] = nil
            }
        }
        let refresh = activeTaiyakuRefreshes[source.id] ?? ActiveTaiyakuRefresh(
            task: Task { await self.tryToRefresh(source, timestamp: timestamp) },
            departures: foregroundGate.departuresInFront
        )
        activeTaiyakuRefreshes[source.id] = refresh
        defer {
            if activeTaiyakuRefreshes[source.id]?.task == refresh.task {
                activeTaiyakuRefreshes[source.id] = nil
            }
        }
        return await refresh.task.value
    }

    private func tryToRefresh(_ source: Source, timestamp: Date) async -> SourceOutcome {
        await outcome(of: source) {
            try await refreshSourceInternal(source, timestamp: timestamp)
            // At once, because the screens now draw the source as one that has been read, and would call it empty.
            reloadFromStore()
            startNextVolumeRound(of: source)
        }
    }

    private func outcome(of source: Source, read: () async throws -> Void) async -> SourceOutcome {
        let departures = foregroundGate.departuresInFront
        let newsBefore = newsOfSources[source.id, default: 0]
        let changesBefore = changesOfSources[source.id, default: 0]
        var failure: (any Error)?
        do {
            try await read()
        } catch {
            failure = error
        }
        let told = failure.flatMap { Self.isCancellationError($0) || source.kind == .opds ? nil : $0 }
        return SourceOutcome(
            sourceID: source.id,
            succeeded: failure == nil,
            message: told.map { "\(source.name): \($0.localizedDescription)" },
            wasLostInAnAbsence: foregroundGate.departures != departures
                && told.map { OPDSCrawlGaps.isLostConnection($0) } == true,
            newsBefore: newsBefore,
            changesBefore: changesBefore
        )
    }

    /// Notes that a person waits for these OPDS sources. What is read of them already goes on to a full read if they want
    /// more than that.
    private func noteRequest(for sources: [Source], everything: Bool = false) {
        var dueByRequest: Set<String> = []
        for source in sources {
            let isFollowed = opdsReadsUnderWay[source.id]?.noteRequest(forEverything: everything) == true
            guard everything || isFollowed else { continue }
            if nextRead(of: source, wasAskedFor: false, at: .now) != .full { dueByRequest.insert(source.id) }
            // At once, because the full read can be cut off, also by the end of the app. Until one has counted, the next
            // refresh would leave out books again.
            noteFullReadIsDue(of: source)
        }
        opdsRefreshesAskedFor.formUnion(sources.map(\.id))
        // After the sources are asked for, because it holds none that is not.
        if !dueByRequest.isEmpty { fullReadsDueByRequest.formUnion(dueByRequest) }
    }

    /// Takes the mark of whoever asked for a source as a read of it ends, and returns whether somebody had. It stays for
    /// those whose refresh has not come to the source yet: they do not get this read, and without the mark theirs could be
    /// a rotation.
    private func takeRequest(for sourceID: String) -> Bool {
        let wasAskedFor = opdsRefreshesAskedFor.contains(sourceID)
        let isToCome = leftBesideRefreshAll.contains(sourceID)
            || shouldReportActiveRefreshAllErrors && leftInRefreshAll.contains(sourceID)
        if !isToCome { opdsRefreshesAskedFor.remove(sourceID) }
        return wasAskedFor
    }

    /// An OPDS source's failure is also in `refreshNotices`, and so is a refresh that got only part of it.
    ///
    /// `everything` is for an OPDS source, whose refresh can otherwise leave out what it takes for unchanged.
    public func refreshSource(_ source: Source, everything: Bool = false) async throws {
        // It would count as a refresh, and hold up the next one of the other sources. The call returns without a read, so
        // no caller may take its return for one.
        guard !source.browsesLive else { return }
        beginRefresh()
        defer {
            endRefresh()
            bumpCoverRefreshToken()
        }
        if source.kind == .opds {
            noteRequest(for: [source], everything: everything)
        }
        try await refreshSourceInternal(source, timestamp: Date())
        reloadFromStore()
        if source.kind != .local {
            lastAutoRefreshDate = Date()
        }
        startNextVolumeRound(of: source)
    }

    /// Asks a Taiyaku server for its list of works to go on with, and then for the volumes of the series where that and the
    /// device disagree, because a refresh reads only the list of series, and Continue Reading goes by the volumes. Call
    /// after the reload of the refresh, which shows the library before this begins.
    ///
    /// Returns at once: a server that does not answer would otherwise hold open a refresh that has all it came for.
    func startNextVolumeRound(of source: Source) {
        guard source.kind == .taiyaku else { return }
        let sourceID = source.id
        cancelNextVolumeRound(ofSourceID: sourceID)
        let id = UUID()
        nextVolumeRounds[sourceID] = id
        nextVolumeTasks[id] = Task {
            await askForNextVolumes(ofSourceID: sourceID)
            nextVolumeTasks[id] = nil
            if nextVolumeRounds[sourceID] == id { nextVolumeRounds[sourceID] = nil }
        }
    }

    /// The task stays in `nextVolumeTasks` until it has ended, because it still shows what it stored.
    private func cancelNextVolumeRound(ofSourceID sourceID: String) {
        guard let id = nextVolumeRounds.removeValue(forKey: sourceID) else { return }
        nextVolumeTasks[id]?.cancel()
    }

    /// A failure is not told: the card then shows what the device last knew.
    private func askForNextVolumes(ofSourceID sourceID: String) async {
        let revision = sourceRevision(for: sourceID)
        let list = await storeContinueList(ofSourceID: sourceID)
        guard !Task.isCancelled, sourceRevision(for: sourceID) == revision else { return }
        let store = catalogStore
        let openSeriesID = activeReaderSession?.volume.seriesID
        // Not on the main actor, because with many series read to the end it goes through all of them.
        let chosen = await Task.detached { () -> [Series]? in
            guard let list else {
                return try? store.seriesToAskForNextVolume(sourceID: sourceID, except: openSeriesID)
            }
            return try? store.seriesToAskAfterServerList(
                sourceID: sourceID, listReachesBackTo: CatalogStore.reach(ofServerList: list), except: openSeriesID
            )
        }.value ?? []
        let hasStoredAnswer = await withTaskGroup(of: Bool.self) { group in
            var waiting = chosen.makeIterator()
            func startNext() {
                // The rest is for the refresh that took the place of this one. After an edit, another server can have
                // another series under the same ID.
                guard !Task.isCancelled, let series = waiting.next() else { return }
                group.addTask {
                    // On a slow server, a series can be opened before its turn comes.
                    if await self.isInReader(series) { return false }
                    return await self.loadVolumesForNextVolume(of: series)
                }
            }
            for _ in 0..<TaiyakuClient.maxConcurrentScopeRequests {
                startNext()
            }
            var hasStoredAnswer = false
            while let isStored = await group.next() {
                if isStored { hasStoredAnswer = true }
                startNext()
            }
            return hasStoredAnswer
        }
        if hasStoredAnswer {
            reloadFromStore(preservingLibraryMembership: true)
        }
    }

    /// Fetches and stores what a server lists to go on with, and returns it as it came. Nil where there is no list to go
    /// by: the server gives none, which also takes the stored one away, or it could not be fetched or stored, or the source
    /// is no longer the one that was asked.
    private func storeContinueList(ofSourceID sourceID: String) async -> [ServerContinueCard]? {
        // A round can be replaced before it begins.
        guard !Task.isCancelled, let source = source(id: sourceID), let baseURL = source.baseURL else { return nil }
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        let revision = sourceRevision(for: sourceID)
        let sends = confirmedSends
        do {
            let list = try await client.fetchContinueList(sourceID: sourceID)
            guard !Task.isCancelled, sourceRevision(for: sourceID) == revision else { return nil }
            // Nothing may suspend from here to the end of the write, as in `reconcile`: a send confirmed in between would
            // be missing from the comparison, and no longer be among those that wait.
            let changed = confirmedSends.filter { sends[$0.key] != $0.value }.keys
            if try catalogStore.replaceServerContinue(list ?? [], sourceID: sourceID, changedVolumeIDs: Set(changed)) {
                reloadFromStore(preservingLibraryMembership: true)
            }
            return list
        } catch {
            return nil
        }
    }

    /// Asks the server for the volumes of a series that is read to the last one known here, whichever of them was read
    /// just now. Returns at once, and tells no failure: the next refresh asks again if the server lists more.
    private func askForNextVolume(inSeries seriesID: String?) {
        guard let seriesID,
              let series = series.first(where: { $0.id == seriesID }),
              source(id: series.sourceID)?.kind == .taiyaku,
              (try? catalogStore.nextVolume(inSeries: seriesID)) == .noneKnown
        else { return }
        let id = UUID()
        nextVolumeTasks[id] = Task {
            if await loadVolumesForNextVolume(of: series) {
                reloadFromStore(preservingLibraryMembership: true)
            }
            nextVolumeTasks[id] = nil
        }
    }

    private func isInReader(_ series: Series) -> Bool {
        activeReaderSession?.volume.seriesID == series.id
    }

    /// Returns whether an answer was stored, for the caller to reload.
    private func loadVolumesForNextVolume(of series: Series) async -> Bool {
        let revision = sourceRevision(for: series.sourceID)
        // The load of a library also stores which volumes that library has, without which a new one would not show there.
        // Where several hold the series, it would take one request for each.
        let holders = (try? catalogStore.libraryRemoteIDs(holdingSeriesID: series.id, sourceID: series.sourceID)) ?? []
        let library = holders.count == 1
            ? taiyakuLibraries.first { $0.sourceID == series.sourceID && holders.contains($0.remoteID) }
            : nil
        let isStored = await loadVolumesForNextVolume(of: series, in: library)
        // A volume that the library's answer lacks is gone from the server or in no library. Only an answer without a
        // library tells which, and its load removes what is gone. After an edit, the series can be another one.
        guard isStored, let library, !Task.isCancelled, sourceRevision(for: series.sourceID) == revision,
              !isInReader(series),
              (try? catalogStore.taiyakuLibraryLacksVolumes(of: series, libraryID: library.id)) == true
        else { return isStored }
        _ = await loadVolumesForNextVolume(of: series, in: nil)
        return true
    }

    private func loadVolumesForNextVolume(of series: Series, in library: TaiyakuLibrary?) async -> Bool {
        await runRefreshSeriesDetail(
            series: series,
            taiyakuLibraryID: library?.id,
            reportErrorsWhenCached: false,
            // Those from before a refresh have gone out with it, and one that still waits holds its own against the
            // answer.
            flushPendingMarks: false,
            sparesPlacesInReader: true,
            reloads: false
        )
    }

    /// Hydrates volumes and editions for a Taiyaku series on demand via `GET /api/library/series/{id}`
    /// (with optional `?library=N`), persisting them to SQLite off the main actor and reloading UI state.
    /// In a group, each of its libraries holding the series is asked.
    /// When `userInitiated` is `true` (pull-to-refresh), the refresh survives caller task cancellation
    /// and reports errors even when cached volumes already exist.
    public func refreshSeriesDetail(
        series: Series,
        taiyakuLibraryID: String? = nil,
        taiyakuGroupID: String? = nil,
        userInitiated: Bool = false
    ) async {
        defer {
            if userInitiated {
                bumpCoverRefreshToken()
            }
        }
        if userInitiated {
            await Task { @MainActor [weak self] in
                await self?.runRefreshSeriesDetail(
                    series: series,
                    taiyakuLibraryID: taiyakuLibraryID,
                    taiyakuGroupID: taiyakuGroupID,
                    reportErrorsWhenCached: true
                )
            }.value
        } else {
            await runRefreshSeriesDetail(
                series: series,
                taiyakuLibraryID: taiyakuLibraryID,
                taiyakuGroupID: taiyakuGroupID,
                reportErrorsWhenCached: false
            )
        }
    }

    /// Returns whether an answer was stored. Without `reloads` it neither draws the screens again nor tells a failure:
    /// the caller reloads, once for all the series it asks for, and nobody waits to hear of the failure. With
    /// `sparesPlacesInReader` the places of a series that is open in the reader by then stay as they are.
    @discardableResult
    private func runRefreshSeriesDetail(
        series: Series,
        taiyakuLibraryID: String?,
        taiyakuGroupID: String? = nil,
        reportErrorsWhenCached: Bool,
        flushPendingMarks: Bool = true,
        sparesPlacesInReader: Bool = false,
        reloads: Bool = true
    ) async -> Bool {
        guard let source = source(id: series.sourceID),
              source.kind == .taiyaku,
              let baseURL = source.baseURL,
              let remoteSeriesID = TaiyakuClient.remoteSeriesID(fromSeriesID: series.id, sourceID: source.id)
        else {
            return false
        }

        let resolvedLibraryID: String?
        let resolvedLibraryRemoteID: Int?
        if let taiyakuLibraryID {
            let matchedLibrary = taiyakuLibrary(id: taiyakuLibraryID)
                ?? (try? catalogStore.fetchTaiyakuLibraries(sourceID: source.id))?.first(where: { $0.id == taiyakuLibraryID })
            resolvedLibraryID = matchedLibrary?.id
            resolvedLibraryRemoteID = matchedLibrary?.remoteID
        } else {
            resolvedLibraryID = nil
            resolvedLibraryRemoteID = nil
        }
        let resolvedGroup = resolvedLibraryID == nil
            ? usableTaiyakuGroup(id: taiyakuGroupID, sourceID: source.id)
            : nil

        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        let revision = sourceRevision(for: source.id)
        let revisionsLock = sourceRevisions
        let sourceID = source.id
        let isStillCurrent: @Sendable () -> Bool = {
            revisionsLock.withLock { $0[sourceID] == revision }
        }

        do {
            if flushPendingMarks {
                await flushPendingLibraryMarks(forSourceID: source.id)
                guard isStillCurrent() else { return false }
            }
            let clearSeqFloors = (try? progressStore.fetchKnownClearSequences(forSourceID: source.id)) ?? [:]
            let sends = confirmedSends
            let volumes: [Volume]
            let clearedByVolumeID: [String: String]
            if let resolvedGroup {
                guard let loaded = try await loadSeries(
                    id: series.id,
                    remoteSeriesID: remoteSeriesID,
                    inGroup: resolvedGroup,
                    client: client,
                    isStillCurrent: isStillCurrent
                ) else {
                    return false
                }
                (volumes, clearedByVolumeID) = loaded
            } else {
                guard let hydrated = try await client.fetchSeriesVolumes(
                    sourceID: source.id,
                    remoteSeriesID: remoteSeriesID,
                    libraryRemoteID: resolvedLibraryRemoteID
                ), isStillCurrent() else {
                    return false
                }
                try await catalogStore.upsertSeriesDetailAsync(
                    sourceID: source.id,
                    series: hydrated.series,
                    volumes: hydrated.volumes,
                    editions: hydrated.editions,
                    taiyakuLibraryID: resolvedLibraryID,
                    shouldWrite: isStillCurrent
                )
                (volumes, clearedByVolumeID) = (hydrated.volumes, hydrated.clearedByVolumeID)
            }
            guard isStillCurrent() else {
                // The answer was stored before the edit, over the state of a mark that the server took meanwhile. A new
                // name leaves the older state, and no refresh need ask for a series that was marked unread.
                if keepingConfirmedSends(in: volumes, since: sends).count < volumes.count {
                    recalculateUnreadCount(forSeriesID: series.id)
                    if reloads { reloadFromStore(preservingLibraryMembership: true) }
                }
                return true
            }
            let settled: [Volume]
            if sparesPlacesInReader, isInReader(series) {
                _ = keepingConfirmedSends(in: volumes, since: sends)
                settled = []
            } else {
                settled = reconcile(
                    volumes, clearedByVolumeID: clearedByVolumeID, sourceID: source.id, sends: sends,
                    clearSeqFloors: clearSeqFloors
                )
            }
            let pendingSeriesIDs = (try? catalogStore.fetchSeriesIDsWithPendingLibraryMarks(sourceID: source.id)) ?? []
            let unsyncedVolumeIDs = Set(((try? progressStore.fetchUnsyncedStoredProgress()) ?? []).map(\.progress.volumeID))
            let hydratedVolumeIDs = Set(volumes.map(\.id))
            // The counts in the answer are as old as its read states.
            if settled.count < volumes.count || pendingSeriesIDs.contains(series.id)
                || !unsyncedVolumeIDs.isDisjoint(with: hydratedVolumeIDs)
            {
                recalculateUnreadCount(forSeriesID: series.id)
            } else if let resolvedGroup {
                // The full recount replaces the server's count for all libraries with an estimate while
                // a library holding the series has not loaded it, so it runs only when it has to. A
                // group's tile is counted from stored volumes, which are no older than the server's
                // count only where this load has just answered for them.
                try? catalogStore.recalculateGroupUnreadCounts(seriesID: series.id, groupID: resolvedGroup.id)
            }
            if reloads { reloadFromStore(preservingLibraryMembership: true) }
            return true
        } catch {
            guard reloads, !Self.isCancellationError(error), isStillCurrent() else { return false }
            if reportErrorsWhenCached {
                lastErrorMessage = "\(source.name): \(error.localizedDescription)"
                return false
            }
            let hasCachedVolumes = ((try? catalogStore.fetchVolumes(
                seriesID: series.id,
                taiyakuLibraryID: resolvedLibraryID,
                taiyakuGroupID: resolvedGroup?.id,
                includeEPUB: true
            )) ?? []).isEmpty == false
            if !hasCachedVolumes {
                lastErrorMessage = "\(source.name): \(error.localizedDescription)"
            }
            return false
        }
    }

    /// Brings the places and dates kept here in line with `volumes`, as a server has just answered and as they are stored,
    /// and returns those that it did that for. `sends` and `clearSeqFloors` are from before the request.
    ///
    /// Call once the answer is stored, and not before: a send can be confirmed while it is. Nothing may suspend in here,
    /// because one could then be confirmed after the comparison. The write itself holds the main actor while it waits for
    /// the database, and only the main actor confirms a send.
    private func reconcile(
        _ volumes: [Volume],
        clearedByVolumeID: [String: String],
        sourceID: String,
        sends: [String: Int],
        clearSeqFloors: [String: Int64]
    ) -> [Volume] {
        let settled = keepingConfirmedSends(in: volumes, since: sends)
        let delta = (try? progressStore.reconcileServerReadStates(
            settled.map { ($0.id, $0.serverReadState) }
        )) ?? ProgressStore.ReconciledProgressDelta()
        let clears = settled.compactMap { volume in
            clearedByVolumeID[volume.id].map { (volumeID: volume.id, clearID: $0) }
        }
        if !clears.isEmpty {
            try? progressStore.recordCatalogClears(clears, sourceID: sourceID, seqFloors: clearSeqFloors)
        }
        removeUnshownPositions(for: delta.deletedEditions)
        return settled
    }

    /// Keeps the marks and positions that were confirmed after `sends` was counted against a stored answer, which can be
    /// from before them, and returns the volumes that have none. The answer's "unread" would delete the place of another
    /// and forget when it was read here, which no later answer brings back.
    private func keepingConfirmedSends(in volumes: [Volume], since sends: [String: Int]) -> [Volume] {
        volumes.filter { volume in
            // An edit that cleared the read states has dropped the sends as well.
            guard let send = confirmedSends[volume.id], send != sends[volume.id] else { return true }
            // Only the read state says what was marked, and the answer has been stored over it. A position needs no such
            // thing, because its place goes before the read state, and the one taken last can be newer than a mark. A
            // newer mark that still waits has kept its own state.
            if let mark = confirmedMarks[volume.id], mark.send == send,
               (try? catalogStore.hasPendingLibraryMark(volumeID: volume.id)) == false
            {
                try? catalogStore.setServerReadState(mark.action == .read ? .finished : .unread, forVolumeID: volume.id)
            }
            return false
        }
    }

    private func beginRefresh() {
        activeRefreshCount += 1
        isRefreshing = activeRefreshCount > 0
    }

    private func endRefresh() {
        activeRefreshCount = max(0, activeRefreshCount - 1)
        isRefreshing = activeRefreshCount > 0
    }

    private func clearWorkDetailCache(for sourceID: String, knownVolumeIDs: Set<String> = []) {
        let matchedVolumeIDs = knownVolumeIDs.union(
            matchingVolumeIDs(forSourceID: sourceID, from: Array(workDetailCache.keys))
        ).union(
            matchingVolumeIDs(forSourceID: sourceID, from: Array(bookProgressRevisions.keys))
        )
        let workPrefix = "\(sourceID):work:"
        let volPrefix = "\(sourceID):vol:"
        workDetailCache = workDetailCache.filter { key, _ in
            !matchedVolumeIDs.contains(key) && !key.hasPrefix(workPrefix) && !key.hasPrefix(volPrefix)
        }
        bookProgressRevisions = bookProgressRevisions.filter { key, _ in
            !matchedVolumeIDs.contains(key) && !key.hasPrefix(workPrefix) && !key.hasPrefix(volPrefix)
        }
    }

    /// Refreshes a single source and surfaces any sync failure: an OPDS source's in `refreshNotices`,
    /// any other on `lastErrorMessage`.
    public func refreshSourceReportingError(_ source: Source) async {
        report([await outcome(of: source) { try await refreshSource(source) }])
    }

    /// Refreshes a single source for its row in Sources, which then says what came of that.
    func refreshForRow(of source: Source, everything: Bool = false) async {
        // Nothing is read, so the row must not get a result that says it was.
        guard !source.browsesLive else { return }
        let changesBefore = changesOfSources[source.id, default: 0]
        do {
            try await refreshSource(source, everything: everything)
            // The time that is stored. An OPDS refresh goes on after it to look for removed books, and with the time
            // from now the row would show an earlier one after the next launch.
            let result = lastSync(of: source) ?? .synced(.now)
            noteResult(refreshProblem(of: source) == nil ? result : nil, of: source)
        } catch {
            // After a later read was saved, the failure would stand over a source that was just read well.
            guard !Self.isCancellationError(error), !hasChanged(source.id, since: changesBefore) else { return }
            // The row already says what went wrong with an OPDS source.
            let result = source.kind == .opds ? nil : SourceResult.message("Sync failed: \(error.localizedDescription)")
            noteResult(result, of: source)
        }
    }

    /// Not while a cancelled read is still ending, or a new one waits for it: `cancelRefresh` then has nothing to do.
    func canCancelRefresh(of source: Source) -> Bool {
        source.kind == .opds && isRefreshing(source) && endingOPDSRefreshes[source.id] == nil
    }

    /// Whether a full read is under way or asked for already, so that asking for everything would read nothing more.
    func isReadingEverything(of source: Source) -> Bool {
        guard isRefreshing(source) else { return false }
        if let read = opdsReadsUnderWay[source.id], endingOPDSRefreshes[source.id] == nil {
            return read.endsWithEverything
        }
        // Before the read begins, or while a cancelled one is still ending, which gives nobody anything. Whoever has
        // asked by now waits for the read that follows.
        return opdsRefreshesAskedFor.contains(source.id) && nextRead(of: source, at: .now) == .full
    }

    /// Whether a full read is under way. Not one that was cancelled and is still ending, which gives nobody anything.
    func hasBegunFullRead(of source: Source) -> Bool {
        opdsReadsUnderWay[source.id]?.kind == .full && endingOPDSRefreshes[source.id] == nil
    }

    /// Cancels the refresh of an OPDS source, whoever asked for it, and leaves the source alone for a day unless a
    /// person asks. The read notes that itself as it ends, because it can have finished by now. A refresh that waits
    /// for an earlier cancelled one goes on.
    ///
    /// Returns whether there was a refresh to cancel. `canCancelRefresh` can still say so for a moment after the read has
    /// ended, or before it has begun.
    @discardableResult
    func cancelRefresh(of source: Source) -> Bool {
        guard let refresh = activeOPDSRefreshes[source.id] else { return false }
        // Before the removal, which can end the task.
        backgroundRefresh.noteCancel(of: source.id)
        activeOPDSRefreshes[source.id] = nil
        endingOPDSRefreshes[source.id] = EndingRefresh(task: refresh, cancelledAt: Date())
        opdsRefreshesAskedFor.remove(source.id)
        leftInRefreshAll.remove(source.id)
        leftBesideRefreshAll.remove(source.id)
        interruptedOPDSRefreshes.remove(source.id)
        cancelsOfSources[source.id, default: 0] += 1
        if activeRefreshAll != nil { leftOutOfRefreshAll.insert(source.id) }
        refresh.cancel()
        return true
    }

    /// Whether the catalog of a source is being read, whoever asked for that. A refresh that waits for the app counts.
    public func isRefreshing(_ source: Source) -> Bool {
        readProgress(of: source) != nil
    }

    public func sourcesBeingRead(in scope: LibraryScope) -> [Source] {
        sources(in: scope).filter(isRefreshing)
    }

    func readProgress(of source: Source) -> SourceReadProgress? {
        progressOfReads[source.id]
    }

    /// Every source that is being read, the one that has run longest first.
    var readsUnderWay: [(source: Source, progress: SourceReadProgress)] {
        sources.compactMap { source in readProgress(of: source).map { (source, $0) } }
            .sorted { $0.progress.startedAt < $1.progress.startedAt }
    }

    private func sources(in scope: LibraryScope) -> [Source] {
        sources.filter { source in
            switch scope {
            case .all: true
            case .taiyakuLibrary(let sourceID, _), .taiyakuGroup(let sourceID, _), .opdsLibrary(let sourceID, _),
                 .source(let sourceID):
                source.id == sourceID
            }
        }
    }

    /// What the person should know about the OPDS sources in `scope`, and has not closed. Nothing about one that is
    /// being read, because the read can change it.
    public func refreshNotices(for scope: LibraryScope) -> [SourceRefreshNotice] {
        sources(in: scope).compactMap { source in
            // The notice first, because the whole Library asks this, and would be drawn again for each read otherwise.
            guard opdsRefreshRecords[source.id]?.isNotice == true, !isRefreshing(source) else { return nil }
            return refreshProblem(of: source)
        }
    }

    /// Those of `notices` that VoiceOver has not said yet, or that a person has asked for again since. They count as
    /// said from here on. One that is not in `notices` stays unsaid until its scope is shown.
    func takeNoticesToAnnounce(of notices: [SourceRefreshNotice]) -> [SourceRefreshNotice] {
        let unsaid = notices.filter { unsaidNotices.contains($0.id) }
        unsaidNotices.subtract(unsaid.map(\.id))
        return unsaid
    }

    /// Stores what came of a refresh, and whether VoiceOver has to say it.
    private func setRefreshRecord(_ record: OPDSRefreshRecord, of source: Source, wasAskedFor: Bool) {
        let previous = refreshProblem(of: source)
        opdsRefreshRecords[source.id] = record
        let current = refreshProblem(of: source)
        if current == nil {
            unsaidNotices.remove(source.id)
        } else if wasAskedFor || current != previous {
            unsaidNotices.insert(source.id)
        }
    }

    /// What was wrong with the last refresh of an OPDS source, closed or not.
    func refreshProblem(of source: Source) -> SourceRefreshNotice? {
        opdsRefreshRecords[source.id]?.problem.map { SourceRefreshNotice(source: source, problem: $0) }
    }

    public func closeRefreshNotice(sourceID: String) {
        opdsRefreshRecords[sourceID]?.close()
    }

    /// Taken as a connection test begins, for `noteResult`.
    func connectionTestMark(of source: Source) -> Int {
        readsAndEdits[source.id, default: 0]
    }

    /// Puts what came of a refresh or connection test into the row of its source. `mark` is that of a connection test.
    func noteResult(_ result: SourceResult?, of source: Source, testedSince mark: Int? = nil) {
        // Another read is still under way, and it can change what is true of the source.
        guard !isRefreshing(source) else { return }
        // A read that overtook a test knows more, and a test from before an edit can have asked another address.
        guard mark == nil || mark == connectionTestMark(of: source) else { return }
        if let result {
            sourceResults[source.id] = result
        } else {
            dropResult(of: source.id)
        }
    }

    /// What the row of a source says came of its last refresh or connection test. Without either it says when the
    /// source was last refreshed well, whoever asked, and still after a new launch.
    func rowResult(of source: Source) -> SourceResult? {
        sourceResults[source.id] ?? (source.browsesLive ? .message("Browsed live") : lastSync(of: source))
    }

    /// When the source was last refreshed well, as it is stored.
    func lastSync(of source: Source) -> SourceResult? {
        switch source.kind {
        case .taiyaku: taiyakuSyncDates[source.id].map { .synced($0) }
        case .opds: opdsRefreshRecords[source.id]?.lastSync.map { .synced($0.endedAt, $0.extent) }
        case .local: nil
        }
    }

    private func dropResult(of sourceID: String) {
        // Looked up first, so that the screens do not hear of a change where there is none.
        if sourceResults[sourceID] != nil {
            sourceResults[sourceID] = nil
        }
    }

    /// What `endRead` needs to take the number of a read out of `activeReads`.
    private struct ActiveRead {
        let sourceID: String
        let revision: Int?
        let departures: Int?
    }

    /// Every read needs its `endRead`, however it ends.
    private func beginRead(of source: Source) -> ActiveRead {
        let read = ActiveRead(
            sourceID: source.id,
            revision: sourceRevision(for: source.id),
            departures: foregroundGate.departuresInFront
        )
        activeReads[source.id, default: []].append(read.departures)
        if progressOfReads[source.id] == nil {
            progressOfReads[source.id] = SourceReadProgress(source: source, startedAt: Date())
        }
        readsAndEdits[source.id, default: 0] += 1
        dropResult(of: source.id)
        return read
    }

    private func endRead(_ read: ActiveRead) {
        // After an edit the numbers are those of later reads.
        guard sourceRevision(for: read.sourceID) == read.revision,
              let index = activeReads[read.sourceID]?.firstIndex(of: read.departures)
        else {
            return
        }
        activeReads[read.sourceID]?.remove(at: index)
        if activeReads[read.sourceID]?.isEmpty == true {
            activeReads[read.sourceID] = nil
            tellHeldBackFailures()
        }
    }

    /// Throws `CancellationError` when the source is edited or deleted meanwhile, whatever else went wrong.
    private func refreshSourceInternal(_ source: Source, timestamp: Date) async throws {
        // The caller may hold the source as it was before an edit, with an address that the stored
        // credential is not for.
        guard let source = try catalogStore.fetchSources().first(where: { $0.id == source.id }) else {
            throw CancellationError()
        }
        guard !source.browsesLive else { return }
        // Not only a new one: an earlier version of the app noted nothing here, and a server that had no books can have
        // some now.
        if source.kind != .local, try !catalogStore.hasSeries(sourceID: source.id) {
            unfinishedFirstReads.insert(source.id)
        }
        let read = beginRead(of: source)
        defer { endRead(read) }
        do {
            try await fetchAndStoreCatalog(of: source, revision: read.revision, timestamp: timestamp)
            // After an edit the marker belongs to the read that follows it.
            try checkUnchanged(source, since: read.revision)
            unfinishedFirstReads.remove(source.id)
            noteSavedRead(of: source)
        } catch {
            try checkUnchanged(source, since: read.revision)
            throw error
        }
    }

    private func checkUnchanged(_ source: Source, since revision: Int?) throws {
        guard sourceRevision(for: source.id) == revision else { throw CancellationError() }
    }

    private func fetchAndStoreCatalog(
        of source: Source,
        revision: Int?,
        timestamp: Date,
        syncPendingFirst: Bool = true
    ) async throws {
        switch source.kind {
        case .taiyaku:
            guard let baseURL = source.baseURL else { throw AppEnvironmentError.invalidURL }
            clearWorkDetailCache(for: source.id)
            if syncPendingFirst {
                await syncPendingProgress(for: source.id)
            }
            // Also keeps the credential of the new address, which is the one stored now, from the old one.
            try checkUnchanged(source, since: revision)
            let writeTicket = nextTaiyakuCatalogTicket()
            let revisionsLock = sourceRevisions
            let orderLock = taiyakuCatalogWriteOrder
            let sourceID = source.id
            let canWrite: @Sendable () -> Bool = {
                guard revisionsLock.withLock({ $0[sourceID] == revision }) else {
                    return false
                }
                return orderLock.withLock { $0.latestCommitted[sourceID, default: 0] < writeTicket }
            }
            let claimCommit: @Sendable () -> Bool = {
                guard revisionsLock.withLock({ $0[sourceID] == revision }) else {
                    return false
                }
                return orderLock.withLock { state in
                    guard state.latestCommitted[sourceID, default: 0] < writeTicket else {
                        return false
                    }
                    state.latestCommitted[sourceID] = writeTicket
                    return true
                }
            }
            do {
                let client = TaiyakuClient(
                    baseURL: baseURL,
                    credentials: credentials(for: source)?.taiyakuCredentials,
                    session: customURLSession
                )
                let clearSeqFloors = (try? progressStore.fetchKnownClearSequences(forSourceID: source.id)) ?? [:]
                let arrangements = libraryArrangements
                let arrangementIsCurrent = arrangements.currentEpochCheck(forSourceID: source.id)
                let sends = confirmedSends
                let snapshot = try await client.fetchCatalogSnapshot(sourceID: source.id)
                try checkUnchanged(source, since: revision)
                try await catalogStore.upsertTaiyakuCatalog(
                    sourceID: source.id,
                    series: snapshot.series,
                    volumes: snapshot.volumes,
                    editions: snapshot.editions,
                    pruneMissing: true,
                    pruneVolumesOnlyForSeriesIDs: snapshot.prunableVolumeSeriesIDs,
                    libraries: snapshot.libraries,
                    seriesMemberships: snapshot.librarySeries,
                    volumeMemberships: snapshot.libraryVolumes,
                    pruneVolumeMembershipsForSeriesIDs: snapshot.prunableVolumeSeriesIDs,
                    groups: snapshot.groups,
                    groupSeries: snapshot.groupSeries,
                    arrangementIsCurrent: arrangementIsCurrent,
                    shouldWrite: canWrite,
                    beforeCommit: {
                        guard claimCommit() else { return false }
                        // With an older arrangement the write leaves the groups' series as they are.
                        if arrangementIsCurrent() { arrangements.noteRefreshedGroups(ofSourceID: sourceID) }
                        return true
                    }
                )
                try checkUnchanged(source, since: revision)
                if arrangementIsCurrent() {
                    // The snapshot had every group's series.
                    libraryArrangements.groupsAwaitingSeries[source.id] = nil
                }
                let settled = reconcile(
                    snapshot.volumes, clearedByVolumeID: snapshot.clearedByVolumeID, sourceID: source.id,
                    sends: sends, clearSeqFloors: clearSeqFloors
                )
                var seriesToRecalculate = (try? catalogStore.fetchSeriesIDsWithPendingLibraryMarks(sourceID: source.id)) ?? []
                let unsyncedVolumeIDs = Set(((try? progressStore.fetchUnsyncedStoredProgress()) ?? []).map(\.progress.volumeID))
                let settledVolumeIDs = Set(settled.map(\.id))
                for volume in snapshot.volumes
                    where unsyncedVolumeIDs.contains(volume.id) || !settledVolumeIDs.contains(volume.id)
                {
                    seriesToRecalculate.insert(volume.seriesID)
                }
                for seriesID in seriesToRecalculate {
                    // The round that follows a refresh finds a volume that arrived by the server's count.
                    try? catalogStore.recalculateUnreadCount(seriesID: seriesID, keepsVolumeCount: true)
                }
                try refreshSavedDownloadDirectionContexts(for: source)
            } catch {
                // Directions do not depend on the catalog, but after an edit they are for the refresh that follows it.
                try checkUnchanged(source, since: revision)
                if !Self.isCancellationError(error) {
                    await directionCoordinator.sync(source: source)
                }
                throw error
            }
            await directionCoordinator.sync(source: source)

        case .opds:
            // In a loop, because another who waited can go on first, and the read they begin can be cancelled as well.
            while let ending = endingOPDSRefreshes[source.id] {
                _ = await ending.task.result
                noteEnd(ofCancelled: ending.task, of: source.id)
            }
            try checkUnchanged(source, since: revision)
            // Looked up here, because when the crawl begins or reports, an edit can have put another in its place.
            let progress = readProgress(of: source)
            // A crawl can take thousands of requests, and one that began earlier would undo a later one.
            let refresh = activeOPDSRefreshes[source.id] ?? Task {
                try await self.crawlAndStoreCatalog(
                    of: source, revision: revision, timestamp: timestamp, progress: progress
                )
            }
            activeOPDSRefreshes[source.id] = refresh
            defer { noteEnd(ofCancelled: refresh, of: source.id) }
            try await refresh.value

        case .local:
            break
        }
    }

    /// Whoever sees the end first calls this. The entry can be that of a later read by then.
    private func noteEnd(ofCancelled refresh: Task<Void, any Error>, of sourceID: String) {
        if endingOPDSRefreshes[sourceID]?.task == refresh {
            endingOPDSRefreshes[sourceID] = nil
        }
    }

    private func refreshSavedDownloadDirectionContexts(for source: Source) throws {
        let identity = DirectionIdentity(catalogStore: catalogStore)
        let persisted = try downloadStore.fetchAll().filter { $0.sourceID == source.id }
        guard !persisted.isEmpty else { return }

        var updates: [(sourceID: String, volumeID: String, editionKey: String, directionContext: DirectionContext)] = []
        for record in persisted {
            guard let resolved = identity.authoritativeCatalogContext(for: record, source: source),
                  resolved != record.directionContext
            else {
                continue
            }
            updates.append((
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey,
                directionContext: resolved
            ))
        }
        guard !updates.isEmpty else { return }
        try downloadManager.updateDirectionContexts(updates)
    }

    /// Runs in the source's entry of `activeOPDSRefreshes`, which is cancelled when the source changes or a person asks
    /// for that. `revision` is that of the source when the entry was made.
    ///
    /// Takes the entry away itself. Whoever waits for it goes on only later, and somebody who asks for the source before
    /// that would join a refresh that reads nothing any more.
    private func crawlAndStoreCatalog(
        of source: Source, revision: Int?, timestamp: Date, progress: SourceReadProgress?
    ) async throws {
        // The source can have been edited or deleted before this began, and then nothing takes the entry below away again.
        try checkUnchanged(source, since: revision)
        let read = OPDSReadUnderWay(kind: nextRead(of: source, at: timestamp))
        opdsReadsUnderWay[source.id] = read
        defer {
            // An edit has taken the entries away, and they can be those of the read that follows it.
            if sourceRevision(for: source.id) == revision { endOPDSRead(read, of: source.id) }
        }
        let departures = foregroundGate.departures
        try await carryOut(read, of: source, revision: revision, timestamp: timestamp, progress: progress)
        if read.isFollowedByFullRead {
            // Nobody else shows what was stored until the full read has ended, which can take long and can be cancelled.
            reloadFromStore()
            read.beginFullRead()
            updateBackgroundRefresh()
            try await carryOut(
                read, of: source, revision: revision,
                // An absence can lie in the first part. With a time from before it the source would be due again at once.
                timestamp: refreshDate(startedAt: timestamp, departures: departures), progress: progress
            )
        }
        if read.kind != .rotation { rotatedInRefreshAll.remove(source.id) }
    }

    private func endOPDSRead(_ read: OPDSReadUnderWay, of sourceID: String) {
        opdsReadsUnderWay[sourceID] = nil
        if read.kind == .rotation, activeRefreshAll != nil { rotatedInRefreshAll.insert(sourceID) }
        // A cancelled one has no entry any more, and who asks for the source then waits for the read that follows.
        guard activeOPDSRefreshes.removeValue(forKey: sourceID) != nil else { return }
        // A refresh that is to be done again still has whoever asked waiting.
        if !interruptedOPDSRefreshes.contains(sourceID) { _ = takeRequest(for: sourceID) }
    }

    /// Crawls a catalog for what `read` says, and stores what that found.
    ///
    /// A refresh whose save failed counts as cancelled too, if the foreground gate was closed when the save began or
    /// closed during it.
    private func carryOut(
        _ read: OPDSReadUnderWay, of source: Source, revision: Int?, timestamp: Date, progress: SourceReadProgress?
    ) async throws {
        progress?.noteCrawl()
        let listCount = backgroundRefresh.beginCount(of: source.id)
        // What this read misses was missed at this time at the earliest.
        let beganAt = clockOfGoneBooks()
        let departures = foregroundGate.departures
        // Taken before this refresh saves anything, because it is about the state that the refresh began with. Without a
        // record the marker tells: a save that was cut off can leave series and no record. A source without series has
        // the marker as well.
        let isFirstRead = opdsRefreshRecords[source.id]?.isOnFirstRead ?? unfinishedFirstReads.contains(source.id)
        if opdsRefreshRecords[source.id]?.cancelledAt != nil {
            opdsRefreshRecords[source.id]?.noteReadAfterCancel()
        }
        let batches = makeFirstReadBatches(of: source)
        firstReadBatches[source.id] = batches
        defer {
            // After an edit the entry can be that of the read that follows it.
            if firstReadBatches[source.id] === batches { firstReadBatches[source.id] = nil }
        }
        var feedCount: Int?
        /// The `departuresInFront` of the gate when the save began.
        var departuresAtSave: Int?
        do {
            guard let baseURL = source.baseURL else { throw AppEnvironmentError.invalidURL }
            var index = try await readCatalog(of: source, by: read) { [self] plan in
                try await FirstReadBatches.read(with: batches) { seriesFinished -> OPDSLibraryIndex in
                    try await makeOPDSAdapter().buildLibraryIndex(
                        rootURL: baseURL,
                        sourceID: source.id,
                        authHeader: authHeader(for: source),
                        reading: plan,
                        awaitForeground: { [foregroundGate] in try await foregroundGate.wait() },
                        reportProgress: { progress?.report($0) },
                        listsRead: { listCount.note($0) },
                        seriesFinished: seriesFinished,
                        // Weak, so that this closure is not what keeps the environment.
                        libraryToReadFirst: { [weak self] in await self?.libraryToReadFirst(ofSourceID: source.id) }
                    )
                }
            }
            progress?.noteSaving()
            feedCount = index.feedCount
            departuresAtSave = foregroundGate.departuresInFront
            if read.kind == .full, index.gaps.hidesNothing, index.volumes.isEmpty {
                index.gaps.foundNothing = try catalogStore.hasSeries(sourceID: source.id)
            }
            // The source may be gone by now, and its addresses with it.
            try Task.checkCancellation()
            if let search = index.search, sourceRevision(for: source.id) == revision {
                opdsSearchSupport[source.id] = search
            }
            if !index.volumes.isEmpty {
                // Before they are stored, because that can end halfway. The books of a partial crawl are under this
                // address as well.
                noteAddress(baseURL, ofSourceID: source.id)
            }
            let signalsBefore = opdsRefreshRecords[source.id]?.signals ?? OPDSRefreshSignals()
            index.dropDatesOfTheRequest(lastKnown: signalsBefore.datesAreOfTheRequest)
            var evidence = OPDSRefreshSignals.Read(
                index: index,
                stored: try await catalogStore.opdsEntries(sourceID: source.id),
                ids: try await catalogStore.opdsVolumeIDs(listedAs: index.volumes.map(\.id)),
                firstSeen: try await catalogStore.opdsVolumesFirstSeen(sourceID: source.id),
                isFull: index.hasReadAllLists,
                startedAt: timestamp
            )
            let signalsBeforeTheSave = await signalsBefore.noting(evidence)
            try Task.checkCancellation()
            noteLostSignals(of: source, since: signalsBefore, after: signalsBeforeTheSave)
            let presentAddress = Self.serverAndPath(of: baseURL)
            let pendingMove = pendingServerMove(ofSourceID: source.id)
            var stored = try await catalogStore.addCrawled(
                series: index.series,
                volumes: index.volumes,
                sourceID: source.id,
                isComplete: index.isComplete,
                partial: index.partial,
                servers: index.servers,
                formerAddresses: (formerAddresses[source.id] ?? []).filter { $0 != presentAddress }
                    .compactMap(URL.init(string:)),
                serversBeforeMove: pendingMove?.servers,
                serverMoveIsConfirmed: pendingMove?.isConfirmed ?? false,
                libraries: index.libraries,
                seriesLibraryIDs: index.seriesLibraryIDs,
                seriesDidMove: { [weak self] in
                    // The screens would look for the series, and for their directions, under the IDs from before.
                    self?.reloadFromStore()
                }
            )
            try Task.checkCancellation()
            if let pendingMove {
                if index.isComplete {
                    clearServerMove(ofSourceID: source.id)
                } else if stored.recognisedExistingBook, !pendingMove.isConfirmed {
                    setPendingServerMove(
                        PendingServerMove(servers: pendingMove.servers, isConfirmed: true),
                        ofSourceID: source.id
                    )
                }
            }
            let joins = try await join(stored.duplicates, of: source)
            stored.note(joins)
            joins.forEach { evidence.note($0) }
            try await moveDownloads(of: stored.volumeIDs, in: source)
            evidence.ids = stored.idsByListing
            // Ahead of the entries, because with them the books are noted as seen, and a save that is cut off there would
            // leave the signals without what they show. A loss can be missing above: the books that moved look new there, and
            // lead on to a later page of the newest books, where a new one stands.
            let signals = await signalsBefore.noting(evidence)
            let facts = await (opdsRefreshRecords[source.id]?.server ?? OPDSServerFacts()).noting(index)
            try Task.checkCancellation()
            noteLostSignals(of: source, since: signalsBefore, after: signals)
            let missingVolumeIDs = try await catalogStore.missingVolumeIDs(
                sourceID: source.id,
                foundVolumeIDs: stored.volumeIDs
            )
            let notedAsGone = index.isComplete
                ? try await catalogStore.opdsVolumesNotedAsGone(sourceID: source.id, anHourBefore: beganAt) : []
            try Task.checkCancellation()
            var record = opdsRefreshRecords[source.id] ?? OPDSRefreshRecord()
            let goneVolumeIDs = record.noteMissing(
                missingVolumeIDs, isComplete: index.isComplete, notedAsGone: notedAsGone
            )
            if index.isComplete {
                try catalogStore.finishCompleteCrawl(
                    sourceID: source.id,
                    goneVolumeIDs: goneVolumeIDs,
                    openVolumeIDs: volumeIDsInReader,
                    crawledLibraryIDs: Set(index.libraries.map(\.id)),
                    crawledSeriesIDs: Set(index.series.map(\.id))
                )
            }
            if read.kind.goesByNewestBooks {
                // Before the entries, because with them the books are noted as found one series after the other. Such a book can
                // hide an older one of a series that the save does not reach, or whose own entry could not be read.
                record.newBooksCanHide = true
            }
            // At once, because the refresh can still be cancelled or fail. A book that it found would otherwise stay among
            // those missed, and go the next time that it is missed. No edit can have come since the check above. Without a
            // record nothing was missed before, and a new one would say that the source is not on its first read.
            if let before = opdsRefreshRecords[source.id], before != record {
                opdsRefreshRecords[source.id] = record
                // The next read can have another number of lists now.
                updateBackgroundRefresh()
            }
            // Last of what goes into the database, because an entry promises that the library has the books of its series.
            // While it waits nobody can close a notice of the source, which would be lost with `record`: a refresh hides
            // them.
            try await catalogStore.storeOPDSReadings(
                index.readings,
                unchanged: index.unchanged,
                otherVolumeIDs: index.readings.reduce(into: Set(index.volumes.map(\.id))) { $0.subtract($1.volumeIDs) },
                ids: stored.idsByListing,
                sourceID: source.id,
                isFull: evidence.isFull,
                at: evidence.startedAt
            )
            // After an edit the evidence is about the address from before.
            try Task.checkCancellation()
            if read.kind.goesByNewestBooks, index.hasDealtWithNewBooks { record.newBooksCanHide = nil }
            // It can have become due during the save.
            record.needsFullRead = opdsRefreshRecords[source.id]?.needsFullRead
            record.noteSignals(signals)
            record.noteServer(facts)
            try refreshSavedDownloadDirectionContexts(for: source)
            // Whoever asked still waits for the full read that follows, and hears of that one. The mark stays in any case until
            // the refresh has ended, because it keeps the app at work.
            let wasAskedFor = !read.isFollowedByFullRead && opdsRefreshesAskedFor.contains(source.id)
            let date = refreshDate(startedAt: timestamp, departures: departures)
            record.note(index, after: read.kind, isFirstRead: isFirstRead, startedAt: date, wasAskedFor: wasAskedFor)
            setRefreshRecord(record, of: source, wasAskedFor: wasAskedFor)
            interruptedOPDSRefreshes.remove(source.id)
            // Last, because the refresh is good without it.
            try await lookForGoneBooks(
                of: source, after: read, index: index, foundVolumeIDs: stored.volumeIDs
            ) { [listCount] done, left in
                progress?.reportCheck(requestsDone: done)
                listCount.noteCheck(done: done, left: left)
            }
        } catch {
            // After an edit the entry can be that of a later read.
            let cancel = sourceRevision(for: source.id) == revision ? endingOPDSRefreshes[source.id] : nil
            if cancel != nil, feedCount != nil {
                // What the save stored before it was cancelled stays. Unlike a batch it can take a series out of a
                // library, so an open search has to run again.
                reloadFromStore()
            } else if batches?.hasUnshownSeries == true {
                // Nothing else reloads Library for certain after a read that failed or was cut off.
                reloadFromStore(preservingLibraryMembership: true)
            }
            if let cancel {
                // Not through `setRefreshRecord`: an earlier notice comes back as it was, and is no news. And who asked
                // for the source is left alone, because that can be for the refresh that waits for this one.
                var record = opdsRefreshRecords[source.id] ?? OPDSRefreshRecord()
                record.noteCancel(at: cancel.cancelledAt, isFirstRead: isFirstRead)
                opdsRefreshRecords[source.id] = record
                throw CancellationError()
            }
            guard !Self.isCancellationError(error), !Task.isCancelled else { throw CancellationError() }
            if feedCount != nil, foregroundGate.departures != departuresAtSave {
                interruptedOPDSRefreshes.insert(source.id)
                // A task can have begun since the save did, and nothing was saved under it.
                backgroundRefresh.noteFailure(of: source.id)
                throw CancellationError()
            }
            let wasAskedFor = takeRequest(for: source.id)
            let date = refreshDate(startedAt: timestamp, departures: departures)
            var record = opdsRefreshRecords[source.id] ?? OPDSRefreshRecord()
            record.note(
                error,
                after: read.kind,
                feedCount: feedCount,
                isFirstRead: isFirstRead,
                hasSeries: try? catalogStore.hasSeries(sourceID: source.id),
                startedAt: date,
                wasAskedFor: wasAskedFor
            )
            setRefreshRecord(record, of: source, wasAskedFor: wasAskedFor)
            backgroundRefresh.noteFailure(of: source.id)
            interruptedOPDSRefreshes.remove(source.id)
            throw error
        }
    }

    /// Asks the server for the books that a read of what changed did not find where they were, and notes those that are gone.
    /// Takes those away that were gone an hour before too, but only if the read has seen each series that such a book can
    /// have moved to. A server can give a book that moved another address, and then the one from before is gone. After other
    /// reads the next full read takes them away.
    ///
    /// Throws only when the refresh is cancelled. If anything else goes wrong, the books stay for a later refresh.
    private func lookForGoneBooks(
        of source: Source, after read: OPDSReadUnderWay, index: OPDSLibraryIndex, foundVolumeIDs: Set<String>,
        report: @escaping @Sendable (_ done: Int, _ left: Int) -> Void
    ) async throws {
        // A list that was missed can have such a book.
        guard let crawl = index.partial, index.gaps.failedFeeds == 0, !read.isFollowedByFullRead else { return }
        do {
            let gone = try await read.unlessAllIsAskedFor { [self] () -> [String] in
                let books = try await OPDSGoneBooks.find(
                    missingFrom: crawl, foundVolumeIDs: foundVolumeIDs, sourceID: source.id,
                    authHeader: authHeader(for: source), catalogStore: catalogStore
                )
                try Task.checkCancellation()
                if books.areTooMany { noteTooManyGoneBooks(of: source) }
                guard !books.isEmpty, !books.areTooMany else { return [] }
                // The person need not wait for a slow server to see what the refresh found.
                reloadFromStore()
                report(0, books.count)
                let check = OPDSPresenceCheck(
                    adapter: makeOPDSAdapter(), authHeader: authHeader(for: source),
                    awaitForeground: { [foregroundGate] in try await foregroundGate.wait() }
                )
                return try await books.ask(
                    by: check, sourceID: source.id, catalogStore: catalogStore, now: clockOfGoneBooks, report: report
                )
            }
            // Not after an entry that could not be read either: it can be that of the book in its new place.
            guard let gone, !gone.isEmpty, read.kind.findsMovedBooks, index.gaps.hidesNothing else { return }
            try catalogStore.finishCompleteCrawl(sourceID: source.id, goneVolumeIDs: gone, openVolumeIDs: volumeIDsInReader)
        } catch {
            try Task.checkCancellation()
            let details = error as NSError
            OPDSGoneBooks.log.error("""
                The look for removed books failed: \(details.domain, privacy: .public) \(details.code, privacy: .public)
                """)
        }
    }

    private func noteTooManyGoneBooks(of source: Source) {
        guard opdsRefreshRecords[source.id]?.fullReadIsForGoneBooks != true else { return }
        opdsRefreshRecords[source.id]?.fullReadIsForGoneBooks = true
        noteFullReadIsDue(of: source)
    }

    /// What the next refresh of an OPDS source reads.
    private func nextRead(of source: Source, at date: Date) -> OPDSReadKind {
        nextRead(of: source, wasAskedFor: opdsRefreshesAskedFor.contains(source.id), at: date)
    }

    private func nextRead(of source: Source, wasAskedFor: Bool, at date: Date) -> OPDSReadKind {
        guard let record = opdsRefreshRecords[source.id] else { return .full }
        return record.nextRead(
            wasAskedFor: wasAskedFor,
            // Its series are put in Library in batches as they are read. And one that has lost its series can have
            // entries that would keep them out.
            wantsEverything: unfinishedFirstReads.contains(source.id),
            now: date
        )
    }

    /// Until a full read has counted, every refresh of the source is one.
    func noteFullReadIsDue(of source: Source) {
        opdsRefreshRecords[source.id]?.needsFullRead = true
        // It has another number of lists to come.
        updateBackgroundRefresh()
    }

    /// Crawls a catalog for what `read` says, and for everything after that if it could not tell what changed or a person
    /// asked for more. `read` is then a full one, also when this throws.
    private func readCatalog(
        of source: Source, by read: OPDSReadUnderWay,
        crawl: @escaping @MainActor (OPDSReadingPlan) async throws -> OPDSLibraryIndex
    ) async throws -> OPDSLibraryIndex {
        if read.kind != .full {
            let index = try await read.readChanges { [self, kind = read.kind] in
                let index = try await crawl(OPDSReadingPlan.plan(
                    for: kind,
                    signals: opdsRefreshRecords[source.id]?.signals ?? OPDSRefreshSignals(),
                    stored: catalogStore.opdsEntries(sourceID: source.id),
                    foundVolumeIDs: catalogStore.opdsListingsOfFoundVolumes(sourceID: source.id)
                ))
                read.hasFoundNewBooks = index.listsNewBooks
                guard index.tellsWhatChanged,
                      try await !catalogStore.findsNewServer(among: index.volumes, sourceID: source.id)
                else { return nil }
                return index
            }
            if let index { return index }
            if read.hasFoundNewBooks {
                opdsRefreshRecords[source.id]?.noteCouldTell()
            } else if !read.isFollowedByFullRead {
                // One that a person ended by asking for everything might have told.
                opdsRefreshRecords[source.id]?.noteCouldNotTell()
            }
            read.beginFullRead()
            // At once, so that the full read is still due if it is cut off.
            noteFullReadIsDue(of: source)
        }
        // Looked up first, because the screens would hear of a change also where there is no record to change.
        if opdsRefreshRecords[source.id] != nil { opdsRefreshRecords[source.id]?.noteFullReadBegins() }
        return try await crawl(.everything)
    }

    /// Saves the signals that a read has lost, before its books and again before its entries are stored, so that a save that
    /// is cut off can only cost time. What the read has gained is left for the end, when all of it is stored.
    private func noteLostSignals(
        of source: Source, since before: OPDSRefreshSignals, after: OPDSRefreshSignals
    ) {
        let withLosses = before.withLosses(of: after)
        guard withLosses != before else { return }
        // Not in a record made here: a source without one has nothing proven, and a new record would say that it is not on
        // its first read.
        opdsRefreshRecords[source.id]?.noteSignals(withLosses)
        // The reads by dates or counts did not look at the newest books. Those that they stored can hide older ones of a series
        // whose date or count stood still.
        if let last = before.best, !OPDSReadKind.quick(last).goesByNewestBooks,
           let next = withLosses.best, OPDSReadKind.quick(next).goesByNewestBooks
        {
            noteFullReadIsDue(of: source)
        }
    }

    /// Nil when the source is not on its first read, or when a book of it can be in the library under another address:
    /// only the whole crawl can tell which books moved.
    private func makeFirstReadBatches(of source: Source) -> FirstReadBatches? {
        guard let baseURL = source.baseURL, unfinishedFirstReads.contains(source.id),
              pendingServerMove(ofSourceID: source.id) == nil,
              (formerAddresses[source.id] ?? []).allSatisfy({ $0 == Self.serverAndPath(of: baseURL) })
        else { return nil }
        let store = FirstReadBatchStore(catalogStore: catalogStore, sourceID: source.id) { [weak self] in
            self?.noteAddress(baseURL, ofSourceID: source.id)
        }
        return FirstReadBatches(
            sleep: firstReadBatchSleep,
            save: { try await store.save($0) },
            show: { [weak self] in self?.showSavedBatches() }
        )
    }

    /// Makes one volume of each two that are the same book, unless the one to go is open.
    ///
    /// It works on the main actor, where nothing can open a volume or start a download between the look at
    /// both and the change, and in steps that let the app respond in between.
    private func join(_ duplicates: [DuplicateVolume], of source: Source) async throws -> [VolumeJoin] {
        var joins: [VolumeJoin] = []
        defer {
            if !joins.isEmpty {
                // Until then the screens can open a volume that is gone.
                reloadFromStore()
            }
        }
        // Of three, the second pair has the volume that was left of the first.
        var keptIDs: [String: String] = [:]
        var remaining = duplicates[...]
        while !remaining.isEmpty {
            try Task.checkCancellation()
            var step: [VolumeJoin] = []
            for duplicate in remaining.prefix(20) {
                let listedID = keptIDs[duplicate.listedID] ?? duplicate.listedID
                func download(of volumeID: String) -> DownloadState {
                    liveDownloadState(sourceID: source.id, volumeID: volumeID, editionKey: "default")
                }
                guard let join = VolumeJoin(
                    DuplicateVolume(listedID: listedID, otherID: duplicate.otherID),
                    listedDownload: download(of: listedID),
                    otherDownload: download(of: duplicate.otherID),
                    openVolumeIDs: volumeIDsInReader
                ) else {
                    continue
                }
                if download(of: join.droppedID) != .remote {
                    try downloadManager.deleteDownload(
                        sourceID: source.id, volumeID: join.droppedID, editionKey: "default"
                    )
                }
                keptIDs[duplicate.listedID] = join.keptID
                step.append(join)
            }
            try catalogStore.join(step)
            joins += step
            remaining = remaining.dropFirst(20)
            await Task.yield()
        }
        return joins
    }

    /// Has the downloads of these volumes that have not ended fetched from where the catalog has them now, in
    /// steps that let the app respond in between.
    private func moveDownloads(of volumeIDs: Set<String>, in source: Source) async throws {
        var remaining = try await Array(downloadStore.movedRemoteURLs(sourceID: source.id, volumeIDs: volumeIDs))[...]
        while !remaining.isEmpty {
            try Task.checkCancellation()
            for (id, remoteURL) in remaining.prefix(20) {
                try downloadManager.move(id: id, to: remoteURL)
            }
            remaining = remaining.dropFirst(20)
            await Task.yield()
        }
    }

    private var volumeIDsInReader: Set<String> {
        guard let activeReaderSession else { return [] }
        return Set([activeReaderSession.volume.id, volumeIDReachedInReader].compactMap { $0 })
    }

    // MARK: - Local Archive Import (CBZ & EPUB)

    /// Builds a Unicode-preserving SQLite `seriesID` for a local archive title/stem so distinct
    /// non-ASCII titles (e.g. Japanese manga or novels) never collide.
    public static func localSeriesID(sourceID: String, filenameStem: String) -> String {
        let normalized = filenameStem
            .precomposedStringWithCanonicalMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let key = normalized.isEmpty ? "imported-\(UUID().uuidString.lowercased())" : normalized
        return "\(sourceID):series:\(key)"
    }

    /// Copies user-selected `.cbz`, `.zip`, or `.epub` archives into local app storage and indexes them
    /// under Local Imports. Every file is tried; the report says which went in and which did not. Throws only
    /// when another import is running, or when its task is cancelled, which keeps the files that already went in.
    @discardableResult
    public func importLocalArchives(_ urls: [URL]) async throws -> LocalImportReport {
        var report = LocalImportReport()
        guard !urls.isEmpty else { return report }
        guard !isImportingLocalArchives else { throw AppEnvironmentError.importInProgress }
        isImportingLocalArchives = true
        defer { isImportingLocalArchives = false }
        localImportReport = nil

        let localSource: Source
        do {
            localSource = try ensureLocalSource()
        } catch {
            for url in urls {
                report.addFailure(of: url.lastPathComponent, error: error)
            }
            localImportReport = report
            return report
        }
        let importsDirectory = localImportsDirectory(for: localSource)
        var copies = await Task.detached(priority: .userInitiated) {
            ImportedCopyIndex(directory: importsDirectory)
        }.value
        var batchSeriesByID = Dictionary(
            ((try? catalogStore.fetchSeries(sourceID: localSource.id, includeEPUBOnly: true)) ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        defer {
            if report.importedCount > 0 {
                reloadFromStore()
            }
        }

        for url in urls {
            let fileName = url.lastPathComponent
            do {
                try Task.checkCancellation()
                let (archive, isNew) = try await importLocalArchive(
                    url,
                    into: localSource,
                    unlessIn: copies,
                    batchSeriesByID: &batchSeriesByID
                )
                report.copies.append(archive)
                if isNew {
                    copies.add(archive)
                    report.importedCount += 1
                } else {
                    report.alreadyImported.append(fileName)
                }
            } catch let cancellation as CancellationError {
                throw cancellation
            } catch {
                report.addFailure(of: fileName, error: error)
            }
        }

        localImportReport = report.isCurrent ? report : nil
        return report
    }

    private func localImportsDirectory(for source: Source) -> URL {
        localStorageDirectory
            .appendingPathComponent(DownloadManager.sanitizePathComponent(source.id), isDirectory: true)
    }

    private func importedCopy(of url: URL, in source: Source, copies: ImportedCopyIndex) async throws -> URL? {
        let fileTitle = url.deletingPathExtension().lastPathComponent
        return try await copies.copy(of: url) { [catalogStore] archive in
            let token = archive.deletingLastPathComponent().lastPathComponent
            guard let volume = try? catalogStore.fetchVolume(id: "\(source.id):vol:\(token)") else { return false }
            // A comic takes its title from the file name, so the same pages under another name are another comic.
            return volume.mediaKind == .epub || volume.title == fileTitle
        }
    }

    /// Imports one archive: extracts metadata, page counts (for CBZ), and cover artwork, and indexes it.
    /// Returns the library's copy, which is not new when the library already had the file.
    private func importLocalArchive(
        _ url: URL,
        into localSource: Source,
        unlessIn copies: ImportedCopyIndex,
        batchSeriesByID: inout [String: Series]
    ) async throws -> (archive: URL, isNew: Bool) {
        struct ImportedArchiveResult: Sendable {
            let mediaKind: MediaKind
            let archiveURL: URL
            let title: String
            let seriesStem: String
            let author: String?
            let pageCount: Int
            let hasCover: Bool
        }

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        if let copy = try await importedCopy(of: url, in: localSource, copies: copies) {
            return (copy, false)
        }

        let rawFilename = url.deletingPathExtension().lastPathComponent
        let sourceLastComponent = url.lastPathComponent
        let pathExt = url.pathExtension.lowercased()
        let uniqueToken = UUID().uuidString.lowercased()
        let volumeID = "\(localSource.id):vol:\(uniqueToken)"

        let targetDir = localImportsDirectory(for: localSource).appendingPathComponent(uniqueToken, isDirectory: true)
        let coverURL = targetDir.appendingPathComponent("cover.img", isDirectory: false)

        let imported: ImportedArchiveResult = try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            let stagedURL = targetDir.appendingPathComponent(".\(uniqueToken).import.tmp", isDirectory: false)
            do {
                if fm.fileExists(atPath: stagedURL.path) {
                    try fm.removeItem(at: stagedURL)
                }
                try fm.copyItem(at: url, to: stagedURL)

                let mediaKind: MediaKind
                let archiveURL: URL
                let title: String
                let seriesStem: String
                let author: String?
                let pageCount: Int
                let coverData: Data?

                let isEPUB = pathExt == "epub" || EPUBArchive.isEPUBArchive(at: stagedURL)
                if isEPUB {
                    // Use uniqueToken as temporary filename so we can distinguish an explicit
                    // OPF <dc:title> from EPUBArchive's filename fallback.
                    let probeURL = targetDir.appendingPathComponent("\(uniqueToken).epub", isDirectory: false)
                    try fm.moveItem(at: stagedURL, to: probeURL)
                    let epub: EPUBArchive
                    do {
                        epub = try EPUBArchive(fileURL: probeURL)
                    } catch {
                        try? fm.removeItem(at: targetDir)
                        throw AppEnvironmentError.unsupportedLocalArchive(sourceLastComponent)
                    }

                    archiveURL = targetDir.appendingPathComponent("default.epub", isDirectory: false)
                    if fm.fileExists(atPath: archiveURL.path) {
                        try fm.removeItem(at: archiveURL)
                    }
                    try fm.moveItem(at: probeURL, to: archiveURL)

                    let opfTitle = epub.metadata.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let trimmedFilename = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !opfTitle.isEmpty && opfTitle != uniqueToken {
                        title = opfTitle
                        seriesStem = opfTitle
                    } else if !trimmedFilename.isEmpty {
                        title = rawFilename
                        seriesStem = rawFilename
                    } else {
                        title = "Imported Book"
                        seriesStem = ""
                    }
                    mediaKind = .epub
                    author = epub.metadata.primaryAuthor
                    pageCount = 0
                    coverData = try? await epub.coverImageData()
                } else {
                    archiveURL = targetDir.appendingPathComponent("default.cbz", isDirectory: false)
                    if fm.fileExists(atPath: archiveURL.path) {
                        try fm.removeItem(at: archiveURL)
                    }
                    try fm.moveItem(at: stagedURL, to: archiveURL)

                    let reader: CBZArchiveReader
                    do {
                        reader = try CBZArchiveReader(fileURL: archiveURL, listing: .device)
                    } catch {
                        try? fm.removeItem(at: targetDir)
                        throw AppEnvironmentError.unsupportedLocalArchive(sourceLastComponent)
                    }
                    guard reader.pageCount > 0 else {
                        try? fm.removeItem(at: targetDir)
                        throw AppEnvironmentError.unsupportedLocalArchive(sourceLastComponent)
                    }

                    mediaKind = .comic
                    let trimmedFilename = rawFilename.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedFilename.isEmpty {
                        title = rawFilename
                        seriesStem = rawFilename
                    } else {
                        title = "Imported Comic"
                        seriesStem = ""
                    }
                    author = nil
                    pageCount = reader.pageCount
                    coverData = try? await reader.pageData(at: 0)
                }

                var wroteCover = false
                if let coverData,
                   !coverData.isEmpty,
                   (try? coverData.write(to: coverURL, options: .atomic)) != nil
                {
                    wroteCover = true
                }
                return ImportedArchiveResult(
                    mediaKind: mediaKind,
                    archiveURL: archiveURL,
                    title: title,
                    seriesStem: seriesStem,
                    author: author,
                    pageCount: pageCount,
                    hasCover: wroteCover
                )
            } catch {
                try? fm.removeItem(at: targetDir)
                throw error
            }
        }.value

        // Give untitled archives a stable per-item standalone ID so unrelated imports do not share a series.
        let seriesID = imported.seriesStem.isEmpty
            ? "\(localSource.id):standalone:\(uniqueToken)"
            : Self.localSeriesID(sourceID: localSource.id, filenameStem: imported.seriesStem)
        let resolvedCoverURL = imported.hasCover ? coverURL : nil
        let existingVolumes = (try? catalogStore.fetchVolumes(seriesID: seriesID, includeEPUB: true)) ?? []
        let existingSeries = batchSeriesByID[seriesID]
            ?? (try? catalogStore.fetchSeries(sourceID: localSource.id, includeEPUBOnly: true))?.first { $0.id == seriesID }
        let existingUnreadCount = existingVolumes.filter { $0.progress?.isCompleted != true }.count
        let newVolumeCount = existingVolumes.count + 1
        let isStandaloneBook = newVolumeCount == 1
        let seriesEntry = Series(
            id: seriesID,
            sourceID: localSource.id,
            title: existingSeries?.title ?? imported.title,
            coverURL: existingSeries?.coverURL ?? resolvedCoverURL,
            volumeCount: newVolumeCount,
            unreadCount: existingUnreadCount + 1,
            updatedAt: Date(),
            itemKind: isStandaloneBook ? .book : .series,
            editionCount: 1,
            standaloneVolumeID: isStandaloneBook ? volumeID : nil,
            author: existingSeries?.author ?? imported.author
        )
        let edition = Edition(
            id: "\(volumeID):default",
            key: "default",
            label: imported.mediaKind == .epub ? "EPUB" : "CBZ",
            pageCount: imported.pageCount,
            isDefault: true,
            mediaKind: imported.mediaKind,
            downloadState: .remote,
            volumeID: volumeID,
            remoteURL: imported.archiveURL
        )
        let nextVolumeNumber = max(
            Double(existingVolumes.count),
            existingVolumes.compactMap(\.volumeNumber).max() ?? 0
        ) + 1
        let volume = Volume(
            id: volumeID,
            sourceID: localSource.id,
            seriesID: seriesID,
            title: imported.title,
            volumeNumber: nextVolumeNumber,
            coverURL: resolvedCoverURL,
            mediaKind: imported.mediaKind,
            editions: [edition],
            author: imported.author
        )

        do {
            try catalogStore.upsertCatalog(
                sourceID: localSource.id,
                series: [seriesEntry],
                volumes: [volume],
                editions: [edition],
                pruneMissing: false
            )
        } catch {
            // No row names this copy, so nothing in the app could ever reach or remove it.
            try? FileManager.default.removeItem(at: targetDir)
            throw error
        }
        batchSeriesByID[seriesID] = seriesEntry
        return (imported.archiveURL, true)
    }

    /// Copies user-selected `.cbz` / `.zip` archives into local app storage and indexes them under Local Imports.
    @discardableResult
    public func importLocalCBZFiles(_ urls: [URL]) async throws -> LocalImportReport {
        try await importLocalArchives(urls)
    }

    /// Copies user-selected `.epub` archives into local app storage and indexes them under Local Imports.
    @discardableResult
    public func importLocalEPUBFiles(_ urls: [URL]) async throws -> LocalImportReport {
        try await importLocalArchives(urls)
    }

    /// Deletes local import volumes and/or whole local series, removing orphaned directories,
    /// reading-direction overrides, caches, and the empty Local Imports source when appropriate.
    @discardableResult
    public func deleteLocalImports(
        volumeIDs: Set<String> = [],
        seriesIDs: Set<String> = []
    ) throws -> LocalImportDeletionResult {
        guard !isImportingLocalArchives else {
            throw AppEnvironmentError.importInProgress
        }
        guard !volumeIDs.isEmpty || !seriesIDs.isEmpty else {
            return LocalImportDeletionResult()
        }
        guard let localSource = sources.first(where: { $0.kind == .local }) else {
            return LocalImportDeletionResult()
        }

        let localSeries = try catalogStore.fetchSeries(sourceID: localSource.id, includeEPUBOnly: true)
        var allLocalVolumes: [Volume] = []
        for entry in localSeries {
            allLocalVolumes.append(contentsOf: try catalogStore.fetchVolumes(seriesID: entry.id, includeEPUB: true))
        }
        let targetVolumes = allLocalVolumes.filter { volume in
            volumeIDs.contains(volume.id) || seriesIDs.contains(volume.seriesID)
        }
        guard !targetVolumes.isEmpty else {
            return LocalImportDeletionResult()
        }

        let targetVolumeIDs = Set(targetVolumes.map(\.id))
        if targetVolumeIDs.count == allLocalVolumes.count {
            let deletedSeriesIDs = Set(localSeries.map(\.id))
            let shouldDismissReader = !volumeIDsInReader.isDisjoint(with: targetVolumeIDs)
            try deleteSource(localSource)
            if shouldDismissReader {
                activeReaderSession = nil
            }
            for seriesID in deletedSeriesIDs {
                cachedStandaloneVolumesBySeriesID.removeValue(forKey: seriesID)
                cachedMediaKindsBySeriesID.removeValue(forKey: seriesID)
            }
            return LocalImportDeletionResult(
                deletedVolumeIDs: targetVolumeIDs,
                deletedSeriesIDs: deletedSeriesIDs,
                demotedSeriesIDs: [],
                deletedSourceID: localSource.id
            )
        }

        let storeResult = try catalogStore.deleteLocalVolumes(
            sourceID: localSource.id,
            volumeIDs: targetVolumeIDs
        )
        guard !storeResult.deletedVolumeIDs.isEmpty else {
            return LocalImportDeletionResult()
        }

        // Remove fallback title keys for deleted volumes and series keys only when the whole series is gone,
        // so a 2->1 demoted series keeps its reading-direction override.
        var directionTargets = Set(storeResult.deletedVolumeIDs.map(DirectionTarget.localTitle))
        let localSeriesByID = Dictionary(uniqueKeysWithValues: localSeries.map { ($0.id, $0) })
        let directionIdentity = DirectionIdentity(catalogStore: catalogStore)
        for deletedSeriesID in storeResult.deletedSeriesIDs {
            let series = localSeriesByID[deletedSeriesID] ?? Series(
                id: deletedSeriesID,
                sourceID: localSource.id,
                title: "",
                volumeCount: 0,
                unreadCount: 0
            )
            if let target = directionIdentity.context(for: series, source: localSource).target {
                directionTargets.insert(target)
            }
        }
        directionCoordinator.removeLocalTargets(directionTargets, forSourceID: localSource.id)

        // SQLite commits before touching disk so a database error cannot drop user files.
        // Only direct child directories of `localImportsDirectory(for: localSource)` may be deleted.
        let importsRoot = localImportsDirectory(for: localSource)
        let standardizedImportsRoot = importsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let fm = FileManager.default
        var candidateDirectories: [URL] = []
        var seenDirectoryPaths: Set<String> = []
        func addCandidateDirectory(_ directory: URL) {
            let standardized = directory.standardizedFileURL.resolvingSymlinksInPath()
            guard standardized.deletingLastPathComponent().path == standardizedImportsRoot.path else {
                return
            }
            if seenDirectoryPaths.insert(standardized.path).inserted {
                candidateDirectories.append(standardized)
            }
        }

        let volPrefix = "\(localSource.id):vol:"
        for volumeID in storeResult.deletedVolumeIDs where volumeID.hasPrefix(volPrefix) {
            let token = String(volumeID.dropFirst(volPrefix.count))
            if !token.isEmpty, !token.contains("/"), token != ".", token != ".." {
                addCandidateDirectory(importsRoot.appendingPathComponent(token, isDirectory: true))
            }
        }
        for fileURL in storeResult.removedFileURLs where fileURL.isFileURL {
            addCandidateDirectory(fileURL.deletingLastPathComponent())
        }
        for directory in candidateDirectories where fm.fileExists(atPath: directory.path) {
            try? fm.removeItem(at: directory)
        }

        if !volumeIDsInReader.isDisjoint(with: storeResult.deletedVolumeIDs) {
            activeReaderSession = nil
        }

        let targetVolumeByID = Dictionary(uniqueKeysWithValues: targetVolumes.map { ($0.id, $0) })
        for volumeID in storeResult.deletedVolumeIDs {
            bookProgressRevisions.removeValue(forKey: volumeID)
            let deletedVolume = targetVolumeByID[volumeID]
            let editionKeys = Set(["default"] + (deletedVolume?.editions.map(\.key) ?? []))
            for editionKey in editionKeys {
                try? bookCacheStore.unpinEdition(editionKey, volumeID: volumeID, sourceID: localSource.id)
            }
            if let deletedVolume {
                for edition in deletedVolume.editions {
                    let epubURL = cachedEPUBURL(for: deletedVolume, edition: edition)
                    let metaURL = Self.epubCacheMetaURL(for: epubURL)
                    if fm.fileExists(atPath: epubURL.path) {
                        try? fm.removeItem(at: epubURL)
                    }
                    if fm.fileExists(atPath: metaURL.path) {
                        try? fm.removeItem(at: metaURL)
                    }
                }
            }
        }

        coverCache.removeEntries(forSourceID: localSource.id)
        for seriesID in storeResult.deletedSeriesIDs.union(storeResult.demotedSeriesIDs) {
            cachedStandaloneVolumesBySeriesID.removeValue(forKey: seriesID)
        }
        for seriesID in storeResult.deletedSeriesIDs {
            cachedMediaKindsBySeriesID.removeValue(forKey: seriesID)
        }
        reloadFromStore()
        return LocalImportDeletionResult(
            deletedVolumeIDs: storeResult.deletedVolumeIDs,
            deletedSeriesIDs: storeResult.deletedSeriesIDs,
            demotedSeriesIDs: storeResult.demotedSeriesIDs,
            deletedSourceID: nil
        )
    }

    /// Loads local imports grouped by series with per-volume on-disk byte sizes computed off the main actor.
    public func loadLocalImportInventory(forSourceID sourceID: String) async -> LocalImportInventory {
        guard let localSource = source(id: sourceID), localSource.kind == .local else {
            return LocalImportInventory()
        }
        let localSeries = (try? catalogStore.fetchSeries(sourceID: localSource.id, includeEPUBOnly: true)) ?? []
        var volumesBySeriesID: [String: [Volume]] = [:]
        volumesBySeriesID.reserveCapacity(localSeries.count)
        for entry in localSeries {
            volumesBySeriesID[entry.id] = (try? catalogStore.fetchVolumes(seriesID: entry.id, includeEPUB: true)) ?? []
        }

        let importsRoot = localImportsDirectory(for: localSource)
        let standardizedImportsRoot = importsRoot.standardizedFileURL.resolvingSymlinksInPath()
        let volPrefix = "\(localSource.id):vol:"
        var directoriesByVolumeID: [String: URL] = [:]
        for volume in volumesBySeriesID.values.flatMap({ $0 }) {
            let candidate: URL?
            if let remoteURL = volume.editions.first(where: \.isDefault)?.remoteURL ?? volume.editions.first?.remoteURL,
               remoteURL.isFileURL
            {
                candidate = remoteURL.deletingLastPathComponent()
            } else if volume.id.hasPrefix(volPrefix) {
                let token = String(volume.id.dropFirst(volPrefix.count))
                if !token.isEmpty, !token.contains("/"), token != ".", token != ".." {
                    candidate = importsRoot.appendingPathComponent(token, isDirectory: true)
                } else {
                    candidate = nil
                }
            } else {
                candidate = nil
            }
            if let candidate {
                let standardized = candidate.standardizedFileURL.resolvingSymlinksInPath()
                if standardized.deletingLastPathComponent().path == standardizedImportsRoot.path {
                    directoriesByVolumeID[volume.id] = standardized
                }
            }
        }

        let sizesByVolumeID: [String: Int64] = await Task.detached(priority: .userInitiated) {
            var result: [String: Int64] = [:]
            result.reserveCapacity(directoriesByVolumeID.count)
            for (volumeID, directory) in directoriesByVolumeID {
                result[volumeID] = LocalImportInventory.directoryByteSize(at: directory)
            }
            return result
        }.value

        return LocalImportInventory.build(
            series: localSeries,
            volumesBySeriesID: volumesBySeriesID,
            byteSize: { sizesByVolumeID[$0.id] ?? 0 }
        )
    }

    /// Returns the total number of imported volumes currently stored under `sourceID`.
    public func localImportItemCount(forSourceID sourceID: String) -> Int {
        guard let localSource = source(id: sourceID), localSource.kind == .local else {
            return 0
        }
        return series
            .filter { $0.sourceID == localSource.id }
            .reduce(0) { $0 + $1.volumeCount }
    }

    private func ensureLocalSource() throws -> Source {
        if let existing = sources.first(where: { $0.kind == .local }) {
            return existing
        }
        let localSource = Source(
            id: "local",
            kind: .local,
            name: "Local Imports",
            baseURL: nil,
            authRef: nil
        )
        try catalogStore.upsertSources([localSource])
        reloadFromStore()
        return localSource
    }

    // MARK: - Downloads

    private func resolvedSource(id: String, override: Source? = nil) -> Source? {
        override
            ?? source(id: id)
            ?? (try? catalogStore.fetchSources())?.first(where: { $0.id == id })
    }

    public func enqueueDownload(volume: Volume, editions: [Edition]) throws {
        let resolvedSource = resolvedSource(id: volume.sourceID)
        let auth = resolvedSource.flatMap { authHeader(for: $0) } ?? authHeader(for: volume.sourceID)
        let directionContext = resolvedSource.map {
            DirectionIdentity(catalogStore: catalogStore).context(for: volume, source: $0)
        }

        for edition in editions where edition.mediaKind == .comic || edition.mediaKind == .epub {
            guard !isEditionAvailableOffline(volume: volume, edition: edition) else {
                continue
            }
            guard let remoteURL = resolvedRemoteDownloadURL(for: volume, edition: edition, source: resolvedSource) else {
                continue
            }
            _ = try downloadManager.enqueue(
                sourceID: volume.sourceID,
                volumeID: volume.id,
                editionKey: edition.key,
                remoteURL: remoteURL,
                authHeader: auth,
                mediaKind: edition.mediaKind,
                directionContext: directionContext
            )
        }
        if resolvedSource?.kind == .taiyaku,
           resolvedSource?.baseURL != nil,
           editions.contains(where: { edition in
               edition.mediaKind == .comic
                   && (try? progressStore.fetchEditionLayout(volumeID: volume.id, editionKey: edition.key)) == nil
           })
        {
            Task { @MainActor [weak self] in
                _ = await self?.fetchTaiyakuWorkDetail(for: volume)
            }
        }
        dataVersion &+= 1
    }

    private func resolvedRemoteDownloadURL(
        for volume: Volume,
        edition: Edition,
        source: Source?
    ) -> URL? {
        if let explicit = edition.remoteURL, !explicit.isFileURL {
            return explicit
        }
        if source?.kind == .taiyaku, let baseURL = source?.baseURL {
            let client = TaiyakuClient(baseURL: baseURL, credentials: nil)
            let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: volume.sourceID)
            return client.downloadURL(work: slug, edition: edition.key)
        }
        return nil
    }

    /// Resumes a paused download, re-supplying fresh source credentials so relaunched
    /// authenticated downloads keep their `Authorization` header.
    public func resumeDownload(record: DownloadRecord) throws {
        try downloadManager.resume(
            id: record.id,
            authHeader: authHeader(for: record.sourceID)
        )
    }

    public func retryDownload(record: DownloadRecord) throws {
        let auth = authHeader(for: record.sourceID)
        if let remoteURL = record.remoteURL {
            if case .failed = record.state {
                _ = try downloadManager.enqueue(
                    sourceID: record.sourceID,
                    volumeID: record.volumeID,
                    editionKey: record.editionKey,
                    remoteURL: remoteURL,
                    authHeader: auth,
                    directionContext: record.directionContext
                )
                return
            }
            try downloadManager.cancel(id: record.id)
            _ = try downloadManager.enqueue(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey,
                remoteURL: remoteURL,
                authHeader: auth,
                directionContext: record.directionContext
            )
        } else {
            try downloadManager.retry(id: record.id)
        }
    }

    public func deleteDownload(sourceID: String, volumeID: String, editionKey: String) throws {
        try downloadManager.deleteDownload(
            sourceID: sourceID,
            volumeID: volumeID,
            editionKey: editionKey
        )
        try? bookCacheStore.unpinEdition(editionKey, volumeID: volumeID, sourceID: sourceID)
        bookProgressRevisions.removeValue(forKey: volumeID)
        reloadFromStore()
    }

    public func deleteDownloads(ids: [String]) throws {
        let targets = ids.compactMap { downloadManager.downloads[$0] }
        defer { reloadFromStore() }
        try downloadManager.deleteDownloads(ids: ids)
        for record in targets {
            try? bookCacheStore.unpinEdition(record.editionKey, volumeID: record.volumeID, sourceID: record.sourceID)
            bookProgressRevisions.removeValue(forKey: record.volumeID)
        }
    }

    public func openDownloadedRecord(_ record: DownloadRecord, catalogVolume: Volume? = nil) {
        guard !holdBack(.download(record, catalogVolume: catalogVolume)) else { return }
        if let catalogVolume {
            openReader(volume: catalogVolume, editionKey: record.editionKey)
            return
        }
        guard case let .completed(rawLocalPath, byteSize) = record.state else {
            return
        }
        let resolvedPath: String
        if rawLocalPath.isEmpty {
            let epubDest = downloadManager.destinationURL(
                sourceID: record.sourceID,
                volumeID: record.volumeID,
                editionKey: record.editionKey,
                mediaKind: .epub
            )
            if FileManager.default.fileExists(atPath: epubDest.path) {
                resolvedPath = epubDest.path
            } else {
                resolvedPath = downloadManager.destinationURL(
                    sourceID: record.sourceID,
                    volumeID: record.volumeID,
                    editionKey: record.editionKey,
                    mediaKind: .comic
                ).path
            }
        } else {
            resolvedPath = rawLocalPath
        }

        let archiveURL = URL(fileURLWithPath: resolvedPath)
        let isEPUB = EPUBArchive.isEPUBArchive(at: archiveURL)
        let mediaKind: MediaKind = isEPUB ? .epub : .comic
        let listing = pageListing(forSourceID: record.sourceID)
        let pageCount = isEPUB ? 0 : ((try? CBZArchiveReader(fileURL: archiveURL, listing: listing).pageCount) ?? 0)
        let defaultLabel = isEPUB ? "EPUB" : "CBZ"
        let edition = Edition(
            id: "\(record.volumeID):\(record.editionKey)",
            key: record.editionKey,
            label: record.editionKey == "default" ? defaultLabel : record.editionKey,
            pageCount: pageCount,
            isDefault: true,
            mediaKind: mediaKind,
            downloadState: .completed(localPath: resolvedPath, byteSize: byteSize),
            volumeID: record.volumeID,
            remoteURL: record.remoteURL ?? archiveURL
        )
        let coverURL = preferredCoverURL(for: record, fallback: nil)
        let fallbackTitle = archiveURL.deletingPathExtension().lastPathComponent
        let title = record.volumeID.isEmpty ? fallbackTitle : record.volumeID
        let recoveredSeriesID: String
        if let indexedVolume = try? catalogStore.fetchVolume(id: record.volumeID, includeEPUB: true),
           indexedVolume.sourceID == record.sourceID,
           !DirectionIdentity.isPlaceholderSeriesID(indexedVolume.seriesID, sourceID: record.sourceID)
        {
            recoveredSeriesID = indexedVolume.seriesID
        } else {
            recoveredSeriesID = "\(record.sourceID):offline-downloads"
        }
        let syntheticVolume = Volume(
            id: record.volumeID,
            sourceID: record.sourceID,
            seriesID: recoveredSeriesID,
            title: title,
            coverURL: coverURL,
            mediaKind: mediaKind,
            editions: [edition]
        )
        let saved = try? progressStore.fetchProgress(volumeID: record.volumeID, editionKey: record.editionKey)
        let initialPage = saved.map { $0.isCompleted ? 0 : max(0, $0.pageIndex) } ?? 0
        let initialLocator = isEPUB
            ? Self.resolvedBookLocator(from: saved, fallbackTotalPages: pageCount)
            : nil
        let resolvedSrc = resolvedSource(id: record.sourceID)
        let (directionContext, directionChoice) = resolveDirection(
            for: syntheticVolume,
            source: resolvedSrc,
            editionKey: record.editionKey,
            download: record
        )
        readerOpenGeneration &+= 1
        activeReaderSession = ReaderSession(
            volume: syntheticVolume,
            editions: [edition],
            initialEditionKey: record.editionKey,
            initialPage: initialPage,
            explicitEditionKey: record.editionKey,
            explicitPage: nil,
            source: resolvedSrc,
            workDetail: cachedWorkDetail(forVolumeID: record.volumeID),
            initialRegroupBreakpointsByEdition: regroupBreakpoints(forVolumeID: record.volumeID),
            initialLandscapePagesByEdition: landscapePages(forVolumeID: record.volumeID),
            initialCompanionEditionKey: companionEditionKey(forVolumeID: record.volumeID),
            initialBookLocator: initialLocator,
            directionContext: directionContext,
            directionChoice: directionChoice
        )
    }

    public func totalDownloadedBytes() -> Int64 {
        let bySeries = (try? downloadStore.storageBytesBySeries()) ?? [:]
        return bySeries.values.reduce(0, +)
    }

    // MARK: - Reading Progress & Mark Read/Unread

    public func saveProgress(
        _ progress: ReadingProgress,
        sourceID: String? = nil,
        seriesID: String? = nil,
        refreshUI: Bool = false,
        debounceSync: Bool = true,
        mayHaveArrived: Bool = false
    ) {
        let resolvedSourceID = sourceID
        let source = resolvedSourceID.flatMap { self.source(id: $0) }
        let needsSync = source?.kind == .taiyaku
        var progress = progress
        var metadata: PendingProgressSaveMetadata?
        if needsSync {
            progress.updatedAt = timeOfTurn(progress)
            let saveID = PositionSaveID.generate()
            let saveSeq = (try? progressStore.nextSaveSequence(volumeID: progress.volumeID)) ?? 0
            let turnKnew = (try? progressStore.buildTurnKnew(volumeID: progress.volumeID)) ?? [:]
            let knewClear = (try? progressStore.fetchKnownClear(volumeID: progress.volumeID)) ?? nil
            let anchor = captureMemberPageAnchor(for: progress)
            metadata = PendingProgressSaveMetadata(
                saveID: saveID,
                turnKnew: turnKnew,
                mayHaveArrived: mayHaveArrived,
                anchor: anchor,
                saveSeq: saveSeq,
                knewClear: knewClear
            )
        }

        do {
            try progressStore.saveProgress(progress, needsSync: needsSync, metadata: metadata)
            if needsSync {
                try? catalogStore.setServerReadState(
                    progress.isCompleted ? .finished : .inProgress,
                    forVolumeID: progress.volumeID
                )
                try? catalogStore.overtakeServerContinue(volumeID: progress.volumeID)
                // A newer local turn supersedes a queued Read mark, while keeping any queued Unread mark
                // so prior server editions are cleared before this turn's PUT lands.
                _ = try? catalogStore.deletePendingLibraryMark(volumeID: progress.volumeID, onlyAction: .read)
            }
            if refreshUI {
                if let seriesID {
                    recalculateUnreadCount(forSeriesID: seriesID)
                }
                reloadFromStore()
            }
        } catch {
            lastErrorMessage = error.localizedDescription
        }

        if needsSync, let source, source.baseURL != nil, progressHolds[progress.volumeID] == nil {
            scheduleRemoteProgressSync(
                progress: progress,
                source: source,
                debounce: debounceSync
            )
        }
    }

    /// The time to save a turn with, which is later than any position known in its edition when it was made.
    ///
    /// The server's clock can run ahead of this device's. Pages read on from a position it stamped would then
    /// look older than that position, and give way to it when they are sent again.
    private func timeOfTurn(_ progress: ReadingProgress) -> Date {
        let syncKey = syncKey(progress.volumeID, progress.editionKey)
        let row = try? progressStore.fetchProgress(volumeID: progress.volumeID, editionKey: progress.editionKey)
        var time = progress.updatedAt
        if let known = [latestPositionTimes[syncKey], row?.updatedAt].compactMap(\.self).max(), known >= time {
            // Nobody turns pages this fast, so a run of turns does not overtake the server's clock.
            time = known.addingTimeInterval(0.01)
        }
        latestPositionTimes[syncKey] = time
        return time
    }

    /// Gives a turn a time later than `position`, which was found to be no news to the reader that made it.
    ///
    /// What the two were compared with is gone after a relaunch, and not used for a finished volume. Their
    /// times decide then.
    private func keepTurn(volumeID: String, laterThan position: TaiyakuPositionDTO) {
        guard let stored = try? progressStore.fetchUnsyncedStoredProgress(volumeID: volumeID, editionKey: position.edition),
              let time = TaiyakuClient.parseServerDate(position.updated),
              stored.progress.updatedAt <= time
        else {
            return
        }
        var turn = stored.progress
        turn.updatedAt = timeOfTurn(turn)
        let metadata: PendingProgressSaveMetadata? = stored.metadata.isPreUpgrade ? nil : stored.metadata
        try? progressStore.saveProgress(turn, needsSync: true, metadata: metadata)
    }

    /// Refreshes series unread counts and library/continue-reading snapshots without clearing `activeReaderSession`.
    public func recordSeriesProgressChange(seriesID: String?) {
        if let seriesID {
            recalculateUnreadCount(forSeriesID: seriesID)
        }
        // Reading takes no series away, so the results of a search are still there, and in their place, when the reader
        // closes.
        reloadFromStore(preservingLibraryMembership: true)
    }

    /// Marks the active volume completed during an in-place next-volume handoff, syncs immediately,
    /// and updates unread counts without dismissing the active reader cover.
    public func completeVolumeForHandoff(
        volume: Volume,
        editionKey: String,
        mediaKind: MediaKind,
        totalPages: Int,
        finalChapterIndex: Int?,
        finalBlockIndex: Int? = nil
    ) {
        // Record an active offer as seen before clearing so moving on settles the offer across editions.
        activeReaderSession(
            for: volume.id,
            editionKey: editionKey,
            mediaKind: mediaKind
        )?.clearOfferForCompletion(editionKey: editionKey, markingDrawn: true)
        // Finishing settles the volume: no position another device left can be further on.
        overruleServerPosition(volumeID: volume.id, editionKey: editionKey)

        let resolvedTotalPages = max(1, totalPages)
        let finalPageIndex = max(0, totalPages - 1)
        let bookLocator: BookLocator? = mediaKind == .epub
            ? BookLocator(
                chapterIndex: max(0, finalChapterIndex ?? 0),
                chapterProgress: 1.0,
                bookProgress: 1.0,
                blockIndex: finalBlockIndex.map { max(0, $0) },
                charOffsetInBlock: finalBlockIndex != nil ? 0 : nil
            )
            : nil

        let progress = ReadingProgress(
            volumeID: volume.id,
            editionKey: editionKey,
            pageIndex: finalPageIndex,
            totalPages: resolvedTotalPages,
            isCompleted: true,
            updatedAt: Date(),
            bookLocator: bookLocator
        )
        saveProgress(
            progress,
            sourceID: volume.sourceID,
            seriesID: volume.seriesID,
            refreshUI: false,
            debounceSync: false
        )
        // As in `finishReaderSession(of:)`.
        recordSeriesProgressChange(seriesID: currentSeriesID(for: volume))
    }

    /// Refreshes series unread counts and library/continue-reading snapshots when the reader closes.
    public func finishReaderSession(seriesID: String?) {
        activeReaderSession = nil
        recordSeriesProgressChange(seriesID: seriesID)
        askForNextVolume(inSeries: seriesID)
    }

    /// As `finishReaderSession(seriesID:)`, for the series that the library has `volume` in now. A later page of a list can
    /// have moved it there while it was open.
    func finishReaderSession(of volume: Volume) {
        finishReaderSession(seriesID: currentSeriesID(for: volume))
    }

    /// Waits for all currently scheduled remote progress sync and library mark tasks to finish, and for what they and a
    /// finish ask the server for (useful in tests).
    public func waitForPendingProgressSyncs() async {
        while !libraryMarkTasks.isEmpty || !inFlightLibraryMarkSends.isEmpty || !progressSyncTasks.isEmpty
            || !nextVolumeTasks.isEmpty
        {
            let markTasks = Array(libraryMarkTasks.values)
            for task in markTasks {
                await task.value
            }
            let inFlightMarkTasks = Array(inFlightLibraryMarkSends.values.map(\.task))
            for task in inFlightMarkTasks {
                await task.value
            }
            let progressTasks = Array(progressSyncTasks.values)
            for task in progressTasks {
                await task.value
            }
            let nextVolumes = Array(nextVolumeTasks.values)
            for task in nextVolumes {
                await task.value
            }
        }
    }

    private func scheduleRemoteProgressSync(
        progress: ReadingProgress,
        source: Source,
        debounce: Bool,
        reconcilingFirst: Bool = false
    ) {
        let syncKey = "\(progress.volumeID)\0\(progress.editionKey)"
        progressSyncTasks[syncKey]?.cancel()
        let generation = (progressSyncGeneration[syncKey] ?? 0) &+ 1
        progressSyncGeneration[syncKey] = generation
        let expectedEpoch = sessionEpoch(for: source.id)

        let delay = debounce ? progressSyncDebounceInterval : .zero

        progressSyncTasks[syncKey] = Task { @MainActor [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            // The server keeps whichever position arrives last, so one already on its way has to land first.
            _ = await self?.pendingRowSends[syncKey]?.value
            guard let self,
                  !Task.isCancelled,
                  self.progressSyncGeneration[syncKey] == generation,
                  self.sessionEpoch(for: source.id) == expectedEpoch
            else {
                return
            }

            await self.syncProgressEntry(
                progress,
                for: source,
                expectedGeneration: generation,
                expectedEpoch: expectedEpoch,
                // A send scheduled before the app left the foreground can wake long after another device read on.
                reconcilingFirst: reconcilingFirst
                    || self.progressHolds[progress.volumeID] != nil
                    || self.turnBaselines[syncKey] != nil
            )

            if self.progressSyncGeneration[syncKey] == generation {
                self.progressSyncTasks.removeValue(forKey: syncKey)
            }
        }
    }

    public func markVolume(_ volume: Volume, completed: Bool) {
        guard let source = source(id: volume.sourceID), source.kind == .taiyaku else {
            if completed {
                markVolumeLegacy(volume, completed: true)
            } else {
                try? progressStore.deleteAllProgress(volumeID: volume.id)
                recalculateUnreadCount(forSeriesID: volume.seriesID)
                reloadFromStore()
            }
            return
        }

        let resolvedVolume = (try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true)) ?? volume
        let remoteWorkID = volume.remoteWorkID ?? resolvedVolume.remoteWorkID
        guard let remoteWorkID,
              !legacyMarksSources.contains(source.id),
              source.baseURL != nil
        else {
            markVolumeLegacy(volume, completed: completed)
            if completed { askForNextVolume(inSeries: volume.seriesID) }
            return
        }

        cancelAllVolumeProgressWork(volumeID: volume.id, extraEditions: volume.editions + resolvedVolume.editions)
        activeReaderSession(for: volume.id)?.clearOfferForCompletion(editionKey: nil)
        libraryMarkTasks[volume.id]?.cancel()
        let generation = (libraryMarkGeneration[volume.id] ?? 0) &+ 1
        libraryMarkGeneration[volume.id] = generation
        libraryMarkSourceByVolume[volume.id] = source.id

        let readHere = completed ? nil : try? catalogStore.fetchReadHere(volumeID: volume.id)
        try? progressStore.deleteAllProgress(volumeID: volume.id)
        try? progressStore.clearCheckedSaveState(forVolumeID: volume.id)
        try? catalogStore.setServerReadState(completed ? .finished : .unread, forVolumeID: volume.id)
        try? catalogStore.overtakeServerContinue(volumeID: volume.id)
        let now = Date()
        try? catalogStore.setReadHere(completed ? now : nil, forVolumeID: volume.id)

        let existingMark = try? catalogStore.fetchPendingLibraryMark(volumeID: volume.id)
        let markUpdatedAt: Date
        if let existingMark, existingMark.updatedAt >= now {
            markUpdatedAt = existingMark.updatedAt.addingTimeInterval(0.001)
        } else {
            markUpdatedAt = now
        }
        let mark = PendingLibraryMark(
            volumeID: volume.id,
            sourceID: source.id,
            remoteWorkID: remoteWorkID,
            action: completed ? .read : .unread,
            updatedAt: markUpdatedAt
        )
        try? catalogStore.upsertPendingLibraryMark(mark)
        recalculateUnreadCount(forSeriesID: volume.seriesID)
        reloadFromStore()

        let revision = sourceRevision(for: source.id)
        let expectedEpoch = sessionEpoch(for: source.id)
        let volumePrefix = "\(volume.id)\0"
        libraryMarkTasks[volume.id] = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.libraryMarkGeneration[volume.id] == generation {
                    self.libraryMarkTasks.removeValue(forKey: volume.id)
                    self.libraryMarkSourceByVolume.removeValue(forKey: volume.id)
                }
            }
            let inFlightPuts = self.pendingRowSends.compactMap { $0.key.hasPrefix(volumePrefix) ? $0.value : nil }
            for send in inFlightPuts {
                _ = await send.value
            }
            // Wait for any earlier mark POST on this volume to finish so the newer action lands last.
            while let priorSend = self.inFlightLibraryMarkSends[volume.id] {
                await priorSend.task.value
            }
            guard !Task.isCancelled,
                  self.libraryMarkGeneration[volume.id] == generation,
                  self.sourceRevision(for: source.id) == revision,
                  self.sessionEpoch(for: source.id) == expectedEpoch
            else {
                return
            }
            let outcome = await self.sendLibraryMark(
                mark,
                volume: resolvedVolume,
                source: source,
                isUserTap: true,
                readHere: readHere,
                expectedGeneration: generation,
                revision: revision,
                expectedEpoch: expectedEpoch
            )
            // A server without marks gets a finished position in place of the mark.
            if completed, outcome == .applied || self.legacyMarksSources.contains(source.id) {
                self.askForNextVolume(inSeries: resolvedVolume.seriesID)
            }
        }
    }

    private func markVolumeLegacy(_ volume: Volume, completed: Bool) {
        if !completed {
            try? catalogStore.setReadHere(nil, forVolumeID: volume.id)
        }
        let eligibleEditions = volume.editions.filter { $0.mediaKind == .comic || $0.mediaKind == .epub }
        let preferredKindEditions = eligibleEditions.filter { $0.mediaKind == volume.mediaKind }
        let candidateEditions = preferredKindEditions.isEmpty ? eligibleEditions : preferredKindEditions
        let targetEdition = eligibleEditions.first { $0.key == volume.progress?.editionKey }
            ?? candidateEditions.first(where: \.isDefault)
            ?? candidateEditions.first
            ?? eligibleEditions.first
        let editionKey = targetEdition?.key ?? "default"
        // A reader that closed a moment ago may still be comparing positions, and must not undo the mark.
        overruleServerPosition(volumeID: volume.id, editionKey: editionKey)
        activeReaderSession(for: volume.id, editionKey: editionKey)?.clearOfferForCompletion(editionKey: editionKey)

        let isBook = (targetEdition?.mediaKind ?? volume.mediaKind) == .epub
        let knownTotalPages = targetEdition?.pageCount ?? volume.progress?.totalPages ?? 0
        let pageIndex = completed ? max(0, knownTotalPages - 1) : 0
        let bookLocator: BookLocator? = isBook
            ? BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: completed ? 1.0 : 0.0)
            : nil

        let updated = ReadingProgress(
            volumeID: volume.id,
            editionKey: editionKey,
            pageIndex: pageIndex,
            totalPages: knownTotalPages,
            isCompleted: completed,
            updatedAt: Date(),
            bookLocator: bookLocator
        )
        saveProgress(
            updated,
            sourceID: volume.sourceID,
            seriesID: volume.seriesID,
            refreshUI: true,
            debounceSync: false
        )
    }

    private func cancelAllVolumeProgressWork(volumeID: String, extraEditions: [Edition]) {
        let prefix = "\(volumeID)\0"
        var editionKeys = Set(extraEditions.map(\.key))
        if let stored = try? progressStore.fetchProgress(volumeID: volumeID) {
            editionKeys.formUnion(stored.map(\.editionKey))
        }
        for key in progressSyncTasks.keys where key.hasPrefix(prefix) {
            progressSyncTasks.removeValue(forKey: key)?.cancel()
            progressSyncGeneration[key] = (progressSyncGeneration[key] ?? 0) &+ 1
        }
        for key in pendingRowSends.keys where key.hasPrefix(prefix) {
            progressSyncGeneration[key] = (progressSyncGeneration[key] ?? 0) &+ 1
        }
        for editionKey in editionKeys {
            let key = syncKey(volumeID, editionKey)
            progressSyncGeneration[key] = (progressSyncGeneration[key] ?? 0) &+ 1
        }
        endHold(of: volumeID)
        turnBaselines = turnBaselines.filter { !$0.key.hasPrefix(prefix) }
        sentPositions = sentPositions.filter { !$0.key.hasPrefix(prefix) }
        latestPositionTimes = latestPositionTimes.filter { !$0.key.hasPrefix(prefix) }
        unshownPositions = unshownPositions.filter { !$0.hasPrefix(prefix) }
    }

    /// Flushes queued `/api/library/marks` requests for `sourceID` in deterministic order.
    public func flushPendingLibraryMarks(forSourceID sourceID: String) async {
        while let existing = activePendingMarkFlushTasks[sourceID] {
            await existing.task.value
            if existing.revision == sourceRevision(for: sourceID) {
                return
            }
        }
        let revision = sourceRevision(for: sourceID)
        let task = Task { @MainActor [weak self] in
            defer { self?.activePendingMarkFlushTasks.removeValue(forKey: sourceID) }
            await self?.runPendingLibraryMarkFlush(forSourceID: sourceID, revision: revision)
        }
        activePendingMarkFlushTasks[sourceID] = ActivePendingSync(revision: revision, task: task)
        await task.value
    }

    private func runPendingLibraryMarkFlush(forSourceID sourceID: String, revision: Int?) async {
        let expectedEpoch = sessionEpoch(for: sourceID)
        while true {
            let activeVolumeIDs = libraryMarkSourceByVolume.compactMap { $0.value == sourceID ? $0.key : nil }
            let markTasks = activeVolumeIDs.compactMap { libraryMarkTasks[$0] }
            let sendTasks = activeVolumeIDs.compactMap { inFlightLibraryMarkSends[$0]?.task }
            if markTasks.isEmpty && sendTasks.isEmpty {
                break
            }
            for task in markTasks {
                await task.value
            }
            for task in sendTasks {
                await task.value
            }
        }

        guard sourceRevision(for: sourceID) == revision,
              sessionEpoch(for: sourceID) == expectedEpoch
        else {
            return
        }
        let allSources = (try? catalogStore.fetchSources()) ?? sources
        guard let source = allSources.first(where: { $0.id == sourceID && $0.kind == .taiyaku }),
              !hasMoved(source),
              source.baseURL != nil
        else {
            return
        }

        guard let pendingMarks = try? catalogStore.fetchPendingLibraryMarks(sourceID: sourceID),
              !pendingMarks.isEmpty
        else {
            return
        }

        for queued in pendingMarks {
            guard !Task.isCancelled,
                  sourceRevision(for: sourceID) == revision,
                  sessionEpoch(for: sourceID) == expectedEpoch,
                  !hasMoved(source)
            else {
                break
            }
            guard let current = try? catalogStore.fetchPendingLibraryMark(volumeID: queued.volumeID) else {
                continue
            }
            if legacyMarksSources.contains(source.id) {
                let deleted = (try? catalogStore.deletePendingLibraryMark(
                    volumeID: current.volumeID,
                    ifUpdatedAtAtMost: current.updatedAt,
                    onlyAction: current.action
                )) ?? false
                if deleted, let vol = try? catalogStore.fetchVolume(id: current.volumeID, includeEPUB: true) {
                    markVolumeLegacy(vol, completed: current.action == .read)
                }
                continue
            }
            let outcome = await sendLibraryMark(
                current,
                volume: nil,
                source: source,
                isUserTap: false,
                expectedGeneration: nil,
                revision: revision,
                expectedEpoch: expectedEpoch
            )
            if outcome == .unreachable {
                break
            }
        }
    }

    /// `readHere` is when the volume was last read here before it was marked unread, for a server that refuses the mark.
    private func sendLibraryMark(
        _ mark: PendingLibraryMark,
        volume: Volume?,
        source: Source,
        isUserTap: Bool,
        readHere: Date? = nil,
        expectedGeneration: UInt64?,
        revision: Int?,
        expectedEpoch: UInt64,
        didRetryConflict: Bool = false
    ) async -> LibraryMarkSendOutcome {
        guard !hasMoved(source),
              sourceRevision(for: source.id) == revision,
              sessionEpoch(for: source.id) == expectedEpoch,
              let baseURL = source.baseURL
        else {
            return .notApplied
        }
        if let expectedGeneration, libraryMarkGeneration[mark.volumeID] != expectedGeneration {
            return .notApplied
        }

        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )

        // Run the HTTP call in an uncancelled child task tracked in `inFlightLibraryMarkSends` so a
        // superseding tap waits for the wire request to finish rather than overtaking it on the server.
        let sendID = UUID()
        var sendResult: Result<TaiyakuPostLibraryMarksResult, Error> = .failure(CancellationError())
        let sendTask = Task { @MainActor [weak self] in
            defer {
                if self?.inFlightLibraryMarkSends[mark.volumeID]?.id == sendID {
                    self?.inFlightLibraryMarkSends.removeValue(forKey: mark.volumeID)
                }
            }
            do {
                let result = try await client.postLibraryMarks(
                    action: mark.action,
                    works: [mark.remoteWorkID],
                    series: []
                )
                sendResult = .success(result)
            } catch {
                sendResult = .failure(error)
            }
        }
        inFlightLibraryMarkSends[mark.volumeID] = InFlightLibraryMarkSend(id: sendID, task: sendTask)
        await sendTask.value

        guard sourceRevision(for: source.id) == revision,
              sessionEpoch(for: source.id) == expectedEpoch
        else {
            return .notApplied
        }

        switch sendResult {
        case .success(.applied(let clearID)):
            let send = confirmedSends[mark.volumeID, default: 0] + 1
            confirmedSends[mark.volumeID] = send
            confirmedMarks[mark.volumeID] = (send, mark.action)
            if mark.action == .unread, let clearID {
                try? progressStore.applyOwnUnreadClear(
                    volumeID: mark.volumeID,
                    sourceID: source.id,
                    clearID: clearID
                )
            }
            _ = try? catalogStore.deletePendingLibraryMark(
                volumeID: mark.volumeID,
                ifUpdatedAtAtMost: mark.updatedAt,
                onlyAction: mark.action
            )
            return .applied

        case .success(.notSupported):
            legacyMarksSources.insert(source.id)
            let deleted = (try? catalogStore.deletePendingLibraryMark(
                volumeID: mark.volumeID,
                ifUpdatedAtAtMost: mark.updatedAt,
                onlyAction: mark.action
            )) ?? false
            let isCurrentTap = expectedGeneration == nil || libraryMarkGeneration[mark.volumeID] == expectedGeneration
            if deleted, isCurrentTap,
               let targetVolume = volume ?? (try? catalogStore.fetchVolume(id: mark.volumeID, includeEPUB: true))
            {
                markVolumeLegacy(targetVolume, completed: mark.action == .read)
            }
            return .notApplied

        case .success(.conflict(let body)):
            if let expectedGeneration, libraryMarkGeneration[mark.volumeID] != expectedGeneration {
                return .notApplied
            }
            if isUserTap && !didRetryConflict && !Task.isCancelled {
                return await sendLibraryMark(
                    mark,
                    volume: volume,
                    source: source,
                    isUserTap: true,
                    readHere: readHere,
                    expectedGeneration: expectedGeneration,
                    revision: revision,
                    expectedEpoch: expectedEpoch,
                    didRetryConflict: true
                )
            }
            let deleted = (try? catalogStore.deletePendingLibraryMark(
                volumeID: mark.volumeID,
                ifUpdatedAtAtMost: mark.updatedAt,
                onlyAction: mark.action
            )) ?? false
            if deleted {
                if isUserTap {
                    let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    lastErrorMessage = detail.isEmpty
                        ? "\(source.name): Could not update read status."
                        : "\(source.name): \(detail)"
                }
                await refreshAfterDroppedMark(
                    volumeID: mark.volumeID,
                    volume: volume,
                    readHere: readHere,
                    source: source,
                    revision: revision,
                    expectedEpoch: expectedEpoch
                )
            }
            return .notApplied

        case .success(.invalid(let body)):
            if let expectedGeneration, libraryMarkGeneration[mark.volumeID] != expectedGeneration {
                return .notApplied
            }
            let deleted = (try? catalogStore.deletePendingLibraryMark(
                volumeID: mark.volumeID,
                ifUpdatedAtAtMost: mark.updatedAt,
                onlyAction: mark.action
            )) ?? false
            if deleted {
                if isUserTap {
                    let detail = body.trimmingCharacters(in: .whitespacesAndNewlines)
                    lastErrorMessage = detail.isEmpty
                        ? "\(source.name): Could not update read status."
                        : "\(source.name): \(detail)"
                }
                await refreshAfterDroppedMark(
                    volumeID: mark.volumeID,
                    volume: volume,
                    readHere: readHere,
                    source: source,
                    revision: revision,
                    expectedEpoch: expectedEpoch
                )
            }
            return .notApplied

        case .failure(let error):
            if Self.isCancellationError(error) {
                return .notApplied
            }
            return .unreachable
        }
    }

    private func refreshAfterDroppedMark(
        volumeID: String,
        volume: Volume?,
        readHere: Date?,
        source: Source,
        revision: Int?,
        expectedEpoch: UInt64
    ) async {
        guard sourceRevision(for: source.id) == revision,
              sessionEpoch(for: source.id) == expectedEpoch
        else {
            return
        }
        // Before the refresh, which clears it again if the server has the volume as unread.
        if let readHere {
            try? catalogStore.setReadHere(readHere, forVolumeID: volumeID)
        }
        let resolvedVolume = volume ?? (try? catalogStore.fetchVolume(id: volumeID, includeEPUB: true))
        if let resolvedVolume,
           let matchedSeries = (try? catalogStore.fetchSeries(sourceID: source.id, includeEPUBOnly: true))?
               .first(where: { $0.id == resolvedVolume.seriesID }),
           matchedSeries.itemKind == .series,
           TaiyakuClient.remoteSeriesID(fromSeriesID: matchedSeries.id, sourceID: source.id) != nil
        {
            await runRefreshSeriesDetail(
                series: matchedSeries,
                taiyakuLibraryID: nil,
                reportErrorsWhenCached: false,
                flushPendingMarks: false
            )
            // The mark counted each group's tile again from stored volumes, which the load has now
            // put back, and a load in no group leaves those tiles as they are.
            try? catalogStore.recalculateGroupUnreadCounts(seriesID: matchedSeries.id)
            reloadFromStore(preservingLibraryMembership: true)
        } else {
            let read = beginRead(of: source)
            defer { endRead(read) }
            let isSaved = (try? await fetchAndStoreCatalog(
                of: source,
                revision: revision,
                timestamp: Date(),
                syncPendingFirst: false
            )) != nil
            if sourceRevision(for: source.id) == revision,
               sessionEpoch(for: source.id) == expectedEpoch
            {
                if isSaved { noteSavedRead(of: source) }
                reloadFromStore()
            }
        }
    }

    private func removeUnshownPositions(for deletedEditions: [(volumeID: String, editionKey: String)]) {
        guard !deletedEditions.isEmpty else { return }
        let keys = Set(deletedEditions.map { syncKey($0.volumeID, $0.editionKey) })
        unshownPositions.subtract(keys)
    }

    private func recalculateUnreadCount(forSeriesID seriesID: String) {
        try? catalogStore.recalculateUnreadCount(seriesID: seriesID)
    }

    /// Pushes unsynced local reading progress entries to their owning Taiyaku servers.
    ///
    /// Passes are isolated per source so an unreachable server never delays another source's
    /// sync or refresh, and repeated concurrent callers for the same source share the in-flight pass.
    public func syncPendingProgress(for sourceID: String? = nil) async {
        if let sourceID {
            await syncPendingProgressForSource(id: sourceID)
            return
        }
        let allSources = (try? catalogStore.fetchSources()) ?? sources
        let taiyakuIDs = allSources.filter { $0.kind == .taiyaku }.map(\.id)
        guard !taiyakuIDs.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            for id in taiyakuIDs {
                group.addTask {
                    await self.syncPendingProgressForSource(id: id)
                }
            }
        }
    }

    private func syncPendingProgressForSource(id sourceID: String) async {
        while let existing = activePendingProgressSyncTasks[sourceID] {
            // One from before the gate last closed has probably lost its connection. The next sends only what is left.
            let isReliable = existing.departures == foregroundGate.departuresInFront
            await existing.task.value
            if isReliable, existing.revision == sourceRevision(for: sourceID) {
                return
            }
        }
        let revision = sourceRevision(for: sourceID)
        let task = Task { @MainActor [weak self] in
            defer { self?.activePendingProgressSyncTasks.removeValue(forKey: sourceID) }
            await self?.runPendingProgressSync(forSourceID: sourceID)
        }
        activePendingProgressSyncTasks[sourceID] = ActivePendingSync(
            revision: revision, departures: foregroundGate.departuresInFront, task: task
        )
        await task.value
    }

    private func shouldDeferSyncForActiveHold(
        volumeID: String,
        isCompleted: Bool,
        mayHaveArrived: Bool
    ) -> Bool {
        guard progressHolds[volumeID] != nil else { return false }
        guard let openSession = activeReaderSession(for: volumeID),
              openSession.isUnreadHold,
              openSession.serverCheck == nil
        else {
            return true
        }
        // An unattempted finish omits `knew`; hold it during `.unread` until `checkServer` settles.
        return isCompleted && !mayHaveArrived
    }

    private func runPendingProgressSync(forSourceID sourceID: String) async {
        // Capture the source's address before any awaits so a move or deletion stops this pass,
        // while a credential update on the same address continues remaining rows with the new epoch.
        let startingSource = ((try? catalogStore.fetchSources()) ?? sources)
            .first(where: { $0.id == sourceID && $0.kind == .taiyaku })

        // Flush queued read/unread marks before checking unsynced turns so mark-only queues still send
        // and unread clears land before any subsequent page-turn PUT.
        await flushPendingLibraryMarks(forSourceID: sourceID)
        guard !Task.isCancelled else { return }

        guard let startingSource,
              let initialSource = ((try? catalogStore.fetchSources()) ?? sources)
                  .first(where: { $0.id == sourceID && $0.kind == .taiyaku }),
              !hasMoved(startingSource)
        else {
            return
        }

        guard let unsynced = try? progressStore.fetchUnsyncedStoredProgress(), !unsynced.isEmpty else {
            return
        }

        let sourceIDByVolumeID = (try? catalogStore.fetchSourceIDs(forVolumeIDs: unsynced.map(\.progress.volumeID))) ?? [:]
        let pendingForSource = unsynced.filter { stored in
            sourceIDByVolumeID[stored.progress.volumeID] == initialSource.id
                || stored.progress.volumeID.hasPrefix("\(initialSource.id):work:")
        }
        guard !pendingForSource.isEmpty else { return }

        var lastAdoptedEpoch: UInt64?
        pendingLoop: for stored in pendingForSource {
            guard !Task.isCancelled,
                  !hasMoved(initialSource),
                  let currentSource = ((try? catalogStore.fetchSources()) ?? sources)
                      .first(where: { $0.id == sourceID && $0.kind == .taiyaku })
            else {
                break
            }
            let entry = stored.progress
            if (try? catalogStore.hasPendingLibraryMark(volumeID: entry.volumeID)) == true {
                continue
            }
            let currentStored = (try? progressStore.fetchUnsyncedStoredProgress(
                volumeID: entry.volumeID,
                editionKey: entry.editionKey
            )) ?? stored
            if shouldDeferSyncForActiveHold(
                volumeID: entry.volumeID,
                isCompleted: currentStored.progress.isCompleted,
                mayHaveArrived: currentStored.metadata.mayHaveArrived
            ) {
                continue
            }
            let syncKey = "\(entry.volumeID)\0\(entry.editionKey)"
            if progressSyncTasks[syncKey] != nil {
                while let inFlight = progressSyncTasks[syncKey] {
                    await inFlight.value
                }
                guard !Task.isCancelled, !hasMoved(initialSource) else { break }
                continue
            }
            if activeReaderSession(for: entry.volumeID)?.offer != nil {
                continue
            }
            if !oldServerSources.contains(currentSource.id),
               !currentStored.metadata.isPreUpgrade,
               !(currentStored.progress.isCompleted && !currentStored.metadata.mayHaveArrived),
               let offers = try? progressStore.fetchPendingOffers(volumeID: entry.volumeID),
               offers.contains(where: { $0.refusedEditionKey == entry.editionKey })
            {
                continue
            }
            let rowEpoch = sessionEpoch(for: sourceID)
            let expectedGeneration = progressSyncGeneration[syncKey] ?? 0
            let send = Task {
                await syncProgressEntry(
                    currentStored.progress,
                    for: currentSource,
                    expectedGeneration: expectedGeneration,
                    expectedEpoch: rowEpoch,
                    reconcilingFirst: true
                )
            }
            pendingRowSends[syncKey] = send
            let outcome = await send.value
            pendingRowSends[syncKey] = nil
            if hasMoved(initialSource) || self.source(id: sourceID) == nil {
                break
            }
            switch outcome {
            case .done(let adopted):
                if adopted && sessionEpoch(for: sourceID) == rowEpoch {
                    lastAdoptedEpoch = rowEpoch
                }
            case .unreachable:
                break pendingLoop
            }
        }
        if let lastAdoptedEpoch, !hasMoved(initialSource), sessionEpoch(for: sourceID) == lastAdoptedEpoch {
            reloadFromStore()
        }
    }

    /// Sends one position to its server, reporting whether a newer server position replaced the
    /// local one or whether the server could not be reached at the transport level.
    ///
    /// On servers with checked saves, `PUT` carries `save` and `knew` (skipping the pre-PUT `GET`
    /// comparison) and handles `409 Conflict` via `PositionSaveCheck.classifyRefusal`. Old servers
    /// (`save == nil`) and pre-upgrade rows (`isPreUpgrade`) keep the pre-PUT comparison fallback.
    @discardableResult
    private func syncProgressEntry(
        _ entry: ReadingProgress,
        for source: Source,
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        reconcilingFirst: Bool,
        resendCount: Int = 0
    ) async -> ProgressSyncOutcome {
        guard !hasMoved(source),
              sessionEpoch(for: source.id) == expectedEpoch,
              let baseURL = source.baseURL
        else {
            return .done(adoptedServerPosition: false)
        }
        let syncKey = "\(entry.volumeID)\0\(entry.editionKey)"
        guard !Task.isCancelled,
              (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
        else {
            return .done(adoptedServerPosition: false)
        }
        // Flush any in-flight or queued library mark for this volume before PUT so an unread mark
        // clears server editions first; hold the PUT if the mark still cannot flush.
        while let markTask = libraryMarkTasks[entry.volumeID] {
            await markTask.value
            guard !Task.isCancelled,
                  sessionEpoch(for: source.id) == expectedEpoch,
                  (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
            else {
                return .done(adoptedServerPosition: false)
            }
        }
        while let markSend = inFlightLibraryMarkSends[entry.volumeID] {
            await markSend.task.value
            guard !Task.isCancelled,
                  sessionEpoch(for: source.id) == expectedEpoch,
                  (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
            else {
                return .done(adoptedServerPosition: false)
            }
        }
        if (try? catalogStore.hasPendingLibraryMark(volumeID: entry.volumeID)) == true {
            await flushPendingLibraryMarks(forSourceID: source.id)
            guard !Task.isCancelled,
                  sessionEpoch(for: source.id) == expectedEpoch,
                  (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
            else {
                return .done(adoptedServerPosition: false)
            }
            if (try? catalogStore.hasPendingLibraryMark(volumeID: entry.volumeID)) == true {
                return .unreachable
            }
        }
        guard let initialStored = try? progressStore.fetchUnsyncedStoredProgress(
            volumeID: entry.volumeID,
            editionKey: entry.editionKey
        ) else {
            return .done(adoptedServerPosition: false)
        }
        var progress = initialStored.progress
        var metadata = initialStored.metadata
        if shouldDeferSyncForActiveHold(
            volumeID: progress.volumeID,
            isCompleted: progress.isCompleted,
            mayHaveArrived: metadata.mayHaveArrived
        ) || activeReaderSession(for: progress.volumeID)?.offer != nil {
            return .done(adoptedServerPosition: false)
        }
        let slug = TaiyakuClient.workSlug(fromVolumeID: progress.volumeID, sourceID: source.id)
        let initialAuthHeader = authHeader(for: source)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )

        var detailWasCached = workDetailCache[progress.volumeID] != nil
        var detail: TaiyakuWorkDetail
        do {
            guard let fetched = try await fetchWorkDetailCached(
                volumeID: progress.volumeID,
                slug: slug,
                source: source,
                client: client,
                expectedEpoch: expectedEpoch
            ) else {
                return .done(adoptedServerPosition: false)
            }
            detail = fetched
        } catch {
            guard sessionEpoch(for: source.id) == expectedEpoch else {
                return .done(adoptedServerPosition: false)
            }
            if Self.isPermanentNotFound(error), !hasMoved(source), authHeader(for: source) == initialAuthHeader {
                clearNeedsSyncForPermanentFailure(progress)
                return .done(adoptedServerPosition: false)
            }
            return Self.isConnectionFailure(error) ? .unreachable : .done(adoptedServerPosition: false)
        }

        guard !Task.isCancelled,
              sessionEpoch(for: source.id) == expectedEpoch,
              (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
        else {
            return .done(adoptedServerPosition: false)
        }

        var useCheckedSaves = !oldServerSources.contains(source.id) && !metadata.isPreUpgrade
        let skipPrePutReconcile = checkedSaveSources.contains(source.id) && !metadata.isPreUpgrade

        if !skipPrePutReconcile && reconcilingFirst {
            let preFetchConfirmedSeq = (try? progressStore.maxConfirmedSaveSequence(volumeID: progress.volumeID)) ?? 0
            let remoteState: TaiyakuProgressState
            do {
                remoteState = try await fetchProgressState(of: progress.volumeID, slug: slug, client: client)
            } catch {
                guard sessionEpoch(for: source.id) == expectedEpoch else {
                    return .done(adoptedServerPosition: false)
                }
                if Self.isPermanentNotFound(error), !hasMoved(source), authHeader(for: source) == initialAuthHeader {
                    clearNeedsSyncForPermanentFailure(progress)
                    return .done(adoptedServerPosition: false)
                }
                return Self.isConnectionFailure(error) ? .unreachable : .done(adoptedServerPosition: false)
            }
            let positions = remoteState.positions
            guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                return .done(adoptedServerPosition: false)
            }
            if positions.contains(where: { $0.save == nil }) {
                oldServerSources.insert(source.id)
                checkedSaveSources.remove(source.id)
            } else if !positions.isEmpty || remoteState.cleared != nil {
                checkedSaveSources.insert(source.id)
                oldServerSources.remove(source.id)
            }
            guard !Task.isCancelled,
                  (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration,
                  // The caller's snapshot can predate a save that has since replaced or synced this row.
                  let currentStored = try? progressStore.fetchUnsyncedStoredProgress(
                      volumeID: progress.volumeID,
                      editionKey: progress.editionKey
                  )
            else {
                return .done(adoptedServerPosition: false)
            }
            progress = currentStored.progress
            metadata = currentStored.metadata
            useCheckedSaves = !oldServerSources.contains(source.id) && !metadata.isPreUpgrade

            // Only run timestamp reconciliation for old servers or pre-upgrade rows;
            // once the server is confirmed to send save ids, let the atomic PUT check decide.
            if (!checkedSaveSources.contains(source.id) || metadata.isPreUpgrade),
               let position = positions.first(where: { $0.edition == progress.editionKey })
            {
                let volume = try? catalogStore.fetchVolume(id: progress.volumeID, includeEPUB: true)
                let outcome = reconcileServerPosition(
                    position,
                    detail: detail,
                    edition: volume?.editions.first(where: { $0.key == progress.editionKey }),
                    volumeID: progress.volumeID
                )
                switch outcome {
                case .localIsNewer:
                    if let serverSave = position.save, !oldServerSources.contains(source.id) {
                        try? progressStore.recordServerPositionKnown(
                            volumeID: progress.volumeID,
                            sourceID: source.id,
                            editionKey: position.edition,
                            saveID: serverSave,
                            seqFloor: preFetchConfirmedSeq
                        )
                    }
                    if let refreshed = try? progressStore.fetchUnsyncedStoredProgress(
                        volumeID: progress.volumeID,
                        editionKey: progress.editionKey
                    ) {
                        progress = refreshed.progress
                        metadata = refreshed.metadata
                    }
                    if metadata.isPreUpgrade && !oldServerSources.contains(source.id) {
                        metadata = upgradePreUpgradeRow(progress)
                        useCheckedSaves = true
                    }
                case .samePlace:
                    if let serverSave = position.save, !oldServerSources.contains(source.id) {
                        try? progressStore.recordServerPositionKnown(
                            volumeID: progress.volumeID,
                            sourceID: source.id,
                            editionKey: position.edition,
                            saveID: serverSave,
                            seqFloor: preFetchConfirmedSeq
                        )
                    }
                    return .done(adoptedServerPosition: false)
                case .conflict(let remote):
                    if let serverSave = position.save, !oldServerSources.contains(source.id) {
                        let answerEntries = positions.saveAnswerEntries
                        try? progressStore.savePendingOffer(PendingPositionOffer(
                            volumeID: progress.volumeID,
                            sourceID: source.id,
                            refusedEditionKey: progress.editionKey,
                            offeredPosition: remote,
                            offeredSaveID: serverSave,
                            answerPositions: answerEntries,
                            seqFloor: preFetchConfirmedSeq,
                            offeredClearedID: remoteState.cleared
                        ))
                    }
                    return .done(adoptedServerPosition: false)
                case .unknown:
                    return .done(adoptedServerPosition: false)
                case .serverIsNewer:
                    return .done(adoptedServerPosition: true)
                }
            } else if metadata.isPreUpgrade && checkedSaveSources.contains(source.id) {
                metadata = upgradePreUpgradeRow(progress)
                useCheckedSaves = true
            }
        } else if useCheckedSaves {
            guard !Task.isCancelled,
                  !hasMoved(source),
                  sessionEpoch(for: source.id) == expectedEpoch,
                  (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration,
                  let currentStored = try? progressStore.fetchUnsyncedStoredProgress(
                      volumeID: progress.volumeID,
                      editionKey: progress.editionKey
                  )
            else {
                return .done(adoptedServerPosition: false)
            }
            progress = currentStored.progress
            metadata = currentStored.metadata
        }

        // Re-verify once against a fresh work detail if the cached sidecar lacks this edition or reports 0 pages.
        if detail.editions[progress.editionKey] == nil || detail.editions[progress.editionKey]?.totalPages == 0 {
            if detailWasCached {
                detailWasCached = false
                workDetailCache.removeValue(forKey: progress.volumeID)
                do {
                    guard let fresh = try await fetchWorkDetailCached(
                        volumeID: progress.volumeID,
                        slug: slug,
                        source: source,
                        client: client,
                        expectedEpoch: expectedEpoch
                    ) else {
                        return .done(adoptedServerPosition: false)
                    }
                    detail = fresh
                } catch {
                    guard sessionEpoch(for: source.id) == expectedEpoch else {
                        return .done(adoptedServerPosition: false)
                    }
                    if Self.isPermanentNotFound(error), !hasMoved(source), authHeader(for: source) == initialAuthHeader {
                        clearNeedsSyncForPermanentFailure(progress)
                        return .done(adoptedServerPosition: false)
                    }
                    return Self.isConnectionFailure(error) ? .unreachable : .done(adoptedServerPosition: false)
                }
            }
            guard sessionEpoch(for: source.id) == expectedEpoch else {
                return .done(adoptedServerPosition: false)
            }
            if detail.editions[progress.editionKey] == nil || detail.editions[progress.editionKey]?.totalPages == 0 {
                if !hasMoved(source), authHeader(for: source) == initialAuthHeader {
                    clearNeedsSyncForPermanentFailure(progress)
                }
                return .done(adoptedServerPosition: false)
            }
        }

        guard !Task.isCancelled,
              !hasMoved(source),
              sessionEpoch(for: source.id) == expectedEpoch,
              (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration,
              !shouldDeferSyncForActiveHold(
                  volumeID: progress.volumeID,
                  isCompleted: progress.isCompleted,
                  mayHaveArrived: metadata.mayHaveArrived
              ),
              activeReaderSession(for: progress.volumeID)?.offer == nil
        else {
            return .done(adoptedServerPosition: false)
        }

        let isOldServer = oldServerSources.contains(source.id)
        let anchorOverride = metadata.anchor.map(TaiyakuMemberPageDTO.init)
        let saveToSend = metadata.saveID
        let includeKnew = useCheckedSaves && !isOldServer && !(progress.isCompleted && !metadata.mayHaveArrived)
        let knewToSend: PositionSaveKnewMap? = includeKnew ? (metadata.turnKnew ?? [:]) : nil
        let includeKnewClear = useCheckedSaves && !isOldServer
        let knewClearToSend: KnewClearWire = includeKnewClear
            ? (metadata.knewClear.map(KnewClearWire.id) ?? .null)
            : .absent

        let bookRevisionOverride = (progress.isCompleted && progress.bookLocator?.blockIndex != nil)
            ? cachedBookProgressRevision(forVolumeID: progress.volumeID, editionKey: progress.editionKey)
            : nil
        guard let payload = makeProgressPayload(
            for: progress,
            detail: detail,
            anchorOverride: anchorOverride,
            save: saveToSend,
            knew: knewToSend,
            knewClear: knewClearToSend,
            bookRevisionOverride: bookRevisionOverride
        ) else {
            if !hasMoved(source), sessionEpoch(for: source.id) == expectedEpoch {
                clearNeedsSyncForPermanentFailure(progress)
            }
            return .done(adoptedServerPosition: false)
        }
        let prePutConfirmedSeq = (try? progressStore.maxConfirmedSaveSequence(volumeID: progress.volumeID)) ?? 0
        let sent = SentPosition(slot: payload.slot, isFinished: payload.end != nil)
        sentPositions[syncKey, default: SentPositions()].send(sent)
        if let saveID = saveToSend, !isOldServer {
            try? progressStore.recordOwnSaveSent(
                volumeID: progress.volumeID,
                sourceID: source.id,
                editionKey: progress.editionKey,
                saveID: saveID,
                seq: metadata.saveSeq
            )
        }

        do {
            let putResult = try await client.putProgress(
                work: slug,
                edition: payload.edition,
                slot: payload.slot,
                at: payload.at,
                end: payload.end,
                save: payload.save,
                knew: payload.knew,
                knewClear: payload.knewClear
            )
            // Drop responses from a deleted source or previous credential session before mutating store state.
            guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                return .done(adoptedServerPosition: false)
            }

            switch putResult {
            case .saved:
                sentPositions[syncKey]?.confirm(sent)
                confirmedSends[progress.volumeID, default: 0] += 1
                turnBaselines[syncKey] = nil
                if let saveID = saveToSend, !isOldServer {
                    try? progressStore.recordOwnSaveConfirmed(
                        volumeID: progress.volumeID,
                        sourceID: source.id,
                        editionKey: progress.editionKey,
                        saveID: saveID,
                        seq: metadata.saveSeq
                    )
                }
                try? progressStore.clearPendingOffers(
                    volumeID: progress.volumeID,
                    targetingEditionKey: progress.editionKey
                )
                guard !Task.isCancelled,
                      (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
                else {
                    return .done(adoptedServerPosition: false)
                }
                unshownPositions.remove(syncKey)

                if progress.isCompleted,
                   progress.totalPages == 0,
                   let realTotal = detail.editions[progress.editionKey]?.totalPages,
                   realTotal > 0,
                   let current = try? progressStore.fetchStoredProgress(
                       volumeID: progress.volumeID,
                       editionKey: progress.editionKey
                   ),
                   abs(current.progress.updatedAt.timeIntervalSince1970 - progress.updatedAt.timeIntervalSince1970) < 0.001
                {
                    let repaired = ReadingProgress(
                        volumeID: progress.volumeID,
                        editionKey: progress.editionKey,
                        pageIndex: max(0, realTotal - 1),
                        totalPages: realTotal,
                        isCompleted: true,
                        updatedAt: progress.updatedAt,
                        bookLocator: progress.bookLocator
                    )
                    let preservedMeta: PendingProgressSaveMetadata? = current.metadata.isPreUpgrade ? nil : current.metadata
                    try? progressStore.saveProgress(repaired, needsSync: true, metadata: preservedMeta)
                }
                try? progressStore.markSynced(
                    volumeID: progress.volumeID,
                    editionKey: progress.editionKey,
                    ifUpdatedAtAtMost: progress.updatedAt
                )
                return .done(adoptedServerPosition: false)

            case .conflict(let state):
                let answer = state.positions
                sentPositions[syncKey]?.withdraw(sent)
                if let saveID = saveToSend {
                    try? progressStore.withdrawUnconfirmedOwnSave(
                        volumeID: progress.volumeID,
                        editionKey: progress.editionKey,
                        saveID: saveID
                    )
                    if progress.isCompleted {
                        try? progressStore.markMayHaveArrived(
                            volumeID: progress.volumeID,
                            editionKey: progress.editionKey,
                            saveID: saveID
                        )
                    }
                }
                guard sessionEpoch(for: source.id) == expectedEpoch,
                      !hasMoved(source)
                else {
                    return .done(adoptedServerPosition: false)
                }
                let generationMatches = (progressSyncGeneration[syncKey] ?? 0) == expectedGeneration
                guard !Task.isCancelled || !generationMatches else {
                    return .done(adoptedServerPosition: false)
                }
                if answer.contains(where: { $0.save == nil }) {
                    if !Task.isCancelled && generationMatches {
                        oldServerSources.insert(source.id)
                        checkedSaveSources.remove(source.id)
                    }
                    return .done(adoptedServerPosition: false)
                }
                if !Task.isCancelled && generationMatches {
                    checkedSaveSources.insert(source.id)
                    oldServerSources.remove(source.id)
                }
                return await handleCheckedSaveConflict(
                    answer: answer,
                    cleared: state.cleared,
                    progress: progress,
                    metadata: metadata,
                    saveID: saveToSend ?? "",
                    detail: detail,
                    source: source,
                    expectedGeneration: expectedGeneration,
                    expectedEpoch: expectedEpoch,
                    observationSeqFloor: prePutConfirmedSeq,
                    resendCount: resendCount
                )
            }
        } catch {
            guard sessionEpoch(for: source.id) == expectedEpoch else {
                return .done(adoptedServerPosition: false)
            }
            let mayHaveArrived = Self.mayHaveArrived(despite: error)
            if !mayHaveArrived {
                // Keep `saveID` in `unconfirmed_own` when an earlier attempt may have reached the server.
                if !metadata.mayHaveArrived {
                    sentPositions[syncKey]?.withdraw(sent)
                    if let saveID = saveToSend, !isOldServer {
                        try? progressStore.withdrawUnconfirmedOwnSave(
                            volumeID: progress.volumeID,
                            editionKey: progress.editionKey,
                            saveID: saveID
                        )
                    }
                }
            } else if let saveID = saveToSend, !isOldServer {
                try? progressStore.markMayHaveArrived(
                    volumeID: progress.volumeID,
                    editionKey: progress.editionKey,
                    saveID: saveID
                )
            }
            if Self.isPermanentNotFound(error),
               detailWasCached,
               resendCount == 0,
               !hasMoved(source),
               authHeader(for: source) == initialAuthHeader
            {
                workDetailCache.removeValue(forKey: progress.volumeID)
                return await syncProgressEntry(
                    progress,
                    for: source,
                    expectedGeneration: expectedGeneration,
                    expectedEpoch: expectedEpoch,
                    reconcilingFirst: false,
                    resendCount: resendCount + 1
                )
            }
            if Self.isPermanentNotFound(error) || Self.isUnmappedPositionError(error),
               !hasMoved(source),
               authHeader(for: source) == initialAuthHeader
            {
                clearNeedsSyncForPermanentFailure(progress)
                return .done(adoptedServerPosition: false)
            }
            if Self.isConnectionFailure(error) {
                return .unreachable
            }
        }
        return .done(adoptedServerPosition: false)
    }

    private func handleCheckedSaveConflict(
        answer: [TaiyakuPositionDTO],
        cleared: String?,
        progress: ReadingProgress,
        metadata: PendingProgressSaveMetadata,
        saveID: String,
        detail: TaiyakuWorkDetail,
        source: Source,
        expectedGeneration: UInt64,
        expectedEpoch: UInt64,
        observationSeqFloor: Int64,
        resendCount: Int
    ) async -> ProgressSyncOutcome {
        let key = syncKey(progress.volumeID, progress.editionKey)
        guard sessionEpoch(for: source.id) == expectedEpoch,
              !hasMoved(source),
              (try? catalogStore.hasPendingLibraryMark(volumeID: progress.volumeID)) != true
        else {
            return .done(adoptedServerPosition: false)
        }
        let generationMatches = (progressSyncGeneration[key] ?? 0) == expectedGeneration
        guard !Task.isCancelled || !generationMatches else {
            return .done(adoptedServerPosition: false)
        }
        let evaluatedProgress: ReadingProgress
        let evaluatedSaveID: String
        let evaluatedMetadata: PendingProgressSaveMetadata
        if generationMatches {
            evaluatedProgress = progress
            evaluatedSaveID = saveID
            evaluatedMetadata = metadata
        } else if let currentStored = try? progressStore.fetchUnsyncedStoredProgress(
            volumeID: progress.volumeID,
            editionKey: progress.editionKey
        ),
                  !(currentStored.progress.isCompleted && !currentStored.metadata.mayHaveArrived),
                  let currentSaveID = currentStored.metadata.saveID
        {
            evaluatedProgress = currentStored.progress
            evaluatedSaveID = currentSaveID
            evaluatedMetadata = currentStored.metadata
        } else {
            return .done(adoptedServerPosition: false)
        }

        let volumeEditions = (try? catalogStore.fetchVolume(id: evaluatedProgress.volumeID, includeEPUB: true))?.editions ?? []
        let refusedMediaKind = editionMediaKind(
            for: evaluatedProgress.editionKey,
            detail: detail,
            fallbackEditions: volumeEditions
        )
        let openSession = activeReaderSession(
            for: evaluatedProgress.volumeID,
            editionKey: evaluatedProgress.editionKey,
            mediaKind: refusedMediaKind
        )
        if Task.isCancelled {
            guard !generationMatches,
                  let openSession,
                  openSession.offer == nil
            else {
                return .done(adoptedServerPosition: false)
            }
        }
        let context = (try? progressStore.fetchRefusalContext(
            volumeID: evaluatedProgress.volumeID,
            saveSeq: evaluatedMetadata.saveSeq,
            excludingSaveID: evaluatedSaveID,
            editionKey: evaluatedProgress.isCompleted ? evaluatedProgress.editionKey : nil
        )) ?? (laterOwn: [], unconfirmedOwn: [:], isNewest: true)
        let isVolumeSuperseded: Bool
        if evaluatedProgress.isCompleted {
            let volumeContext = (try? progressStore.fetchRefusalContext(
                volumeID: evaluatedProgress.volumeID,
                saveSeq: evaluatedMetadata.saveSeq,
                excludingSaveID: evaluatedSaveID
            )) ?? (laterOwn: [], unconfirmedOwn: [:], isNewest: true)
            isVolumeSuperseded = !volumeContext.isNewest
        } else {
            isVolumeSuperseded = !context.isNewest
        }

        var effectiveKnew = mergingOwnSaves(
            into: evaluatedMetadata.turnKnew,
            matching: answer,
            volumeID: evaluatedProgress.volumeID,
            seqAtMost: evaluatedMetadata.saveSeq,
            excludingSaveID: evaluatedSaveID,
            unboundedExceptEdition: evaluatedProgress.isCompleted ? evaluatedProgress.editionKey : nil
        )
        if isVolumeSuperseded {
            // A volume-superseded turn must not re-offer a server position this device already confirmed known;
            // non-finishes drop on Row 7 while a superseded finish resends at its original saveSeq.
            effectiveKnew = mergingConfirmedKnownSaves(
                into: effectiveKnew,
                matching: answer,
                volumeID: evaluatedProgress.volumeID
            )
        }
        let refusalPositions: [PositionSaveRefusalPosition] = answer.compactMap { pos in
            guard let posSave = pos.save else { return nil }
            let mapped = mappedReadingProgress(
                from: pos,
                detail: detail,
                editions: volumeEditions,
                volumeID: evaluatedProgress.volumeID
            )
            let onScreen = openSession.flatMap { session in
                mapped.map { session.isPositionOnScreen($0) }
            } ?? false
            return PositionSaveRefusalPosition(
                edition: pos.edition,
                save: posSave,
                finished: pos.end != nil,
                onScreen: onScreen
            )
        }

        let refusalCase = PositionSaveRefusalCase(
            answer: refusalPositions,
            cleared: cleared,
            save: PositionSaveRefusalSave(
                edition: evaluatedProgress.editionKey,
                id: evaluatedSaveID,
                knew: effectiveKnew,
                knewClear: evaluatedMetadata.knewClear
            ),
            laterOwn: context.laterOwn,
            unconfirmedOwn: context.unconfirmedOwn,
            openReader: openSession != nil,
            isNewest: context.isNewest
        )

        let refusalAction = PositionSaveCheck.classifyRefusal(refusalCase)
        if !generationMatches {
            guard case .offer = refusalAction else {
                return .done(adoptedServerPosition: false)
            }
        }

        switch refusalAction {
        case .ignore:
            try? progressStore.markSynced(
                volumeID: progress.volumeID,
                editionKey: progress.editionKey,
                ifUpdatedAtAtMost: progress.updatedAt
            )
            return .done(adoptedServerPosition: false)

        case .acceptOnScreen(let edition, let serverSave):
            let seqFloor = max(observationSeqFloor, metadata.saveSeq)
            try? progressStore.recordServerPositionKnown(
                volumeID: progress.volumeID,
                sourceID: source.id,
                editionKey: edition,
                saveID: serverSave,
                seqFloor: seqFloor
            )
            if let cleared {
                try? progressStore.recordServerClearKnown(
                    volumeID: progress.volumeID,
                    sourceID: source.id,
                    clearID: cleared,
                    seqFloor: seqFloor
                )
            }
            try? progressStore.clearPendingOffer(
                volumeID: progress.volumeID,
                refusedEditionKey: progress.editionKey
            )
            try? progressStore.markSynced(
                volumeID: progress.volumeID,
                editionKey: progress.editionKey,
                ifUpdatedAtAtMost: progress.updatedAt
            )
            openSession?.handleRefusalAcceptedOnScreen(edition: progress.editionKey)
            return .done(adoptedServerPosition: false)

        case .offer(let edition, let serverSave):
            guard let offeredDTO = answer.first(where: { $0.edition == edition }),
                  let offeredProgress = mappedReadingProgress(
                      from: offeredDTO,
                      detail: detail,
                      editions: volumeEditions,
                      volumeID: progress.volumeID
                  )
            else {
                return .done(adoptedServerPosition: false)
            }
            let answerEntries = answer.saveAnswerEntries
            let pendingOffer = PendingPositionOffer(
                volumeID: progress.volumeID,
                sourceID: source.id,
                refusedEditionKey: progress.editionKey,
                offeredPosition: offeredProgress,
                offeredSaveID: serverSave,
                answerPositions: answerEntries,
                seqFloor: observationSeqFloor,
                offeredClearedID: cleared
            )
            try? progressStore.savePendingOffer(pendingOffer)
            cancelVolumeProgressSyncTasks(
                volumeID: progress.volumeID,
                excludingEdition: generationMatches ? progress.editionKey : nil
            )
            if let openSession {
                openSession.handleLiveRefusal(offer: pendingOffer)
            }
            return .done(adoptedServerPosition: false)

        case .resend(let dropEditions):
            guard resendCount < 2 else {
                return .done(adoptedServerPosition: false)
            }
            if !dropEditions.isEmpty {
                try? progressStore.dropKnownEditions(
                    volumeID: progress.volumeID,
                    editions: dropEditions,
                    seqFloor: metadata.saveSeq
                )
            }
            let newKnew = (try? progressStore.buildTurnKnew(volumeID: progress.volumeID)) ?? [:]
            let newSaveID = PositionSaveID.generate()
            // Keep a volume-superseded finish at its original saveSeq so resending it does not
            // enter `laterOwn` of a newer unsynced turn in another edition.
            let newSeq = isVolumeSuperseded
                ? metadata.saveSeq
                : ((try? progressStore.nextSaveSequence(volumeID: progress.volumeID)) ?? (metadata.saveSeq + 1))
            var resolvedClear: String?
            if let cleared {
                let clearSeqFloor = max(observationSeqFloor, metadata.saveSeq)
                try? progressStore.recordServerClearKnown(
                    volumeID: progress.volumeID,
                    sourceID: source.id,
                    clearID: cleared,
                    seqFloor: clearSeqFloor
                )
                resolvedClear = (try? progressStore.fetchKnownClear(volumeID: progress.volumeID)) ?? cleared
            }
            let updated = (try? progressStore.updatePendingTurnMetadata(
                volumeID: progress.volumeID,
                editionKey: progress.editionKey,
                expectedSaveID: saveID,
                newSaveID: newSaveID,
                newKnew: newKnew,
                newKnewClear: resolvedClear,
                newSeq: newSeq,
                mayHaveArrived: progress.isCompleted
            )) ?? false
            guard updated else {
                return .done(adoptedServerPosition: false)
            }
            return await syncProgressEntry(
                progress,
                for: source,
                expectedGeneration: expectedGeneration,
                expectedEpoch: expectedEpoch,
                reconcilingFirst: false,
                resendCount: resendCount + 1
            )

        case .drop:
            if let cleared {
                let clearSeqFloor = max(observationSeqFloor, metadata.saveSeq)
                try? progressStore.recordServerClearKnown(
                    volumeID: progress.volumeID,
                    sourceID: source.id,
                    clearID: cleared,
                    seqFloor: clearSeqFloor
                )
            }
            try? progressStore.clearPendingOffer(
                volumeID: progress.volumeID,
                refusedEditionKey: progress.editionKey
            )
            if context.isNewest {
                let goneEditions: [String]
                if answer.isEmpty {
                    goneEditions = Array((metadata.turnKnew ?? [:]).keys)
                } else {
                    goneEditions = [progress.editionKey]
                }
                if !goneEditions.isEmpty {
                    try? progressStore.dropKnownEditions(
                        volumeID: progress.volumeID,
                        editions: goneEditions,
                        seqFloor: metadata.saveSeq
                    )
                }
                let deleted = (try? progressStore.deleteProgress(
                    volumeID: progress.volumeID,
                    editionKey: progress.editionKey,
                    ifSaveID: saveID
                )) ?? false
                if answer.isEmpty,
                   ((try? progressStore.fetchProgress(volumeID: progress.volumeID)) ?? []).isEmpty
                {
                    try? catalogStore.setServerReadState(.unread, forVolumeID: progress.volumeID)
                    try? catalogStore.setReadHere(nil, forVolumeID: progress.volumeID)
                    if let vol = try? catalogStore.fetchVolume(id: progress.volumeID, includeEPUB: true) {
                        recalculateUnreadCount(forSeriesID: vol.seriesID)
                    }
                }
                return .done(adoptedServerPosition: deleted)
            }
            try? progressStore.markSynced(
                volumeID: progress.volumeID,
                editionKey: progress.editionKey,
                ifUpdatedAtAtMost: progress.updatedAt
            )
            return .done(adoptedServerPosition: false)
        }
    }

    private func upgradePreUpgradeRow(_ progress: ReadingProgress) -> PendingProgressSaveMetadata {
        let newSaveID = PositionSaveID.generate()
        let newSeq = (try? progressStore.nextSaveSequence(volumeID: progress.volumeID)) ?? 0
        let newKnew = (try? progressStore.buildTurnKnew(volumeID: progress.volumeID)) ?? [:]
        let knewClear = (try? progressStore.fetchKnownClear(volumeID: progress.volumeID)) ?? nil
        let anchor = captureMemberPageAnchor(for: progress)
        let upgraded = PendingProgressSaveMetadata(
            saveID: newSaveID,
            turnKnew: newKnew,
            mayHaveArrived: false,
            anchor: anchor,
            saveSeq: newSeq,
            knewClear: knewClear
        )
        try? progressStore.saveProgress(progress, needsSync: true, metadata: upgraded)
        return upgraded
    }

    private func captureMemberPageAnchor(for progress: ReadingProgress) -> MemberPageAnchor? {
        if let detail = workDetailCache[progress.volumeID],
           let sidecarEdition = detail.editions[progress.editionKey],
           !sidecarEdition.isBook,
           let slot = sidecarEdition.slotIndex(
               forPage: progress.pageIndex,
               isCompleted: progress.isCompleted,
               reading: detail.work.reading
           )
        {
            return sidecarEdition.memberPage(forSlot: slot, reading: detail.work.reading)?.anchor
        }
        if let layout = try? progressStore.fetchEditionLayout(
            volumeID: progress.volumeID,
            editionKey: progress.editionKey
        ),
           !layout.isBook,
           let slot = layout.slotIndex(forPage: progress.pageIndex, isCompleted: progress.isCompleted)
        {
            return layout.memberPage(forSlot: slot)
        }
        return nil
    }

    private func persistEditionLayouts(from detail: TaiyakuWorkDetail, volumeID: String, sourceID: String) {
        let layouts = detail.editions.mapValues { $0.persistedLayout(reading: detail.work.reading) }
        try? progressStore.saveEditionLayouts(layouts, volumeID: volumeID, sourceID: sourceID)
    }

    func persistWorkDetail(_ detail: TaiyakuWorkDetail, volumeID: String, sourceID: String) {
        persistEditionLayouts(from: detail, volumeID: volumeID, sourceID: sourceID)
        if let encoded = try? JSONEncoder().encode(detail) {
            try? progressStore.saveWorkDetailJSON(encoded, volumeID: volumeID, sourceID: sourceID)
        }
    }

    /// Returns cached work detail from memory or persisted JSON without warming `workDetailCache`,
    /// so sync paths still know when a fresh server fetch has not occurred in this session.
    private func cachedWorkDetail(forVolumeID volumeID: String) -> TaiyakuWorkDetail? {
        workDetailCache[volumeID] ?? persistedWorkDetail(forVolumeID: volumeID)
    }

    private func persistedWorkDetail(forVolumeID volumeID: String) -> TaiyakuWorkDetail? {
        guard let data = try? progressStore.fetchWorkDetailJSON(volumeID: volumeID) else {
            return nil
        }
        return try? JSONDecoder().decode(TaiyakuWorkDetail.self, from: data)
    }

    private func clearSyncMemory(forSourceID sourceID: String, knownVolumeIDs: Set<String> = []) {
        let matchedVolumeIDs = knownVolumeIDs.union(syncMemoryVolumeIDs(forSourceID: sourceID))
        let workPrefix = "\(sourceID):work:"
        let volPrefix = "\(sourceID):vol:"
        func matchesVolume(_ volumeID: String) -> Bool {
            matchedVolumeIDs.contains(volumeID)
                || volumeID.hasPrefix(workPrefix)
                || volumeID.hasPrefix(volPrefix)
        }
        func matchesSyncKey(_ key: String) -> Bool {
            volumeID(fromSyncKey: key).map(matchesVolume) ?? false
        }
        sentPositions = sentPositions.filter { !matchesSyncKey($0.key) }
        turnBaselines = turnBaselines.filter { !matchesSyncKey($0.key) }
        latestPositionTimes = latestPositionTimes.filter { !matchesSyncKey($0.key) }
        unshownPositions = unshownPositions.filter { !matchesSyncKey($0) }
        confirmedSends = confirmedSends.filter { !matchesVolume($0.key) }
        confirmedMarks = confirmedMarks.filter { !matchesVolume($0.key) }
    }

    private func cancelVolumeProgressSyncTasks(volumeID: String, excludingEdition: String? = nil) {
        let prefix = "\(volumeID)\0"
        let excludedKey = excludingEdition.map { syncKey(volumeID, $0) }
        for (key, task) in progressSyncTasks where key.hasPrefix(prefix) && key != excludedKey {
            task.cancel()
            progressSyncTasks.removeValue(forKey: key)
            progressSyncGeneration[key] = (progressSyncGeneration[key] ?? 0) &+ 1
        }
    }

    private func clearNeedsSyncForPermanentFailure(_ progress: ReadingProgress) {
        try? progressStore.markSynced(
            volumeID: progress.volumeID,
            editionKey: progress.editionKey,
            ifUpdatedAtAtMost: progress.updatedAt
        )
        try? progressStore.clearPendingOffer(
            volumeID: progress.volumeID,
            refusedEditionKey: progress.editionKey
        )
    }

    private nonisolated static func isPermanentNotFound(_ error: Error) -> Bool {
        if case TaiyakuAPIError.httpStatus(404, _) = error {
            return true
        }
        return false
    }

    private nonisolated static func isUnmappedPositionError(_ error: Error) -> Bool {
        if case TaiyakuAPIError.unmappedPosition = error {
            return true
        }
        return false
    }

    private func mappedReadingProgress(
        from position: TaiyakuPositionDTO,
        detail: TaiyakuWorkDetail,
        editions: [Edition],
        volumeID: String
    ) -> ReadingProgress? {
        guard let sidecarEdition = detail.editions[position.edition] else { return nil }
        var remote = TaiyakuClient.readingProgress(from: position, detail: detail, volumeID: volumeID)
        let edition = editions.first(where: { $0.key == position.edition })
        if remote.totalPages == 0 {
            remote.totalPages = edition?.pageCount ?? 0
        }
        if (edition?.mediaKind == .epub || sidecarEdition.isBook),
           remote.bookLocator == nil,
           remote.totalPages > 0
        {
            remote.bookLocator = Self.proportionalBookLocator(
                pageIndex: remote.pageIndex,
                totalPages: remote.totalPages
            )
        }
        return remote
    }

    /// Whether `error` indicates the server could not be reached at the transport level, as opposed
    /// to an HTTP refusal (such as 404 or 409) for a single volume.
    nonisolated static func isConnectionFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        switch urlError.code {
        case .timedOut,
             .cannotFindHost,
             .cannotConnectToHost,
             .networkConnectionLost,
             .dnsLookupFailed,
             .notConnectedToInternet,
             .internationalRoamingOff,
             .callIsActive,
             .dataNotAllowed,
             .cannotLoadFromNetwork,
             .resourceUnavailable,
             .secureConnectionFailed,
             .serverCertificateHasBadDate,
             .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid,
             .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    /// Whether the server may have carried out a request that failed with `error`.
    nonisolated static func mayHaveArrived(despite error: Error) -> Bool {
        if isCancellationError(error) {
            return true
        }
        switch error {
        case URLError.timedOut, URLError.networkConnectionLost:
            return true
        // A proxy answers with these when it loses the server, which may have stored the position by then.
        case TaiyakuAPIError.httpStatus(502, _), TaiyakuAPIError.httpStatus(504, _):
            return true
        default:
            return false
        }
    }

    private func fetchWorkDetailCached(
        volumeID: String,
        slug: String,
        source: Source,
        client: TaiyakuClient,
        expectedEpoch: UInt64? = nil
    ) async throws -> TaiyakuWorkDetail? {
        let epoch = expectedEpoch ?? sessionEpoch(for: source.id)
        guard sessionEpoch(for: source.id) == epoch, !hasMoved(source) else { return nil }
        if let cached = workDetailCache[volumeID] {
            return cached
        }
        let fetched = try await client.fetchWorkDetail(slug: slug)
        guard sessionEpoch(for: source.id) == epoch, !hasMoved(source) else { return nil }
        workDetailCache[volumeID] = fetched
        persistWorkDetail(fetched, volumeID: volumeID, sourceID: source.id)
        return fetched
    }

    private func workDetail(
        volumeID: String,
        slug: String,
        source: Source,
        client: TaiyakuClient,
        expectedEpoch: UInt64? = nil
    ) async -> TaiyakuWorkDetail? {
        try? await fetchWorkDetailCached(
            volumeID: volumeID,
            slug: slug,
            source: source,
            client: client,
            expectedEpoch: expectedEpoch
        )
    }

    /// Reads the server's positions for a volume.
    ///
    /// A send that lands while they are read can be missing from them. The place before it would then look
    /// like one from another device, so they are read again.
    private func fetchProgressState(
        of volumeID: String,
        slug: String,
        client: TaiyakuClient
    ) async throws -> TaiyakuProgressState {
        while true {
            let sends = confirmedSends[volumeID]
            let state = try await client.fetchProgressState(work: slug)
            if confirmedSends[volumeID] == sends {
                return state
            }
        }
    }

    private enum ServerPositionOutcome {
        case localIsNewer
        case samePlace
        case serverIsNewer(ReadingProgress)
        /// Both the server's position and a turn saved here are newer than the row the reader had settled
        /// on, so neither may replace the other until the reader chooses.
        case conflict(ReadingProgress)
        /// The work detail does not list the edition, so the server's slot cannot be taken for a page.
        case unknown
    }

    private struct SentPosition {
        let id = UUID()
        let slot: Int
        let isFinished: Bool
    }

    /// The places this device may have put on the server: the last one it confirmed, and those sent since
    /// whose answer may have been lost, as when the next turn cancels a send that has already arrived.
    private struct SentPositions {
        /// A place counted here is not offered when another device reads to it, so old ones have to go.
        private static let unconfirmedLimit = 8

        private var confirmed: SentPosition?
        private var unconfirmed: [SentPosition] = []

        mutating func send(_ position: SentPosition) {
            unconfirmed = (unconfirmed + [position]).suffix(Self.unconfirmedLimit)
        }

        mutating func confirm(_ position: SentPosition) {
            confirmed = position
            if let index = unconfirmed.firstIndex(where: { $0.id == position.id }) {
                unconfirmed.removeFirst(index + 1)
            }
        }

        /// Forgets a place that never reached the server.
        mutating func withdraw(_ position: SentPosition) {
            unconfirmed.removeAll { $0.id == position.id }
        }

        func contains(slot: Int, isFinished: Bool) -> Bool {
            (unconfirmed + [confirmed].compactMap(\.self)).contains {
                $0.slot == slot && $0.isFinished == isFinished
            }
        }
    }

    /// Settles one server position against this device's row for the same edition. The newest wins, unless
    /// the row is a turn saved since its reader last settled.
    private func reconcileServerPosition(
        _ position: TaiyakuPositionDTO,
        detail: TaiyakuWorkDetail,
        edition: Edition?,
        volumeID: String
    ) -> ServerPositionOutcome {
        let row = try? progressStore.fetchProgress(volumeID: volumeID, editionKey: position.edition)
        let settled = row.flatMap(settledRow(for:))
        let turn = waitingTurn(volumeID: volumeID, editionKey: position.edition, since: settled)
        let outcome = compareServerPosition(
            position,
            settled: settled,
            detail: detail,
            edition: edition,
            volumeID: volumeID
        )
        switch outcome {
        case .localIsNewer:
            keepTurn(volumeID: volumeID, laterThan: position)
            return outcome
        case .conflict, .unknown:
            return outcome
        case .samePlace:
            guard turn == nil else {
                keepTurn(volumeID: volumeID, laterThan: position)
                return .localIsNewer
            }
            settled.map(markSynced)
            return .samePlace
        case .serverIsNewer(let remote):
            guard let turn else {
                adoptServerPosition(remote)
                return outcome
            }
            guard names(position, samePlaceAs: turn, detail: detail) else { return .conflict(remote) }
            markSynced(turn)
            return .samePlace
        }
    }

    /// Settles a row that names the place the server already holds.
    private func markSynced(_ row: ReadingProgress) {
        // A row still to be sent is this device's own place, which the server took without its answer arriving.
        if pendingRow(volumeID: row.volumeID, editionKey: row.editionKey) != nil {
            confirmedSends[row.volumeID, default: 0] += 1
            markShown(volumeID: row.volumeID, editionKey: row.editionKey)
        }
        try? progressStore.markSynced(
            volumeID: row.volumeID,
            editionKey: row.editionKey,
            ifUpdatedAtAtMost: row.updatedAt
        )
        turnBaselines[syncKey(row.volumeID, row.editionKey)] = nil
    }

    private func pendingRow(volumeID: String, editionKey: String) -> ReadingProgress? {
        try? progressStore.fetchUnsyncedProgress(volumeID: volumeID, editionKey: editionKey)
    }

    /// The row still to be sent for an edition, unless it is the place that was settled on.
    private func waitingTurn(
        volumeID: String,
        editionKey: String,
        since settled: ReadingProgress?
    ) -> ReadingProgress? {
        pendingRow(volumeID: volumeID, editionKey: editionKey)
            .flatMap { $0.updatedAt == settled?.updatedAt ? nil : $0 }
    }

    private func pendingRows(volumeID: String) -> [ReadingProgress] {
        ((try? progressStore.fetchUnsyncedProgress()) ?? []).filter { $0.volumeID == volumeID }
    }

    private func syncKey(_ volumeID: String, _ editionKey: String) -> String {
        "\(volumeID)\0\(editionKey)"
    }

    /// Decides whether the server's position is newer than the row settled on here, without changing either.
    ///
    /// The server stamps a position when it arrives, so this device's own position comes back looking
    /// newer. Adopting it would swap an exact `bookLocator` for one rounded to the nearest text block,
    /// which can fall in the chapter before, so the local row stays when both name the same slot. A place
    /// this device sent before its latest turn can look newer too, when the server's clock runs ahead or
    /// nothing had been settled on yet.
    private func compareServerPosition(
        _ position: TaiyakuPositionDTO,
        settled: ReadingProgress?,
        detail: TaiyakuWorkDetail,
        edition: Edition?,
        volumeID: String
    ) -> ServerPositionOutcome {
        guard detail.editions[position.edition] != nil else { return .unknown }
        var remote = TaiyakuClient.readingProgress(from: position, detail: detail, volumeID: volumeID)
        if remote.totalPages == 0 {
            remote.totalPages = edition?.pageCount ?? 0
        }
        if edition?.mediaKind == .epub, remote.bookLocator == nil, remote.totalPages > 0 {
            remote.bookLocator = Self.proportionalBookLocator(
                pageIndex: remote.pageIndex,
                totalPages: remote.totalPages
            )
        }

        let syncKey = syncKey(volumeID, position.edition)
        latestPositionTimes[syncKey] = max(latestPositionTimes[syncKey] ?? .distantPast, remote.updatedAt)
        if let settled {
            guard remote.updatedAt > settled.updatedAt else { return .localIsNewer }
            guard !names(position, samePlaceAs: settled, detail: detail) else { return .samePlace }
        }
        if let own = sentPositions[syncKey],
           own.contains(slot: position.slot, isFinished: position.end != nil)
        {
            return .localIsNewer
        }
        return .serverIsNewer(remote)
    }

    private func names(
        _ position: TaiyakuPositionDTO,
        samePlaceAs row: ReadingProgress,
        detail: TaiyakuWorkDetail
    ) -> Bool {
        if let blockIndex = row.bookLocator?.blockIndex {
            return max(0, blockIndex) == position.slot && row.isCompleted == (position.end != nil)
        }
        guard let place = detail.progressPayload(
            editionKey: row.editionKey,
            pageIndex: row.pageIndex,
            isCompleted: row.isCompleted,
            bookProgress: row.bookLocator?.bookProgress
        ) else { return false }
        return place.slot == position.slot && (place.end != nil) == (position.end != nil)
    }

    private func makeProgressPayload(
        for progress: ReadingProgress,
        detail: TaiyakuWorkDetail,
        anchorOverride: TaiyakuMemberPageDTO?,
        save: String?,
        knew: PositionSaveKnewMap?,
        knewClear: KnewClearWire = .absent,
        bookRevisionOverride: String?
    ) -> TaiyakuPutProgressRequestDTO? {
        if let blockIndex = progress.bookLocator?.blockIndex {
            // /book positions map 1:1 to block indices; bypass proportional bookProgress rounding and comic `at` anchors.
            let revision = bookRevisionOverride ?? detail.editions[progress.editionKey]?.epubRevision
            let end: TaiyakuEndObservationDTO? = progress.isCompleted
                ? revision.map { TaiyakuEndObservationDTO(kind: "epub", at: nil, revision: $0) }
                : nil
            return TaiyakuPutProgressRequestDTO(
                edition: progress.editionKey,
                slot: max(0, blockIndex),
                at: nil,
                end: end,
                save: save,
                knew: knew,
                knewClear: knewClear
            )
        }
        return detail.progressPayload(
            editionKey: progress.editionKey,
            pageIndex: progress.pageIndex,
            isCompleted: progress.isCompleted,
            bookProgress: progress.bookLocator?.bookProgress,
            anchorOverride: anchorOverride,
            save: save,
            knew: knew,
            knewClear: knewClear
        )
    }

    /// Puts the server's position in place of this device's row, so that nothing is left to send over it.
    private func adoptServerPosition(_ remote: ReadingProgress) {
        let syncKey = syncKey(remote.volumeID, remote.editionKey)
        unshownPositions.insert(syncKey)
        progressSyncTasks.removeValue(forKey: syncKey)?.cancel()
        progressSyncGeneration[syncKey] = (progressSyncGeneration[syncKey] ?? 0) &+ 1
        saveServerPosition(remote)
        sentPositions[syncKey] = nil
        turnBaselines[syncKey] = nil
    }

    /// Stores a position of the server as the place here, with nothing to send.
    private func saveServerPosition(_ position: ReadingProgress, metadata: PendingProgressSaveMetadata? = nil) {
        let before = try? catalogStore.fetchVolume(id: position.volumeID)
        try? progressStore.saveProgress(position, needsSync: false, metadata: metadata)
        if let before {
            try? catalogStore.overtakeServerContinue(byNewsOf: before)
        }
    }

    // MARK: - Reader Position Holds

    /// The rows a reader last settled on, kept while it does not know the server's position.
    ///
    /// A turn taken meanwhile is newer than anything the server holds. Comparing the turn would always
    /// let it win over a position another device left, so the server is compared with these instead.
    private struct ProgressHold {
        let owner: UUID
        var settled: [String: ReadingProgress]
        let seqFloor: Int64
    }

    /// The row behind a turn that outlived its hold, such as one left by a reader that closed while the
    /// server could not be read. The turn is still compared with this row, until it is sent or replaced.
    ///
    /// Kept in memory only, so after a relaunch the newest position wins.
    private struct TurnBaseline {
        /// `nil` when the turn was the first in its edition.
        let settled: ReadingProgress?
    }

    /// What a reader learned from the server about its volume.
    struct ServerReading {
        let answer: ReaderPositionGate.ServerAnswer
        /// Newer positions in the other editions that also hold a turn saved here.
        var conflicts: [String: ReadingProgress] = [:]
        /// Checked-save offer pending display when another device's unknown save was found.
        var pendingOffer: PendingPositionOffer? = nil
    }

    /// Saves this volume's turns without sending them until the hold is released.
    ///
    /// A reader that opens while the last one is still comparing takes over its hold, and the turns the
    /// last one left unsent keep their baselines.
    func holdProgress(volumeID: String, owner: UUID) {
        guard progressHolds[volumeID]?.owner != owner else { return }
        endHold(of: volumeID)
        let rows = (try? progressStore.fetchProgress(volumeID: volumeID)) ?? []
        let seqFloor = (try? progressStore.maxConfirmedSaveSequence(volumeID: volumeID)) ?? 0
        progressHolds[volumeID] = ProgressHold(
            owner: owner,
            settled: rows.reduce(into: [:]) { $0[$1.editionKey] = settledRow(for: $1) },
            seqFloor: seqFloor
        )
    }

    /// Ends a hold. `sendingSaved` also sends the turns saved during it, each once the server is found to
    /// hold nothing newer: the reader only asked about the edition on screen.
    func releaseProgress(of volume: Volume, owner: UUID, sendingSaved: Bool) {
        guard progressHolds[volume.id]?.owner == owner else { return }
        endHold(of: volume.id)
        guard sendingSaved, let source = source(id: volume.sourceID), source.baseURL != nil else { return }
        for row in pendingRows(volumeID: volume.id) {
            scheduleRemoteProgressSync(progress: row, source: source, debounce: false, reconcilingFirst: true)
        }
    }

    private func endHold(of volumeID: String) {
        guard let hold = progressHolds.removeValue(forKey: volumeID) else { return }
        for row in pendingRows(volumeID: volumeID) {
            let settled = hold.settled[row.editionKey]
            if row.updatedAt != settled?.updatedAt {
                turnBaselines[syncKey(volumeID, row.editionKey)] = TurnBaseline(settled: settled)
            }
        }
    }

    /// Ends any comparison for an edition the reader has finished or marked. Turns saved in the volume's
    /// other editions are still compared.
    private func overruleServerPosition(volumeID: String, editionKey: String) {
        endHold(of: volumeID)
        turnBaselines[syncKey(volumeID, editionKey)] = nil
        markShown(volumeID: volumeID, editionKey: editionKey)
        try? progressStore.clearPendingOffer(volumeID: volumeID, refusedEditionKey: editionKey)
    }

    // MARK: - Checked-save Reader Session Helpers

    func mediaKind(forVolumeID volumeID: String, editionKey: String) -> MediaKind? {
        (try? catalogStore.fetchVolume(id: volumeID, includeEPUB: true))?
            .editions
            .first(where: { $0.key == editionKey })?
            .mediaKind
    }

    private func editionMediaKind(
        for editionKey: String,
        detail: TaiyakuWorkDetail,
        fallbackEditions: [Edition]
    ) -> MediaKind? {
        detail.editions[editionKey].map { $0.isBook ? .epub : .comic }
            ?? fallbackEditions.first(where: { $0.key == editionKey })?.mediaKind
    }

    /// Merges matching own saves from `position_known_saves` up to `seqAtMost` so debounced saves sent
    /// immediately after an earlier turn do not misclassify own saves as foreign on `409`.
    private func mergingOwnSaves(
        into knew: PositionSaveKnewMap?,
        matching positions: [TaiyakuPositionDTO],
        volumeID: String,
        seqAtMost: Int64,
        excludingSaveID: String,
        unboundedExceptEdition: String? = nil
    ) -> PositionSaveKnewMap {
        let ownSavesByEdition = (try? progressStore.fetchOwnSavesByEdition(
            volumeID: volumeID,
            seqAtMost: seqAtMost,
            excludingSaveID: excludingSaveID,
            unboundedExceptEdition: unboundedExceptEdition
        )) ?? [:]
        var merged = knew ?? [:]
        for pos in positions {
            guard let posSave = pos.save,
                  ownSavesByEdition[pos.edition]?.contains(posSave) == true,
                  !(merged[pos.edition]?.contains(posSave) ?? false)
            else {
                continue
            }
            merged[pos.edition, default: []].append(posSave)
        }
        return merged
    }

    private func mergingConfirmedKnownSaves(
        into knew: PositionSaveKnewMap,
        matching positions: [TaiyakuPositionDTO],
        volumeID: String
    ) -> PositionSaveKnewMap {
        var merged = knew
        for pos in positions {
            guard let posSave = pos.save,
                  !(merged[pos.edition]?.contains(posSave) ?? false),
                  (try? progressStore.isSaveConfirmedKnown(
                      volumeID: volumeID,
                      editionKey: pos.edition,
                      saveID: posSave
                  )) == true
            else {
                continue
            }
            merged[pos.edition, default: []].append(posSave)
        }
        return merged
    }

    func registerActiveReader(_ session: ReaderProgressSession, volumeID: String, owner: UUID) {
        activeReaderSessions[volumeID] = ActiveReaderRegistration(owner: owner, session: session)
    }

    func unregisterActiveReader(volumeID: String, owner: UUID) {
        if activeReaderSessions[volumeID]?.owner == owner {
            activeReaderSessions.removeValue(forKey: volumeID)
        }
    }

    private func activeReaderSession(
        for volumeID: String,
        editionKey: String? = nil,
        mediaKind: MediaKind? = nil
    ) -> ReaderProgressSession? {
        guard let registration = activeReaderSessions[volumeID], let session = registration.session else {
            activeReaderSessions.removeValue(forKey: volumeID)
            return nil
        }
        guard !session.isClosed else { return nil }
        if let mediaKind, session.currentMediaKind != mediaKind {
            return nil
        }
        if let editionKey, session.currentEditionKey != editionKey {
            return nil
        }
        return session
    }

    func persistedPendingOffer(
        for volumeID: String,
        editionKey: String?,
        mediaKind: MediaKind? = nil
    ) -> PendingPositionOffer? {
        guard let editionKey,
              let offers = try? progressStore.fetchPendingOffers(volumeID: volumeID),
              !offers.isEmpty,
              let match = offers.first(where: { $0.refusedEditionKey == editionKey })
        else {
            return nil
        }
        if let mediaKind,
           !match.offeredPosition.isCompleted,
           let refusedKind = self.mediaKind(forVolumeID: volumeID, editionKey: match.refusedEditionKey),
           refusedKind != mediaKind
        {
            return nil
        }
        if let waiting = try? progressStore.fetchUnsyncedStoredProgress(
            volumeID: volumeID,
            editionKey: match.refusedEditionKey
        ),
           !waiting.metadata.isPreUpgrade,
           let waitSaveID = waiting.metadata.saveID,
           let context = try? progressStore.fetchRefusalContext(
               volumeID: volumeID,
               saveSeq: waiting.metadata.saveSeq,
               excludingSaveID: waitSaveID
           ),
           !context.isNewest,
           (try? progressStore.isSaveConfirmedKnown(
               volumeID: volumeID,
               editionKey: match.offeredPosition.editionKey,
               saveID: match.offeredSaveID
           )) == true
        {
            try? progressStore.clearPendingOffer(
                volumeID: volumeID,
                refusedEditionKey: match.refusedEditionKey
            )
            return nil
        }
        return match
    }

    func isPendingOfferStillActive(_ offer: PendingPositionOffer) -> Bool {
        guard let offers = try? progressStore.fetchPendingOffers(volumeID: offer.volumeID) else {
            return false
        }
        return offers.contains {
            $0.refusedEditionKey == offer.refusedEditionKey && $0.offeredSaveID == offer.offeredSaveID
        }
    }

    func persistCheckedOffer(_ offer: PendingPositionOffer) {
        try? progressStore.savePendingOffer(offer)
    }

    func recordOfferDrawn(_ offer: PendingPositionOffer) {
        let seqFloor = offer.seqFloor
        try? progressStore.recordServerPositionKnown(
            volumeID: offer.volumeID,
            sourceID: offer.sourceID,
            editionKey: offer.offeredPosition.editionKey,
            saveID: offer.offeredSaveID,
            seqFloor: seqFloor
        )
        if let clearedID = offer.offeredClearedID {
            try? progressStore.recordServerClearKnown(
                volumeID: offer.volumeID,
                sourceID: offer.sourceID,
                clearID: clearedID,
                seqFloor: seqFloor
            )
        }
        if !offer.answerPositions.isEmpty,
           !offer.answerPositions.contains(where: { $0.edition == offer.refusedEditionKey })
        {
            try? progressStore.dropKnownEditions(
                volumeID: offer.volumeID,
                editions: [offer.refusedEditionKey],
                seqFloor: seqFloor
            )
        }
        // Keep an unshown adopted snapshot aligned with the newer drawn server save so
        // `markSettledPlaceShown` cannot later overwrite the confirmed save with the stale snapshot.
        let offeredEdition = offer.offeredPosition.editionKey
        if (try? progressStore.isSaveConfirmedKnown(
            volumeID: offer.volumeID,
            editionKey: offeredEdition,
            saveID: offer.offeredSaveID
        )) == true,
           let local = try? progressStore.fetchStoredProgress(
               volumeID: offer.volumeID,
               editionKey: offeredEdition
           ),
           !local.needsSync,
           local.metadata.saveSeq == 0,
           local.metadata.saveID != offer.offeredSaveID
        {
            saveServerPosition(
                offer.offeredPosition,
                metadata: PendingProgressSaveMetadata(saveID: offer.offeredSaveID)
            )
            unshownPositions.remove(syncKey(offer.volumeID, offeredEdition))
        }
    }

    func isServerSaveKnownOrOwn(volumeID: String, editionKey: String, saveID: String) -> Bool {
        if (try? progressStore.isSaveConfirmedKnown(
            volumeID: volumeID,
            editionKey: editionKey,
            saveID: saveID
        )) == true {
            return true
        }
        let ownSaves = (try? progressStore.fetchOwnSavesByEdition(volumeID: volumeID)) ?? [:]
        return ownSaves[editionKey]?.contains(saveID) == true
    }

    func recordOpenedServerPositions(
        _ positions: [TaiyakuPositionDTO],
        volumeID: String,
        sourceID: String,
        seqFloor: Int64
    ) {
        guard !positions.isEmpty else { return }
        for position in positions {
            guard let saveID = position.save else { continue }
            try? progressStore.recordServerPositionKnown(
                volumeID: volumeID,
                sourceID: sourceID,
                editionKey: position.edition,
                saveID: saveID,
                seqFloor: seqFloor
            )
        }
    }

    func acceptCheckedOffer(
        _ offer: PendingPositionOffer,
        preservingExactBookLocator exactLocator: BookLocator?,
        preserveUnsyncedOtherEdition: Bool = false
    ) {
        try? progressStore.clearPendingOffer(
            volumeID: offer.volumeID,
            refusedEditionKey: offer.refusedEditionKey
        )
        var accepted = offer.offeredPosition
        if let exactLocator, accepted.editionKey == offer.refusedEditionKey {
            accepted.bookLocator = exactLocator
        }
        let offeredKey = syncKey(accepted.volumeID, accepted.editionKey)
        // Closing an unanswered cross-edition offer abandons the refused edition's turn
        // without clobbering an independent unsynced local turn or finish in the offered edition.
        let keepUnsyncedOtherEdition = preserveUnsyncedOtherEdition
            && offer.refusedEditionKey != accepted.editionKey
            && ((try? progressStore.fetchUnsyncedStoredProgress(
                volumeID: accepted.volumeID,
                editionKey: accepted.editionKey
            )) != nil)
        if !keepUnsyncedOtherEdition {
            progressSyncTasks.removeValue(forKey: offeredKey)?.cancel()
            progressSyncGeneration[offeredKey] = (progressSyncGeneration[offeredKey] ?? 0) &+ 1
            saveServerPosition(accepted, metadata: PendingProgressSaveMetadata(saveID: offer.offeredSaveID))
        }
        if offer.refusedEditionKey != accepted.editionKey {
            let refusedKey = syncKey(offer.volumeID, offer.refusedEditionKey)
            progressSyncTasks.removeValue(forKey: refusedKey)?.cancel()
            progressSyncGeneration[refusedKey] = (progressSyncGeneration[refusedKey] ?? 0) &+ 1
            try? progressStore.markSynced(volumeID: offer.volumeID, editionKey: offer.refusedEditionKey)
        }
        unshownPositions.remove(offeredKey)
    }

    func clearCheckedOffer(volumeID: String, refusedEditionKey: String?) {
        try? progressStore.clearPendingOffer(volumeID: volumeID, refusedEditionKey: refusedEditionKey)
    }

    func recordKnownSaveAndMergeIntoPendingTurn(_ offer: PendingPositionOffer) {
        recordOfferDrawn(offer)
        let knownClearID = offer.offeredClearedID.flatMap { _ in
            (try? progressStore.fetchKnownClear(volumeID: offer.volumeID)) ?? offer.offeredClearedID
        }
        try? progressStore.addKnownSaveToPendingTurn(
            volumeID: offer.volumeID,
            editionKey: offer.refusedEditionKey,
            knownEditionKey: offer.offeredPosition.editionKey,
            knownSaveID: offer.offeredSaveID,
            knownClearID: knownClearID
        )
    }

    /// Records that a reader knows what the server holds for an edition.
    func markShown(volumeID: String, editionKey: String) {
        unshownPositions.remove(syncKey(volumeID, editionKey))
    }

    private func storedNeedsShownConfirmation(
        volumeID: String,
        editionKey: String,
        stored: StoredReadingProgress
    ) -> Bool {
        if unshownPositions.contains(syncKey(volumeID, editionKey)) {
            return true
        }
        guard !stored.needsSync,
              stored.metadata.turnKnew == nil,
              stored.metadata.saveSeq == 0,
              let saveID = stored.metadata.saveID
        else {
            return false
        }
        let isKnown = (try? progressStore.isSaveConfirmedKnown(
            volumeID: volumeID,
            editionKey: editionKey,
            saveID: saveID
        )) ?? true
        return !isKnown
    }

    /// Records that a reader has left the stored position of an edition, so that it was on screen, whether or
    /// not the server has answered since. It was not if the reader opened at a place of its own, or if the
    /// position was stored later: the reader's hold is not settled on it then.
    func markSettledPlaceShown(
        volumeID: String,
        sourceID: String,
        editionKey: String,
        owner: UUID,
        skipCompleted: Bool = false
    ) {
        guard let hold = progressHolds[volumeID], hold.owner == owner,
              let settled = hold.settled[editionKey],
              let stored = try? progressStore.fetchStoredProgress(volumeID: volumeID, editionKey: editionKey),
              stored.progress.updatedAt == settled.updatedAt,
              storedNeedsShownConfirmation(volumeID: volumeID, editionKey: editionKey, stored: stored),
              !(skipCompleted && stored.progress.isCompleted)
        else {
            return
        }
        if !stored.needsSync, let saveID = stored.metadata.saveID {
            try? progressStore.recordServerPositionKnown(
                volumeID: volumeID,
                sourceID: sourceID,
                editionKey: editionKey,
                saveID: saveID,
                seqFloor: hold.seqFloor
            )
            try? progressStore.clearPendingOffers(
                volumeID: volumeID,
                offeredEditionKey: editionKey,
                offeredSaveID: saveID
            )
        }
        markShown(volumeID: volumeID, editionKey: editionKey)
    }

    /// Takes a stored position nobody has been shown as settled on only if a reader opens at it. One stored
    /// after the reader's page was chosen is compared with nothing, so that it is still offered.
    func settleHold(openingAt place: ReadingProgress, owner: UUID) {
        guard progressHolds[place.volumeID]?.owner == owner,
              // A turn saved over the position is not the position.
              pendingRow(volumeID: place.volumeID, editionKey: place.editionKey) == nil,
              let stored = try? progressStore.fetchStoredProgress(
                  volumeID: place.volumeID,
                  editionKey: place.editionKey
              ),
              storedNeedsShownConfirmation(volumeID: place.volumeID, editionKey: place.editionKey, stored: stored)
        else {
            return
        }
        let row = stored.progress
        // A finished volume opens at its first page.
        let isShown = place.pageIndex == (row.isCompleted ? 0 : row.pageIndex)
        progressHolds[place.volumeID]?.settled[place.editionKey] = isShown ? row : nil
    }

    /// Compares a volume's editions with nothing where their row is a server position nobody has been
    /// shown, so that the position is still offered to a reader that comes to the edition at another page.
    func compareAfresh(volumeID: String, owner: UUID) {
        guard let hold = progressHolds[volumeID], hold.owner == owner else { return }
        progressHolds[volumeID]?.settled = hold.settled.filter { editionKey, _ in
            if unshownPositions.contains(syncKey(volumeID, editionKey)) {
                return false
            }
            if let stored = try? progressStore.fetchStoredProgress(volumeID: volumeID, editionKey: editionKey) {
                return !storedNeedsShownConfirmation(volumeID: volumeID, editionKey: editionKey, stored: stored)
            }
            return true
        }
    }

    /// Takes `server` as the position a reader has settled on, so that only a later one counts as newer.
    func settleHold(on server: ReadingProgress, owner: UUID) {
        guard progressHolds[server.volumeID]?.owner == owner else { return }
        progressHolds[server.volumeID]?.settled[server.editionKey] = server
    }

    /// Puts the server's position in place of the turns saved during a hold.
    func keepServerPosition(_ server: ReadingProgress, owner: UUID) {
        guard progressHolds[server.volumeID]?.owner == owner else { return }
        adoptServerPosition(server)
    }

    /// Keeps the server's positions in the editions a reader has turned away from, as its place is now in
    /// `editionKey`. A turn with a baseline was left by a reader that could not ask, so it goes on waiting.
    func settleOtherEditions(_ conflicts: [String: ReadingProgress], besides editionKey: String?, owner: UUID) {
        for (key, server) in conflicts where key != editionKey && turnBaselines[syncKey(server.volumeID, key)] == nil {
            keepServerPosition(server, owner: owner)
        }
    }

    /// Compares the server's position in `editionKey` with the one the hold settled on, and settles the
    /// volume's other editions. Returns `nil` once the hold belongs to another reader.
    func readServerPosition(
        for volume: Volume,
        editionKey: String,
        owner: UUID
    ) async -> ServerReading? {
        guard let source = source(id: volume.sourceID), let baseURL = source.baseURL else {
            return ServerReading(answer: .unknown)
        }
        let expectedEpoch = sessionEpoch(for: source.id)
        let observationSeqFloor = (try? progressStore.maxConfirmedSaveSequence(volumeID: volume.id)) ?? 0
        let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: source.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        let detail = await workDetail(
            volumeID: volume.id,
            slug: slug,
            source: source,
            client: client,
            expectedEpoch: expectedEpoch
        )
        guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else { return nil }
        let remoteState = try? await fetchProgressState(of: volume.id, slug: slug, client: client)
        let positions = remoteState?.positions
        let cleared = remoteState?.cleared

        guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else { return nil }
        guard let hold = progressHolds[volume.id], hold.owner == owner else { return nil }
        guard let detail, let positions else { return ServerReading(answer: .unknown) }

        let editions = (try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true))?.editions ?? volume.editions
        if positions.contains(where: { $0.save == nil }) {
            oldServerSources.insert(source.id)
            checkedSaveSources.remove(source.id)
        } else if !positions.isEmpty || cleared != nil {
            checkedSaveSources.insert(source.id)
            oldServerSources.remove(source.id)
        }
        let usesCheckedSaves = positions.isEmpty
            ? (cleared != nil || checkedSaveSources.contains(source.id))
            : positions.allSatisfy { $0.save != nil }

        if usesCheckedSaves {
            let waiting = try? progressStore.fetchUnsyncedStoredProgress(volumeID: volume.id, editionKey: editionKey)
            let knownMap: PositionSaveKnewMap
            let ownSaveID: String?
            let laterOwnSet: Set<String>
            let ownSavesMap: PositionSaveKnewMap
            var isWaitingSuperseded = false
            if let waiting, !waiting.metadata.isPreUpgrade {
                knownMap = waiting.metadata.turnKnew ?? [:]
                ownSaveID = waiting.metadata.saveID
                if let waitSaveID = waiting.metadata.saveID {
                    let context = (try? progressStore.fetchRefusalContext(
                        volumeID: volume.id,
                        saveSeq: waiting.metadata.saveSeq,
                        excludingSaveID: waitSaveID
                    )) ?? (laterOwn: [], unconfirmedOwn: [:], isNewest: true)
                    laterOwnSet = Set(context.laterOwn)
                    isWaitingSuperseded = !context.isNewest
                    ownSavesMap = (try? progressStore.fetchOwnSavesByEdition(
                        volumeID: volume.id,
                        seqAtMost: waiting.metadata.saveSeq,
                        excludingSaveID: waitSaveID,
                        unboundedExceptEdition: waiting.progress.isCompleted ? editionKey : nil
                    )) ?? [:]
                } else {
                    laterOwnSet = []
                    ownSavesMap = [:]
                }
            } else {
                knownMap = (try? progressStore.buildTurnKnew(volumeID: volume.id)) ?? [:]
                ownSaveID = nil
                laterOwnSet = []
                ownSavesMap = (try? progressStore.fetchOwnSavesByEdition(volumeID: volume.id)) ?? [:]
            }
            func isKnown(_ edition: String, _ save: String) -> Bool {
                save == ownSaveID
                    || laterOwnSet.contains(save)
                    || (knownMap[edition]?.contains(save) ?? false)
                    || (ownSavesMap[edition]?.contains(save) ?? false)
                    || (isWaitingSuperseded
                        && ((try? progressStore.isSaveConfirmedKnown(
                            volumeID: volume.id,
                            editionKey: edition,
                            saveID: save
                        )) ?? false))
            }
            let answerEntries = positions.saveAnswerEntries
            if let newest = positions.first,
               newest.edition != editionKey,
               let newestSave = newest.save,
               !isKnown(newest.edition, newestSave),
               let mappedNewest = mappedReadingProgress(from: newest, detail: detail, editions: editions, volumeID: volume.id)
            {
                let offer = PendingPositionOffer(
                    volumeID: volume.id,
                    sourceID: source.id,
                    refusedEditionKey: editionKey,
                    offeredPosition: mappedNewest,
                    offeredSaveID: newestSave,
                    answerPositions: answerEntries,
                    seqFloor: observationSeqFloor,
                    offeredClearedID: cleared
                )
                return ServerReading(answer: .conflicting(mappedNewest), pendingOffer: offer)
            }
            if let thisPos = positions.first(where: { $0.edition == editionKey }) {
                guard detail.editions[thisPos.edition] != nil else {
                    return ServerReading(answer: .unknown)
                }
                if let thisSave = thisPos.save,
                   !isKnown(thisPos.edition, thisSave),
                   let mappedThis = mappedReadingProgress(from: thisPos, detail: detail, editions: editions, volumeID: volume.id)
                {
                    let offer = PendingPositionOffer(
                        volumeID: volume.id,
                        sourceID: source.id,
                        refusedEditionKey: editionKey,
                        offeredPosition: mappedThis,
                        offeredSaveID: thisSave,
                        answerPositions: answerEntries,
                        seqFloor: observationSeqFloor,
                        offeredClearedID: cleared
                    )
                    return ServerReading(answer: waiting != nil ? .conflicting(mappedThis) : .newer(mappedThis), pendingOffer: offer)
                }
            }
            return ServerReading(answer: .notNewer)
        }

        var answer = ReaderPositionGate.ServerAnswer.notNewer
        var conflicts: [String: ReadingProgress] = [:]
        for position in positions {
            let edition = editions.first(where: { $0.key == position.edition })
            if position.edition == editionKey {
                switch compareServerPosition(
                    position,
                    settled: hold.settled[editionKey],
                    detail: detail,
                    edition: edition,
                    volumeID: volume.id
                ) {
                case .serverIsNewer(let remote):
                    answer = .newer(remote)
                case .unknown:
                    answer = .unknown
                case .localIsNewer:
                    keepTurn(volumeID: volume.id, laterThan: position)
                case .samePlace:
                    // With a new time, the place the reader settled on would look like a turn and be sent again.
                    if waitingTurn(
                        volumeID: volume.id,
                        editionKey: editionKey,
                        since: hold.settled[editionKey]
                    ) != nil {
                        keepTurn(volumeID: volume.id, laterThan: position)
                    }
                case .conflict:
                    break
                }
            } else if case .conflict(let remote) = reconcileServerPosition(
                position,
                detail: detail,
                edition: edition,
                volumeID: volume.id
            ) {
                conflicts[position.edition] = remote
            }
        }
        return ServerReading(answer: answer, conflicts: conflicts)
    }

    /// The row to compare a server position with: the one a reader had settled on when `row` is a turn saved
    /// since, otherwise `row` itself. A finished row stands on its own once its reader has closed, because no
    /// position another device left can be further on.
    private func settledRow(for row: ReadingProgress) -> ReadingProgress? {
        if let hold = progressHolds[row.volumeID] {
            return hold.settled[row.editionKey]
        }
        guard !row.isCompleted, let baseline = turnBaselines[syncKey(row.volumeID, row.editionKey)] else {
            return row
        }
        return baseline.settled
    }

    // MARK: - Reader Launching & Page Providers

    /// Converts a 0-based `pageIndex` out of `totalPages` into a proportional `BookLocator`
    /// (`chapterIndex: 0, chapterProgress: 0, bookProgress: ...`) when synced from Taiyaku web
    /// or saved without a chapter-level locator.
    public nonisolated static func proportionalBookLocator(pageIndex: Int, totalPages: Int) -> BookLocator? {
        guard totalPages > 0 else { return nil }
        let clampedPage = max(0, pageIndex)
        let rawProgress: Double
        if totalPages > 1 {
            rawProgress = Double(clampedPage) / Double(totalPages - 1)
        } else {
            rawProgress = clampedPage > 0 ? 1.0 : 0.0
        }
        guard rawProgress.isFinite else { return nil }
        let clampedProgress = min(max(rawProgress, 0.0), 1.0)
        return BookLocator(chapterIndex: 0, chapterProgress: 0, bookProgress: clampedProgress)
    }

    private nonisolated static func resolvedBookLocator(
        from saved: ReadingProgress?,
        fallbackTotalPages: Int
    ) -> BookLocator? {
        guard let saved, !saved.isCompleted else { return nil }
        if let locator = saved.bookLocator {
            return locator
        }
        let total = saved.totalPages > 0 ? saved.totalPages : fallbackTotalPages
        return proportionalBookLocator(pageIndex: saved.pageIndex, totalPages: total)
    }

    /// Launches the reader directly for a standalone `.book` tile without pushing `SeriesDetailView`.
    public func openStandaloneBook(series: Series) {
        let resolvedVolume: Volume?
        if let volumeID = series.standaloneVolumeID,
           let direct = try? catalogStore.fetchVolume(id: volumeID, includeEPUB: true)
        {
            resolvedVolume = direct
        } else {
            resolvedVolume = (try? catalogStore.fetchVolumes(seriesID: series.id, includeEPUB: true))?.first
        }
        guard let volume = resolvedVolume else { return }
        openReader(volume: volume)
    }

    /// The loaded series whose page shows `volume`; a standalone book has no such page.
    func seriesPage(for volume: Volume) -> Series? {
        series.first { $0.id == volume.seriesID && $0.itemKind != .book }
    }

    /// The same series as the grid of `scope` has it, since a library or a group has a cover and counts of its own.
    func seriesPage(for volume: Volume, in scope: LibraryScope) -> Series? {
        let page = seriesPage(for: volume)
        guard scope.hasOwnTiles, let page else { return page }
        return scopedSeries(for: scope).first { $0.id == page.id } ?? page
    }

    /// The series ID that the library currently has for `volume`, falling back to `volume.seriesID`.
    /// An OPDS refresh can give a series a new ID while a reader holds an older `Volume` value.
    public func currentSeriesID(for volume: Volume) -> String {
        if let stored = try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true),
           stored.sourceID == volume.sourceID
        {
            return stored.seriesID
        }
        return volume.seriesID
    }

    /// Resolves the current ID of a series that may have moved during an OPDS refresh, using any
    /// already-loaded volume (whose ID stays stable across moves).
    public func currentSeriesID(for series: Series, knownVolumes: [Volume]) -> String {
        if (try? catalogStore.seriesExists(id: series.id, sourceID: series.sourceID)) == true {
            return series.id
        }
        for volume in knownVolumes {
            if let stored = try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true),
               stored.sourceID == series.sourceID
            {
                return stored.seriesID
            }
        }
        return series.id
    }

    private static func opdsSeriesID(for target: DirectionTarget, sourceID: String) -> String? {
        switch target {
        case let .localSeries(key): "\(sourceID):series:\(key)"
        case let .localTitle(key): "\(sourceID):standalone:\(key)"
        default: nil
        }
    }

    /// Persists a reading-direction override (or clears it with `nil`) from a series detail screen,
    /// resolving the current target and source in case an OPDS refresh moved the series while the menu was open.
    @discardableResult
    public func applySeriesDirection(
        _ direction: ReadingDirection?,
        target: DirectionTarget,
        source: Source,
        knownVolumes: [Volume]
    ) -> Bool {
        let resolvedSrc = resolvedSource(id: source.id) ?? source
        let currentTarget: DirectionTarget
        if resolvedSrc.kind == .opds,
           let originalSeriesID = Self.opdsSeriesID(for: target, sourceID: resolvedSrc.id),
           (try? catalogStore.seriesExists(id: originalSeriesID, sourceID: resolvedSrc.id)) == true
        {
            currentTarget = target
        } else {
            let identity = DirectionIdentity(catalogStore: catalogStore)
            currentTarget = knownVolumes.lazy.compactMap { volume -> DirectionTarget? in
                let resolved = identity.currentTarget(target, of: volume, source: resolvedSrc)
                return resolved != target ? resolved : nil
            }.first ?? target
        }
        do {
            try directionCoordinator.set(direction, for: currentTarget, source: resolvedSrc)
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Resolves the next same-media-kind volume in the series along with any carried-over edition key.
    public func nextVolumeResolution(
        after volume: Volume,
        activeEditionKey: String?,
        activeMediaKind: MediaKind
    ) -> NextVolumeResolution? {
        let seriesID = currentSeriesID(for: volume)
        let orderedVolumes = (try? catalogStore.fetchVolumes(seriesID: seriesID, includeEPUB: true)) ?? []
        return NextVolumeResolver.resolve(
            after: volume,
            in: orderedVolumes,
            activeMediaKind: activeMediaKind,
            activeEditionKey: activeEditionKey,
            effectiveEditions: { effectiveEditions(for: $0) }
        )
    }

    /// Resolves the previous same-media-kind volume in the series along with any carried-over edition key.
    public func previousVolumeResolution(
        before volume: Volume,
        activeEditionKey: String?,
        activeMediaKind: MediaKind
    ) -> NextVolumeResolution? {
        let seriesID = currentSeriesID(for: volume)
        let orderedVolumes = (try? catalogStore.fetchVolumes(seriesID: seriesID, includeEPUB: true)) ?? []
        return NextVolumeResolver.resolvePrevious(
            before: volume,
            in: orderedVolumes,
            activeMediaKind: activeMediaKind,
            activeEditionKey: activeEditionKey,
            effectiveEditions: { effectiveEditions(for: $0) }
        )
    }

    /// Preflights a comic handoff session, returning a user-facing error if no readable page provider exists.
    public func handoffComicPreflightError(
        for volume: Volume,
        edition: Edition?,
        directProvider: (any PageProvider)? = nil
    ) -> String? {
        guard let edition else {
            return "This work has no readable comic editions."
        }
        guard let provider = makePageProvider(
            for: volume,
            edition: edition,
            directProvider: directProvider
        ),
        provider.pageCount > 0
        else {
            let label = edition.label.trimmingCharacters(in: .whitespacesAndNewlines)
            return label.isEmpty ? "This volume is not available offline." : "“\(label)” is not available offline."
        }
        return nil
    }

    /// Builds a reader-session copy of `ReaderPreferences` seeded with the session's resolved
    /// opening reading direction so reader-local changes cannot mutate shared defaults.
    public static func makeSessionReaderPreferences(
        base: ReaderPreferences,
        directionChoice: DirectionChoice
    ) -> ReaderPreferences {
        var seeded = base
        seeded.readingDirection = directionChoice.effective
        return seeded
    }

    /// Persists only changed layout and instant-turn fields from a manga reader session,
    /// keeping `preferences.readingDirection` and all unrelated settings untouched.
    public func applyMangaReaderPreferencesUpdate(_ updated: ReaderPreferences) {
        var next = preferences
        var changed = false
        if next.layoutMode != updated.layoutMode {
            next.layoutMode = updated.layoutMode
            changed = true
        }
        if next.instantPageTurns != updated.instantPageTurns {
            next.instantPageTurns = updated.instantPageTurns
            changed = true
        }
        if changed {
            preferences = next
        }
    }

    /// Persists an explicit reading-direction override (or clears it with `nil`) for a reader
    /// session whose item target is known. Session-only and non-item targets never write.
    @discardableResult
    public func applyReaderSessionDirection(
        _ direction: ReadingDirection?,
        for session: ReaderSession
    ) -> Bool {
        guard let target = session.directionContext.target,
              target.isItemTarget,
              let resolvedSrc = resolvedSource(id: session.volume.sourceID) ?? session.source
        else {
            return false
        }
        do {
            let current = DirectionIdentity(catalogStore: catalogStore).currentTarget(
                target, of: session.volume, source: resolvedSrc
            )
            try directionCoordinator.set(direction, for: current, source: resolvedSrc)
            return true
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    /// Resolves `DirectionContext` and opening `DirectionChoice` synchronously from local state.
    public func resolveDirection(
        for volume: Volume,
        source explicitSource: Source? = nil,
        editionKey: String? = nil,
        download: DownloadRecord? = nil
    ) -> (context: DirectionContext, choice: DirectionChoice) {
        let src = resolvedSource(id: volume.sourceID, override: explicitSource)
        guard let src else {
            return (
                DirectionContext(),
                DirectionChoice(override: nil, inherited: preferences.readingDirection)
            )
        }
        let context = DirectionIdentity(catalogStore: catalogStore).context(
            for: volume,
            source: src,
            downloadProvider: {
                download ?? matchingDownloadRecord(
                    sourceID: volume.sourceID,
                    volumeID: volume.id,
                    editionKey: editionKey
                )
            }
        )
        let choice = directionCoordinator.choice(for: context, source: src)
        return (context, choice)
    }

    private func matchingDownloadRecord(
        sourceID: String,
        volumeID: String,
        editionKey: String?
    ) -> DownloadRecord? {
        directionDownloadLookupCount += 1
        if let editionKey {
            let recordID = "\(sourceID):\(volumeID):\(editionKey)"
            if let live = downloadManager.downloads[recordID] {
                return live
            }
            if let stored = try? downloadStore.fetchDownload(
                sourceID: sourceID,
                volumeID: volumeID,
                editionKey: editionKey
            ) {
                return stored
            }
        }
        if let liveFallback = downloadManager.downloads.values.first(where: {
            $0.sourceID == sourceID && $0.volumeID == volumeID && $0.directionContext != nil
        }) {
            return liveFallback
        }
        return try? downloadStore.fetchDownloadWithDirectionContext(
            sourceID: sourceID,
            volumeID: volumeID
        )
    }

    /// Builds a `ReaderSession` for `volume` without mutating `activeReaderSession`.
    public func makeReaderSession(
        volume: Volume,
        editionKey: String? = nil,
        page: Int? = nil,
        bookLocator: BookLocator? = nil,
        preferredMediaKind: MediaKind? = nil,
        landAtEnd: Bool = false
    ) -> ReaderSession {
        let allEditions = effectiveEditions(for: volume)
        let resolvedTargetKind: MediaKind
        if let editionKey,
           let explicit = allEditions.first(where: { $0.key == editionKey })
        {
            resolvedTargetKind = explicit.mediaKind
        } else if let preferredMediaKind,
                  allEditions.contains(where: { $0.mediaKind == preferredMediaKind })
        {
            resolvedTargetKind = preferredMediaKind
        } else if volume.mediaKind == .epub {
            resolvedTargetKind = .epub
        } else if let progressEditionKey = volume.progress?.editionKey,
                  let progressEdition = allEditions.first(where: { $0.key == progressEditionKey })
        {
            resolvedTargetKind = progressEdition.mediaKind
        } else if !allEditions.contains(where: { $0.mediaKind == .comic })
                  && allEditions.contains(where: { $0.mediaKind == .epub })
        {
            resolvedTargetKind = .epub
        } else {
            resolvedTargetKind = .comic
        }

        let filteredEditions = allEditions.filter { $0.mediaKind == resolvedTargetKind }
        let hydratedEditions = (filteredEditions.isEmpty && resolvedTargetKind == .epub)
            ? allEditions
            : filteredEditions

        let progressEditionKey: String? = volume.progress.flatMap { progress in
            let key = progress.editionKey
            return (hydratedEditions.isEmpty || hydratedEditions.contains(where: { $0.key == key })) ? key : nil
        }
        let resolvedEditionKey = editionKey
            ?? progressEditionKey
            ?? hydratedEditions.first(where: \.isDefault)?.key
            ?? hydratedEditions.first?.key

        let savedProgress: ReadingProgress?
        if let resolvedEditionKey,
           let fetched = try? progressStore.fetchProgress(volumeID: volume.id, editionKey: resolvedEditionKey)
        {
            savedProgress = fetched
        } else if let progress = volume.progress, progress.editionKey == resolvedEditionKey {
            savedProgress = progress
        } else {
            savedProgress = nil
        }

        let editionTotal = hydratedEditions.first(where: { $0.key == resolvedEditionKey })?.pageCount ?? 0
        let knownTotal = editionTotal > 0 ? editionTotal : (savedProgress?.totalPages ?? 0)

        let activeMediaKind = hydratedEditions.first(where: { $0.key == resolvedEditionKey })?.mediaKind
            ?? resolvedTargetKind
        let resolvedExplicitPage: Int?
        let initialPage: Int
        if let page {
            initialPage = max(0, page)
            resolvedExplicitPage = page
        } else if landAtEnd, activeMediaKind == .comic {
            if knownTotal > 0 {
                let finalPage = knownTotal - 1
                initialPage = finalPage
                resolvedExplicitPage = finalPage
            } else {
                initialPage = 0
                resolvedExplicitPage = nil
            }
        } else if let bookLocator {
            resolvedExplicitPage = nil
            if knownTotal > 1 {
                let rawProgress = bookLocator.bookProgress
                let clampedProgress = rawProgress.isFinite ? min(max(rawProgress, 0.0), 1.0) : 0.0
                let scaled = (clampedProgress * Double(knownTotal - 1)).rounded()
                let safeScaled = scaled.isFinite ? Int(scaled) : 0
                initialPage = min(max(0, safeScaled), knownTotal - 1)
            } else {
                initialPage = 0
            }
        } else if let savedProgress {
            resolvedExplicitPage = nil
            initialPage = savedProgress.isCompleted ? 0 : max(0, savedProgress.pageIndex)
        } else {
            resolvedExplicitPage = nil
            initialPage = 0
        }

        let initialBookLocator: BookLocator?
        if let bookLocator {
            initialBookLocator = bookLocator
        } else if landAtEnd, activeMediaKind == .epub {
            initialBookLocator = nil
        } else if activeMediaKind == .epub {
            if let page {
                let clampedPage = max(0, page)
                initialBookLocator = clampedPage > 0
                    ? Self.proportionalBookLocator(pageIndex: clampedPage, totalPages: knownTotal)
                    : nil
            } else {
                initialBookLocator = Self.resolvedBookLocator(
                    from: savedProgress,
                    fallbackTotalPages: knownTotal
                )
            }
        } else {
            initialBookLocator = nil
        }

        let resolvedSrc = resolvedSource(id: volume.sourceID)
        let (directionContext, directionChoice) = resolveDirection(
            for: volume,
            source: resolvedSrc,
            editionKey: resolvedEditionKey
        )

        return ReaderSession(
            volume: volume,
            editions: hydratedEditions,
            initialEditionKey: resolvedEditionKey,
            initialPage: initialPage,
            explicitEditionKey: editionKey,
            explicitPage: resolvedExplicitPage,
            source: resolvedSrc,
            workDetail: cachedWorkDetail(forVolumeID: volume.id),
            initialRegroupBreakpointsByEdition: regroupBreakpoints(forVolumeID: volume.id),
            initialLandscapePagesByEdition: landscapePages(forVolumeID: volume.id),
            initialCompanionEditionKey: companionEditionKey(forVolumeID: volume.id),
            initialBookLocator: initialBookLocator,
            explicitBookLocator: bookLocator,
            preferredMediaKind: preferredMediaKind,
            landAtEnd: landAtEnd,
            directionContext: directionContext,
            directionChoice: directionChoice
        )
    }

    /// Builds the next or previous volume handoff `ReaderSession` with fresh reading direction.
    public func makeHandoffReaderSession(
        for resolution: NextVolumeResolution,
        preferredMediaKind: MediaKind,
        landAtEnd: Bool = false
    ) -> ReaderSession {
        makeReaderSession(
            volume: resolution.nextVolume,
            editionKey: resolution.carriedEditionKey,
            page: nil,
            preferredMediaKind: preferredMediaKind,
            landAtEnd: landAtEnd
        )
    }

    public func openReader(volume: Volume, editionKey: String? = nil, page: Int? = nil) {
        guard !holdBack(.volume(volume, editionKey: editionKey, page: page)) else { return }
        readerOpenGeneration &+= 1
        activeReaderSession = makeReaderSession(
            volume: volume,
            editionKey: editionKey,
            page: page,
            bookLocator: nil
        )
    }

    /// Resolves a source-scoped OPDS `Series.id`, preferring an existing catalog series grouping
    /// over partial direct feed metadata so browsing flat or search feeds never drops crawled grouping.
    ///
    /// `volumeID` and `standaloneSeriesID` are the IDs that the library has for the publication. What its manifest names
    /// does not count, because a refresh reads no manifest and would give the book another series.
    private func resolvedOPDSSeriesID(
        for publication: OPDSPublication,
        in series: OPDSSeriesContext?,
        source: Source,
        isLive: Bool,
        volumeID: String,
        standaloneSeriesID: String
    ) -> String {
        let catalogVolume = try? catalogStore.fetchVolume(id: volumeID, includeEPUB: true)
        let seriesPrefix = "\(source.id):series:"
        if let catalogVolume,
           catalogVolume.sourceID == source.id,
           catalogVolume.seriesID.hasPrefix(seriesPrefix) || isLive && series == nil
        {
            return catalogVolume.seriesID
        }

        // The page that a book is found on must not alone move one that is saved by itself: the entry would stay behind,
        // empty. `saveSeriesList` moves one of a live source, entry and all.
        let context = catalogVolume == nil ? series : nil
        let seriesID = OPDSAdapter.seriesID(
            sourceID: source.id,
            publication: publication,
            contextID: context?.id,
            contextTitle: context?.title
        )
        return seriesID.hasPrefix(seriesPrefix) ? seriesID : standaloneSeriesID
    }

    /// Streams or opens an `OPDSPublication` from the catalog browser or a search of Library, fetching
    /// its WebPub/Divina manifest first for comics or creating an EPUB reader session backed by
    /// the publication's acquisition URL. Also saves the book when the library lacks it, and with it the books of its
    /// series in `list`, so that the reader can go on to the next one. The rest of the list is read afterwards.
    ///
    /// `list` is that of the series in which the book was found, if it was found in one. While reading is locked, this
    /// returns at once, before it asks the server or saves anything.
    func openOPDSPublication(
        _ publication: OPDSPublication,
        source: Source,
        from list: OPDSSeriesList? = nil
    ) async throws {
        guard !Task.isCancelled else { return }
        guard !holdBack(.publication(publication, source: source, list: list)) else { return }
        readerOpenGeneration &+= 1
        let openGeneration = readerOpenGeneration

        if publication.mediaKind == .epub {
            let acquisitionLink = publication.primaryAcquisitionLink
                ?? publication.links.first { link in
                    if let media = link.normalizedMediaType {
                        return media == "application/epub+zip" || media == "application/epub"
                    }
                    return link.href.pathExtension.lowercased() == "epub"
                }
            guard let acquisitionURL = acquisitionLink?.href else {
                throw AppEnvironmentError.streamingUnavailable
            }

            let (volumeID, seriesID) = try saveOpenedOPDSPublication(
                publication, from: list, source: source, fileURL: acquisitionURL
            )
            let edition = Edition(
                id: "\(OPDSAdapter.volumeID(of: publication, sourceID: source.id)):default",
                key: "default",
                label: "EPUB",
                pageCount: publication.effectivePageCount,
                isDefault: true,
                mediaKind: .epub,
                downloadState: liveDownloadState(sourceID: source.id, volumeID: volumeID, editionKey: "default"),
                volumeID: volumeID,
                remoteURL: acquisitionURL,
                streamMetadata: publication.streamMetadata
            )
            let volume = Volume(
                id: volumeID,
                sourceID: source.id,
                seriesID: seriesID,
                title: publication.title,
                volumeNumber: OPDSAdapter.volumeNumber(of: publication),
                coverURL: publication.coverURL,
                mediaKind: .epub,
                editions: [edition],
                author: publication.primaryAuthor
            )

            let saved = try? progressStore.fetchProgress(volumeID: volumeID, editionKey: "default")
            let initialPage = saved.map { $0.isCompleted ? 0 : max(0, $0.pageIndex) } ?? 0
            let initialLocator = Self.resolvedBookLocator(
                from: saved,
                fallbackTotalPages: edition.pageCount
            )
            let (directionContext, directionChoice) = resolveDirection(
                for: volume,
                source: source,
                editionKey: "default"
            )
            activeReaderSession = ReaderSession(
                volume: volume,
                editions: [edition],
                initialEditionKey: "default",
                initialPage: initialPage,
                explicitEditionKey: "default",
                explicitPage: nil,
                source: source,
                directPageProvider: nil,
                initialBookLocator: initialLocator,
                directionContext: directionContext,
                directionChoice: directionChoice
            )
            if let list { readOn(list, of: source, intoSeries: seriesID, after: publication) }
            return
        }

        let auth = authHeader(for: source)
        let adapter = makeOPDSAdapter()

        let resolvedPublication: OPDSPublication
        let provider: OPDSRemotePageProvider
        do {
            provider = try adapter.makePageProvider(for: publication, authHeader: auth)
            resolvedPublication = publication
        } catch OPDSError.missingStreamTemplate {
            guard let manifestLink = publication.manifestLink else {
                throw AppEnvironmentError.streamingUnavailable
            }
            let manifestPub = try await adapter.fetchPublicationManifest(
                url: manifestLink.href,
                authHeader: auth
            )
            guard !Task.isCancelled, openGeneration == readerOpenGeneration else { return }
            provider = try adapter.makePageProvider(for: manifestPub, authHeader: auth)
            resolvedPublication = manifestPub
        }

        guard !Task.isCancelled, openGeneration == readerOpenGeneration else { return }

        // The manifest can have another ID than the feed, by which a refresh stores the book.
        let (volumeID, seriesID) = try saveOpenedOPDSPublication(
            publication,
            from: list,
            source: source,
            fileURL: publication.primaryAcquisitionLink?.href ?? resolvedPublication.primaryAcquisitionLink?.href
        )
        takeOverReadingState(underTheIDOf: resolvedPublication, for: volumeID, source: source)
        let edition = Edition(
            id: "\(OPDSAdapter.volumeID(of: publication, sourceID: source.id)):default",
            key: "default",
            label: "OPDS Stream",
            pageCount: provider.pageCount,
            isDefault: true,
            mediaKind: .comic,
            downloadState: .remote,
            volumeID: volumeID,
            remoteURL: resolvedPublication.primaryAcquisitionLink?.href,
            streamMetadata: resolvedPublication.streamMetadata ?? publication.streamMetadata
        )
        let volume = Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: seriesID,
            title: resolvedPublication.title,
            // Not the manifest's, which the saved book does not have.
            volumeNumber: OPDSAdapter.volumeNumber(of: publication),
            coverURL: resolvedPublication.coverURL,
            mediaKind: .comic,
            editions: [edition],
            author: resolvedPublication.primaryAuthor
        )

        let saved = try? progressStore.fetchProgress(volumeID: volumeID, editionKey: "default")
        let initialPage = saved.map { $0.isCompleted ? 0 : max(0, $0.pageIndex) } ?? 0
        let (directionContext, directionChoice) = resolveDirection(
            for: volume,
            source: source,
            editionKey: "default"
        )
        activeReaderSession = ReaderSession(
            volume: volume,
            editions: [edition],
            initialEditionKey: "default",
            initialPage: initialPage,
            explicitEditionKey: "default",
            explicitPage: nil,
            source: source,
            directPageProvider: provider,
            initialRegroupBreakpointsByEdition: regroupBreakpoints(forVolumeID: volumeID),
            initialLandscapePagesByEdition: landscapePages(forVolumeID: volumeID),
            directionContext: directionContext,
            directionChoice: directionChoice
        )
        if let list { readOn(list, of: source, intoSeries: seriesID, after: publication) }
    }

    /// Gives a comic that is being opened the place and the page layout that are stored under the ID in its manifest. A
    /// Stump server over OPDS 2.0 gives a book an identifier there and none in the feed (O1047).
    private func takeOverReadingState(underTheIDOf manifest: OPDSPublication, for volumeID: String, source: Source) {
        guard !hasMoved(source) else { return }
        do {
            let listing = OPDSAdapter.volumeID(of: manifest, sourceID: source.id)
            if try catalogStore.takeOverReadingState(listedAs: listing, for: volumeID) {
                reloadFromStore(preservingLibraryMembership: true)
            }
        } catch {
            tell(error.localizedDescription)
        }
    }

    /// Saves a book that a person opens from a feed, with the others of `list`. In a copy, a book that the library has
    /// already stays as it is: a feed can tell less of a book than the library knows. A failure to save is shown and does
    /// not keep the book from opening.
    ///
    /// Returns the IDs to open the book under. Those of a saved book are the ones it has in the library, whatever
    /// series the feed names, because reading it recounts the series that it is opened in.
    private func saveOpenedOPDSPublication(
        _ publication: OPDSPublication,
        from list: OPDSSeriesList?,
        source: Source,
        fileURL: URL?
    ) throws -> (volumeID: String, seriesID: String) {
        let listing = OPDSAdapter.volumeID(of: publication, sourceID: source.id)
        let (volumeID, standaloneSeriesID) = try catalogStore.ids(
            listedAs: listing, title: publication.title, sourceID: source.id
        )
        let isLive = browsesLive(source)
        let seriesID = resolvedOPDSSeriesID(
            for: publication, in: list?.series, source: source, isLive: isLive, volumeID: volumeID,
            standaloneSeriesID: standaloneSeriesID
        )
        if !hasMoved(source) {
            do {
                let (isChanged, movesABook) = if list != nil || isLive {
                    try saveSeriesList(
                        publication, from: list, source: source, isLive: isLive, volumeID: volumeID, seriesID: seriesID,
                        fileURL: fileURL
                    )
                } else {
                    (
                        try saveAlone(
                            publication, source: source, volumeID: volumeID, seriesID: seriesID, fileURL: fileURL
                        ),
                        false
                    )
                }
                if isChanged {
                    // A new book takes no series away. The results of a search that it was found in stand, and only its
                    // cloud goes. A book that moves into the series of `list` does take the entry away that it had.
                    reloadFromStore(preservingLibraryMembership: !movesABook)
                }
            } catch {
                tell(error.localizedDescription)
            }
        }
        // Looked up again, because a refresh can have stored the book meanwhile.
        guard let ids = try? catalogStore.ids(listedAs: listing, title: publication.title, sourceID: source.id),
              let saved = try? catalogStore.fetchVolume(id: ids.volume, includeEPUB: true)
        else {
            return (volumeID, seriesID)
        }
        return (saved.id, saved.seriesID)
    }

    /// Whether the source is browsed live now. `source` can be from before a switch.
    private func browsesLive(_ source: Source) -> Bool {
        self.source(id: source.id)?.browsesLive ?? source.browsesLive
    }

    /// Returns whether the library lacked the book.
    private func saveAlone(
        _ publication: OPDSPublication, source: Source, volumeID: String, seriesID: String, fileURL: URL?
    ) throws -> Bool {
        let entry = opdsCatalogEntry(
            for: publication, in: nil, source: source, volumeID: volumeID, seriesID: seriesID, fileURL: fileURL
        )
        return try catalogStore.addVolume(entry.volume, in: entry.series)
    }

    /// Saves a book that a person opens or downloads, and the books of `list` that are in the same series, in one write.
    /// Without a list it is the book alone. Returns whether Library has anything new to show, and whether a book that was
    /// saved by itself moved into its series.
    ///
    /// `volumeID` and `seriesID` are the IDs that the book has in the library, or gets there. With `isFurtherPage`, `list`
    /// has only the books of a later page, and the book itself, which is saved already, is not saved again.
    func saveSeriesList(
        _ publication: OPDSPublication, from list: OPDSSeriesList?, source: Source, isLive: Bool, volumeID: String,
        seriesID: String, fileURL: URL?, isFurtherPage: Bool = false
    ) throws -> (isChanged: Bool, movesABook: Bool) {
        let listedSeriesID = list?.seriesID(of: publication, sourceID: source.id)
        // In a live source a book that is saved by itself follows the others there. Without a list nothing moves.
        let sharedSeriesID = list?.sharedSeriesID(with: publication, savedIn: seriesID, sourceID: source.id) ?? seriesID
        // The list can have books of other series, and the library can have the book in another one. The cover of the
        // list is not theirs, and its titles need not be like those of their own list.
        let context = list.flatMap { sharedSeriesID == listedSeriesID && $0.isOfSameSeries(as: publication) ? $0.series : nil }
        var series = opdsCatalogEntry(
            for: publication, in: context, source: source, volumeID: volumeID, seriesID: sharedSeriesID, fileURL: fileURL
        ).series
        if isFurtherPage, isLive,
           let stored = try catalogStore.fetchSeries(id: series.id, sourceID: source.id)
        {
            // Library is not reloaded after each page, and an earlier one can have given the series another cover.
            series.coverURL = stored.coverURL
        }
        if isLive, let coverURL = context?.coverURL { series.coverURL = coverURL }

        func volume(of book: OPDSPublication, fileURL: URL?) -> Volume {
            opdsVolume(
                for: book, source: source, volumeID: OPDSAdapter.volumeID(of: book, sourceID: source.id),
                seriesID: series.id, fileURL: fileURL
            )
        }
        // The book itself comes first, because its direction goes before those of the others.
        var volumes = isFurtherPage ? [] : [volume(of: publication, fileURL: fileURL)]
        var ids: Set<String> = [publication.id]
        for book in list?.books ?? []
            where list?.seriesID(of: book, sourceID: source.id) == listedSeriesID && ids.insert(book.id).inserted
        {
            guard OPDSPublicationActions.canOpenForReading(book) || OPDSPublicationActions.canDownload(book) else { continue }
            volumes.append(volume(of: book, fileURL: book.primaryAcquisitionLink?.href))
        }
        let changedIDs = try catalogStore.saveSeriesList(
            volumes, in: series, ofLiveSource: isLive, isListOfSeries: context != nil
        )
        // Library still has the entries from before the save.
        let movesABook = list != nil && self.series.contains { entry in
            entry.standaloneVolumeID.map(changedIDs.contains) ?? false
        }
        let hasNewCover = isLive && context?.coverURL != nil
            && self.series.first { $0.id == series.id }?.coverURL != series.coverURL
        // No refresh does the next two for a live source.
        if movesABook {
            // A download whose context stays as it was still opens in the direction of its series.
            try? refreshSavedDownloadDirectionContexts(for: source)
        }
        if isLive, !changedIDs.isEmpty {
            Task { [weak self] in
                do {
                    try await self?.moveDownloads(of: changedIDs, in: source)
                } catch {
                    // Nobody has asked for the further pages.
                    if !isFurtherPage { self?.tell(error.localizedDescription) }
                }
            }
        }
        return (!changedIDs.isEmpty || hasNewCover, movesABook)
    }

    /// Enqueues a raw `OPDSPublication` for offline download and persists it in `CatalogStore`
    /// so it appears cleanly in both Downloads and Library. Saves the other books of its series in `list` too, and reads
    /// the rest of the list afterwards.
    ///
    /// `list` is that of the series in which the book was found, if it was found in one.
    func enqueueOPDSPublicationDownload(
        _ publication: OPDSPublication,
        source: Source,
        from list: OPDSSeriesList? = nil
    ) throws {
        let mediaKind = publication.mediaKind
        guard (mediaKind == .comic || mediaKind == .epub),
              let primaryAcquisition = publication.primaryAcquisitionLink
        else {
            throw AppEnvironmentError.invalidURL
        }

        let (volumeID, standaloneSeriesID) = try catalogStore.ids(
            listedAs: OPDSAdapter.volumeID(of: publication, sourceID: source.id),
            title: publication.title,
            sourceID: source.id
        )
        let isLive = browsesLive(source)
        let seriesID = resolvedOPDSSeriesID(
            for: publication, in: list?.series, source: source, isLive: isLive, volumeID: volumeID,
            standaloneSeriesID: standaloneSeriesID
        )
        let volume: Volume
        // An outdated source has a list from the server's old address, which must not go back into the library.
        if !hasMoved(source), list != nil || isLive {
            _ = try saveSeriesList(
                publication, from: list, source: source, isLive: isLive, volumeID: volumeID, seriesID: seriesID,
                fileURL: primaryAcquisition.href
            )
            volume = opdsVolume(
                for: publication, source: source, volumeID: volumeID, seriesID: seriesID, fileURL: primaryAcquisition.href
            )
        } else {
            let entry = opdsCatalogEntry(
                for: publication,
                in: list?.series,
                source: source,
                volumeID: volumeID,
                seriesID: seriesID,
                fileURL: primaryAcquisition.href
            )
            try catalogStore.upsertCatalog(
                sourceID: source.id,
                series: [entry.series],
                volumes: [entry.volume],
                pruneMissing: false,
                volumeAuthorUpdate: .preserveIfMissing
            )
            volume = entry.volume
        }
        try enqueueDownload(volume: volume, editions: volume.editions)
        reloadFromStore()
        if let list { readOn(list, of: source, intoSeries: seriesID, after: publication) }
    }

    /// What the library is to have of a publication: its volume and its series, under the IDs given.
    private func opdsCatalogEntry(
        for publication: OPDSPublication,
        in series: OPDSSeriesContext?,
        source: Source,
        volumeID: String,
        seriesID: String,
        fileURL: URL?
    ) -> (series: Series, volume: Volume) {
        let isGroupedSeries = seriesID.hasPrefix("\(source.id):series:")
        let namesOfSeries = [publication.series?.name, series?.title]
        let seriesTitle = namesOfSeries.lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? publication.title

        let existingSeries = self.series.first { $0.id == seriesID }
            ?? (try? catalogStore.fetchSeries(id: seriesID, sourceID: source.id))
        let existingVolumes = (try? catalogStore.fetchVolumes(seriesID: seriesID, includeEPUB: true)) ?? []
        let alreadyIndexed = existingVolumes.contains { $0.id == volumeID }
        let volumeCount = max(existingSeries?.volumeCount ?? 0, existingVolumes.count + (alreadyIndexed ? 0 : 1))
        let unreadCount = max(existingSeries?.unreadCount ?? 0, existingVolumes.filter { $0.progress?.isCompleted != true }.count + (alreadyIndexed ? 0 : 1))
        let isStandaloneBook = !isGroupedSeries && volumeCount == 1
        let primaryAuthor = publication.primaryAuthor
        let seriesAuthor = if isStandaloneBook {
            primaryAuthor ?? existingSeries?.author
        } else {
            existingSeries?.author ?? primaryAuthor
        }

        let resolvedSeries = Series(
            id: seriesID,
            sourceID: source.id,
            title: existingSeries?.title ?? seriesTitle,
            coverURL: existingSeries?.coverURL ?? (isGroupedSeries ? series?.coverURL : nil) ?? publication.coverURL,
            volumeCount: volumeCount,
            unreadCount: unreadCount,
            updatedAt: publication.updatedAt ?? existingSeries?.updatedAt ?? Date(),
            itemKind: isStandaloneBook ? .book : .series,
            editionCount: max(1, existingSeries?.editionCount ?? 1),
            standaloneVolumeID: isStandaloneBook ? volumeID : nil,
            author: seriesAuthor
        )
        let volume = opdsVolume(
            for: publication, source: source, volumeID: volumeID, seriesID: seriesID, fileURL: fileURL
        )
        return (resolvedSeries, volume)
    }

    private func opdsVolume(
        for publication: OPDSPublication, source: Source, volumeID: String, seriesID: String, fileURL: URL?
    ) -> Volume {
        let mediaKind = publication.mediaKind
        let editionLabel: String
        if let media = publication.primaryAcquisitionLink?.normalizedMediaType {
            switch media {
            case "application/epub+zip", "application/epub":
                editionLabel = "EPUB"
            case "application/vnd.comicbook+zip", "application/x-cbz", "application/cbz":
                editionLabel = "CBZ"
            case "application/vnd.comicbook-rar", "application/vnd.comicbook+rar", "application/x-cbr":
                editionLabel = "CBR"
            case "application/pdf":
                editionLabel = "PDF"
            default:
                editionLabel = mediaKind == .epub ? "EPUB" : "CBZ"
            }
        } else {
            editionLabel = mediaKind == .epub ? "EPUB" : "CBZ"
        }

        let edition = Edition(
            id: "\(OPDSAdapter.volumeID(of: publication, sourceID: source.id)):default",
            key: "default",
            label: editionLabel,
            pageCount: publication.effectivePageCount,
            isDefault: true,
            mediaKind: mediaKind,
            downloadState: .remote,
            volumeID: volumeID,
            remoteURL: fileURL,
            streamMetadata: publication.streamMetadata
        )
        return Volume(
            id: volumeID,
            sourceID: source.id,
            seriesID: seriesID,
            title: publication.title,
            volumeNumber: OPDSAdapter.volumeNumber(of: publication),
            coverURL: publication.coverURL,
            mediaKind: mediaKind,
            editions: [edition],
            author: publication.primaryAuthor
        )
    }

    private struct EPUBCacheMetadata: Codable, Sendable, Equatable {
        let sha256: String
        let remoteURL: String
        let etag: String?
        let lastModified: String?
        let byteSize: Int64
    }

    private enum EPUBCacheInspection: Sendable {
        case hit
        case missing
        case needsFreshDownload(offlineFallbackAllowed: Bool)
        case needsRevalidation(meta: EPUBCacheMetadata)
    }

    /// Deterministic directory name `sha256("source:\(sourceID)")` isolating cached EPUBs per source.
    public nonisolated static func epubCacheSourceDirectoryName(forSourceID sourceID: String) -> String {
        let digest = SHA256.hash(data: Data("source:\(sourceID)".utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Per-source EPUB cache directory `<Caches>/EPUBCache/<sha256("source:\(sourceID)")>`.
    public func epubCacheDirectory(forSourceID sourceID: String) -> URL {
        epubCacheDirectory.appendingPathComponent(
            Self.epubCacheSourceDirectoryName(forSourceID: sourceID),
            isDirectory: true
        )
    }

    /// Deterministic cache filename `<sha256>.epub` under a source's EPUB cache directory.
    public nonisolated static func epubCacheFilename(
        sourceID: String,
        volumeID: String,
        editionKey: String
    ) -> String {
        let payload = "\(sourceID)\0\(volumeID)\0\(editionKey)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex).epub"
    }

    /// Deterministic local cache URL under `<Caches>/EPUBCache/<sourceHash>/<key>.epub` for an EPUB edition.
    public func cachedEPUBURL(for volume: Volume, edition: Edition) -> URL {
        epubCacheDirectory(forSourceID: volume.sourceID).appendingPathComponent(
            Self.epubCacheFilename(sourceID: volume.sourceID, volumeID: volume.id, editionKey: edition.key),
            isDirectory: false
        )
    }

    private nonisolated static func epubCacheMetaURL(for epubURL: URL) -> URL {
        epubURL.deletingPathExtension().appendingPathExtension("meta")
    }

    /// Returns `true` when a valid cached EPUB archive already exists on disk for `(volume, edition)`.
    public func hasCachedEPUBFile(for volume: Volume, edition: Edition) -> Bool {
        let url = cachedEPUBURL(for: volume, edition: edition)
        return FileManager.default.fileExists(atPath: url.path) && EPUBArchive.isEPUBArchive(at: url)
    }

    func activeEPUBCacheWaiterCount(for volume: Volume, edition: Edition) -> Int {
        let key = Self.epubCacheFilename(
            sourceID: volume.sourceID,
            volumeID: volume.id,
            editionKey: edition.key
        )
        return inFlightEPUBCacheTasks[key]?.activeWaiterCount ?? 0
    }

    private func expectedEPUBSHA256(
        for volume: Volume,
        edition: Edition,
        source: Source?
    ) -> String? {
        guard source?.kind == .taiyaku else { return nil }
        if let detail = workDetailCache[volume.id],
           let sidecarEdition = detail.editions[edition.key],
           sidecarEdition.members.count == 1
        {
            let hash = sidecarEdition.members[0].sha256
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !hash.isEmpty {
                return hash
            }
        }
        if let layout = try? progressStore.fetchEditionLayout(volumeID: volume.id, editionKey: edition.key),
           layout.members.count == 1
        {
            let hash = layout.members[0].sha256
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if !hash.isEmpty {
                return hash
            }
        }
        return nil
    }

    // MARK: - Taiyaku /book Cache & Pinning

    public func hasCachedTaiyakuBook(for volume: Volume) -> Bool {
        (try? bookCacheStore.loadBookJSON(volumeID: volume.id)) != nil
    }

    private func cacheBookProgressRevisions(from document: TaiyakuBookDocument, volumeID: String) {
        var revisions: [String: String] = [:]
        for (editionKey, edition) in document.editions {
            if let revision = edition.progressRevision {
                revisions[editionKey] = revision
            }
        }
        bookProgressRevisions[volumeID] = revisions
    }

    private func cachedBookProgressRevision(forVolumeID volumeID: String, editionKey: String) -> String? {
        if let cachedMap = bookProgressRevisions[volumeID] {
            return cachedMap[editionKey]
        }
        guard let document = cachedBookDocument(forVolumeID: volumeID) else {
            return nil
        }
        cacheBookProgressRevisions(from: document, volumeID: volumeID)
        return bookProgressRevisions[volumeID]?[editionKey]
    }

    private func cachedBookDocument(forVolumeID volumeID: String) -> TaiyakuBookDocument? {
        guard let cached = try? bookCacheStore.loadBookJSON(volumeID: volumeID) else {
            return nil
        }
        return try? JSONDecoder().decode(TaiyakuBookDocument.self, from: cached.data)
    }

    private nonisolated static func isTransientBookFetchError(_ error: Error) -> Bool {
        if case TaiyakuAPIError.unauthorized = error {
            return false
        }
        if case TaiyakuAPIError.httpStatus(let code, _) = error {
            return code == 408 || code == 429 || code >= 500
        }
        if error is DecodingError {
            return false
        }
        return true
    }

    private nonisolated static func referencedImageIndices(in edition: TaiyakuBookEdition) -> [Int] {
        var indices = Set<Int>()
        for figure in edition.figures {
            indices.insert(figure.image)
        }
        for block in edition.blocks {
            for mark in block.marks {
                if case .image(_, _, let imageIndex, _, _) = mark {
                    indices.insert(imageIndex)
                }
            }
        }
        return indices.sorted()
    }

    private func fetchBookWithSingleRetry(
        client: TaiyakuClient,
        slug: String
    ) async throws -> TaiyakuBookFetchResult {
        var attempt = 0
        while true {
            do {
                return try await client.fetchBook(work: slug, etag: nil)
            } catch {
                guard attempt == 0,
                      !Task.isCancelled,
                      Self.isTransientBookFetchError(error)
                else {
                    throw error
                }
                attempt += 1
            }
        }
    }

    private func fetchBookImageWithSingleRetry(
        client: TaiyakuClient,
        slug: String,
        editionKey: String,
        imageIndex: Int,
        imageVersion: String?
    ) async throws -> TaiyakuBookImageFetchResult {
        var attempt = 0
        while true {
            do {
                return try await client.fetchBookImageData(
                    work: slug,
                    edition: editionKey,
                    index: imageIndex,
                    imageVersion: imageVersion,
                    etag: nil
                )
            } catch {
                guard attempt == 0,
                      !Task.isCancelled,
                      Self.isTransientBookFetchError(error)
                else {
                    throw error
                }
                attempt += 1
            }
        }
    }

    /// Pins `/book` JSON and every image referenced by `record.editionKey` after an EPUB download verifies.
    /// Download-only (`403`) and older (`404`) servers skip cleanly without failing the download.
    public func pinTaiyakuBookForDownload(
        record: DownloadRecord,
        mediaKind: MediaKind
    ) async -> DownloadPostVerificationOutcome {
        guard mediaKind == .epub,
              let source = source(id: record.sourceID),
              source.kind == .taiyaku,
              let baseURL = source.baseURL
        else {
            return .completed
        }
        let expectedEpoch = sessionEpoch(for: source.id)
        let slug = TaiyakuClient.workSlug(fromVolumeID: record.volumeID, sourceID: source.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )

        let fetchResult: TaiyakuBookFetchResult
        do {
            fetchResult = try await fetchBookWithSingleRetry(client: client, slug: slug)
        } catch {
            return .failed("Could not cache book data for offline reading. \(error.localizedDescription)")
        }

        guard !Task.isCancelled,
              sessionEpoch(for: source.id) == expectedEpoch,
              !hasMoved(source)
        else {
            return .failed("Source changed while caching book data.")
        }

        switch fetchResult {
        case .unavailable(.streamingNotAllowed), .unavailable(.endpointUnsupported), .notModified:
            return .completed
        case .document(let document, let rawJSON, let etag):
            guard let bookEdition = document.editions[record.editionKey] else {
                return .completed
            }
            do {
                try bookCacheStore.saveBookJSON(
                    rawJSON,
                    etag: etag,
                    volumeID: record.volumeID,
                    sourceID: source.id,
                    workSlug: slug,
                    pinEditionKey: record.editionKey
                )
                cacheBookProgressRevisions(from: document, volumeID: record.volumeID)
            } catch {
                return .failed("Could not save book data for offline reading. \(error.localizedDescription)")
            }

            let imageIndices = Self.referencedImageIndices(in: bookEdition)
            for imageIndex in imageIndices {
                do {
                    let imageResult = try await fetchBookImageWithSingleRetry(
                        client: client,
                        slug: slug,
                        editionKey: record.editionKey,
                        imageIndex: imageIndex,
                        imageVersion: bookEdition.imageVersion
                    )
                    guard !Task.isCancelled,
                          sessionEpoch(for: source.id) == expectedEpoch,
                          !hasMoved(source)
                    else {
                        try? bookCacheStore.unpinEdition(record.editionKey, volumeID: record.volumeID, sourceID: source.id)
                        return .failed("Source changed while caching book images.")
                    }
                    if case .image(let data, let mimeType, _) = imageResult {
                        try bookCacheStore.saveImage(
                            data,
                            mimeType: mimeType,
                            volumeID: record.volumeID,
                            sourceID: source.id,
                            editionKey: record.editionKey,
                            imageIndex: imageIndex,
                            imageVersion: bookEdition.imageVersion,
                            pinned: true
                        )
                    }
                } catch {
                    try? bookCacheStore.unpinEdition(record.editionKey, volumeID: record.volumeID, sourceID: source.id)
                    return .failed("Could not cache book images for offline reading. \(error.localizedDescription)")
                }
            }
            return .completed
        }
    }

    /// Loads `/book` from disk immediately when cached, otherwise fetches it into the streamed tier.
    /// Pinned cache hits start as `isOffline: true` until background revalidation confirms connectivity.
    public func loadTaiyakuBookForReader(
        volume: Volume,
        source: Source?
    ) async -> TaiyakuBookLoadOutcome {
        let resolvedSource = source ?? self.source(id: volume.sourceID)
        guard let resolvedSource,
              resolvedSource.kind == .taiyaku,
              let baseURL = resolvedSource.baseURL
        else {
            return .fallback(reason: nil, errorMessage: nil)
        }

        if let cached = try? bookCacheStore.loadBookJSON(volumeID: volume.id),
           let decoded = try? JSONDecoder().decode(TaiyakuBookDocument.self, from: cached.data)
        {
            cacheBookProgressRevisions(from: decoded, volumeID: volume.id)
            return .loaded(book: decoded, fromCache: true, isOffline: cached.record.isPinned)
        }

        let expectedEpoch = sessionEpoch(for: resolvedSource.id)
        let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: resolvedSource.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: resolvedSource)?.taiyakuCredentials,
            session: customURLSession
        )

        do {
            let result = try await client.fetchBook(work: slug, etag: nil)
            guard sessionEpoch(for: resolvedSource.id) == expectedEpoch,
                  !hasMoved(resolvedSource)
            else {
                return .fallback(reason: nil, errorMessage: "Source changed.")
            }
            switch result {
            case .document(let document, let rawJSON, let etag):
                try? bookCacheStore.saveBookJSON(
                    rawJSON,
                    etag: etag,
                    volumeID: volume.id,
                    sourceID: resolvedSource.id,
                    workSlug: slug,
                    pinEditionKey: nil
                )
                try? bookCacheStore.enforceStreamedLimit(epubCacheLimitBytes)
                cacheBookProgressRevisions(from: document, volumeID: volume.id)
                return .loaded(book: document, fromCache: false, isOffline: false)
            case .notModified:
                return .fallback(reason: nil, errorMessage: nil)
            case .unavailable(let reason):
                return .fallback(reason: reason, errorMessage: nil)
            }
        } catch {
            return .fallback(reason: nil, errorMessage: error.localizedDescription)
        }
    }

    /// Revalidates a cached `/book` entry with `If-None-Match` and returns the updated document on `200`.
    public func revalidateTaiyakuBook(
        volume: Volume,
        source: Source?
    ) async -> TaiyakuBookDocument? {
        if case .updated(let document) = await revalidateTaiyakuBookOutcome(volume: volume, source: source) {
            return document
        }
        return nil
    }

    func revalidateTaiyakuBookOutcome(
        volume: Volume,
        source: Source?
    ) async -> TaiyakuBookRevalidationOutcome {
        let resolvedSource = source ?? self.source(id: volume.sourceID)
        guard let resolvedSource,
              resolvedSource.kind == .taiyaku,
              let baseURL = resolvedSource.baseURL,
              let cached = try? bookCacheStore.loadBookJSON(volumeID: volume.id)
        else {
            return .failed
        }

        let expectedEpoch = sessionEpoch(for: resolvedSource.id)
        let slug = cached.record.workSlug.isEmpty
            ? TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: resolvedSource.id)
            : cached.record.workSlug
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: resolvedSource)?.taiyakuCredentials,
            session: customURLSession
        )

        do {
            let result = try await client.fetchBook(work: slug, etag: cached.record.etag)
            guard sessionEpoch(for: resolvedSource.id) == expectedEpoch,
                  !hasMoved(resolvedSource)
            else {
                return .failed
            }
            switch result {
            case .document(let document, let rawJSON, let etag):
                // Write back to the pinned tier when pinned so `loadBookJSON` never keeps serving stale pinned JSON.
                let pinKey = cached.record.isPinned ? cached.record.pinnedEditions.first : nil
                try? bookCacheStore.saveBookJSON(
                    rawJSON,
                    etag: etag,
                    volumeID: volume.id,
                    sourceID: resolvedSource.id,
                    workSlug: slug,
                    pinEditionKey: pinKey
                )
                if pinKey == nil {
                    try? bookCacheStore.enforceStreamedLimit(epubCacheLimitBytes)
                }
                cacheBookProgressRevisions(from: document, volumeID: volume.id)
                return .updated(document)
            case .notModified:
                return .notModified
            case .unavailable(let reason):
                return .unavailable(reason)
            }
        } catch {
            return Self.isConnectionFailure(error) ? .offline : .failed
        }
    }

    /// Loads an edition image from `BookCacheStore`, fetching and caching it on demand when online.
    public func loadTaiyakuBookImage(
        volume: Volume,
        source: Source?,
        editionKey: String,
        imageIndex: Int,
        imageVersion: String?
    ) async -> (data: Data, mimeType: String?)? {
        if let cached = bookCacheStore.loadImage(
            volumeID: volume.id,
            editionKey: editionKey,
            imageIndex: imageIndex,
            expectedImageVersion: imageVersion
        ) {
            return cached
        }
        let resolvedSource = source ?? self.source(id: volume.sourceID)
        guard let resolvedSource,
              resolvedSource.kind == .taiyaku,
              let baseURL = resolvedSource.baseURL
        else {
            return nil
        }

        let expectedEpoch = sessionEpoch(for: resolvedSource.id)
        let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: resolvedSource.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: resolvedSource)?.taiyakuCredentials,
            session: customURLSession
        )

        do {
            let result = try await client.fetchBookImageData(
                work: slug,
                edition: editionKey,
                index: imageIndex,
                imageVersion: imageVersion,
                etag: nil
            )
            guard sessionEpoch(for: resolvedSource.id) == expectedEpoch,
                  !hasMoved(resolvedSource),
                  case .image(let data, let mimeType, _) = result
            else {
                return nil
            }
            let isPinnedEdition = (try? bookCacheStore.loadBookJSON(volumeID: volume.id))?
                .record.pinnedEditions.contains(editionKey) ?? false
            try? bookCacheStore.saveImage(
                data,
                mimeType: mimeType,
                volumeID: volume.id,
                sourceID: resolvedSource.id,
                editionKey: editionKey,
                imageIndex: imageIndex,
                imageVersion: imageVersion,
                pinned: isPinnedEdition
            )
            if !isPinnedEdition {
                try? bookCacheStore.enforceStreamedLimit(epubCacheLimitBytes)
            }
            return (data, mimeType)
        } catch {
            return nil
        }
    }

    /// Resolves a local file URL for an EPUB edition, preferring:
    /// 1) completed offline downloads from `DownloadManager`,
    /// 2) local file imports (`remoteURL.isFileURL`),
    /// 3) `<Caches>/EPUBCache/<sourceHash>/<key>.epub` validated against expected SHA-256 / ETag / remote URL.
    public func resolveLocalEPUBFile(for volume: Volume, edition: Edition) async throws -> URL {
        try await resolveLocalEPUBFile(for: volume, edition: edition, source: nil)
    }

    fileprivate func resolveLocalEPUBFile(
        for volume: Volume,
        edition: Edition,
        source overrideSource: Source?
    ) async throws -> URL {
        let liveState = downloadManager.state(
            sourceID: volume.sourceID,
            volumeID: volume.id,
            editionKey: edition.key
        )
        if let localPath = liveState.localPath ?? edition.downloadState.localPath,
           !localPath.isEmpty,
           FileManager.default.fileExists(atPath: localPath)
        {
            return URL(fileURLWithPath: localPath)
        }

        let resolvedSource = resolvedSource(id: volume.sourceID, override: overrideSource)
        if let remoteURL = edition.remoteURL,
           remoteURL.isFileURL,
           (resolvedSource == nil || resolvedSource?.kind == .local),
           FileManager.default.fileExists(atPath: remoteURL.path)
        {
            return remoteURL
        }

        try Task.checkCancellation()
        let cacheURL = cachedEPUBURL(for: volume, edition: edition)
        let metaURL = Self.epubCacheMetaURL(for: cacheURL)
        let resolvedRemoteURL = resolvedRemoteDownloadURL(for: volume, edition: edition, source: resolvedSource)
        let expectedSHA256 = expectedEPUBSHA256(for: volume, edition: edition, source: resolvedSource)
        let remoteURLString = resolvedRemoteURL?.absoluteString

        let inspection = await Task.detached(priority: .userInitiated) { () -> EPUBCacheInspection in
            let fm = FileManager.default
            guard fm.fileExists(atPath: cacheURL.path) else {
                try? fm.removeItem(at: metaURL)
                return .missing
            }
            guard EPUBArchive.isEPUBArchive(at: cacheURL) else {
                try? fm.removeItem(at: cacheURL)
                try? fm.removeItem(at: metaURL)
                return .missing
            }
            let meta = Self.readEPUBCacheMetadata(at: metaURL)
            if let expectedSHA256 {
                let cachedSHA256 = meta?.sha256.lowercased() ?? Self.sha256Hex(ofFileAt: cacheURL)
                if cachedSHA256 != expectedSHA256 {
                    return .needsFreshDownload(offlineFallbackAllowed: false)
                }
            }
            if let meta, let remoteURLString, meta.remoteURL != remoteURLString {
                return .needsFreshDownload(offlineFallbackAllowed: true)
            }
            if let meta, remoteURLString != nil, (meta.etag != nil || meta.lastModified != nil) {
                return .needsRevalidation(meta: meta)
            }
            Self.touchEPUBCacheEntry(at: cacheURL, metaURL: metaURL)
            return .hit
        }.value
        try Task.checkCancellation()
        if case .hit = inspection {
            return cacheURL
        }

        guard let remoteURL = resolvedRemoteURL,
              let scheme = remoteURL.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            throw AppEnvironmentError.invalidURL
        }

        let cacheKey = Self.epubCacheFilename(
            sourceID: volume.sourceID,
            volumeID: volume.id,
            editionKey: edition.key
        )
        if let existingDownload = inFlightEPUBCacheTasks[cacheKey],
           let waiterID = existingDownload.reserveWaiter()
        {
            return try await existingDownload.awaitResult(waiterID: waiterID)
        }

        var request: URLRequest
        let explicitSession = customURLSession
        let auth = resolvedSource.flatMap { authHeader(for: $0) } ?? authHeader(for: volume.sourceID)
        let isOPDS = resolvedSource?.kind == .opds
        if let resolvedSource,
           resolvedSource.kind == .taiyaku,
           let baseURL = resolvedSource.baseURL
        {
            let client = TaiyakuClient(
                baseURL: baseURL,
                credentials: credentials(for: resolvedSource)?.taiyakuCredentials,
                session: customURLSession
            )
            request = client.authorizedRequest(
                for: remoteURL,
                timeoutInterval: TaiyakuClient.defaultFileTimeout
            )
        } else {
            var built = URLRequest(url: remoteURL, authorization: auth)
            built.cachePolicy = .reloadIgnoringLocalCacheData
            built.timeoutInterval = TaiyakuClient.defaultFileTimeout
            request = built
        }

        let revalidationMeta: EPUBCacheMetadata?
        let offlineFallbackAllowed: Bool
        switch inspection {
        case .hit:
            return cacheURL
        case .missing:
            revalidationMeta = nil
            offlineFallbackAllowed = false
        case .needsFreshDownload(let allowFallback):
            revalidationMeta = nil
            offlineFallbackAllowed = allowFallback
        case .needsRevalidation(let meta):
            revalidationMeta = meta
            offlineFallbackAllowed = true
            if let etag = meta.etag, !etag.isEmpty {
                request.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }
            if let lastModified = meta.lastModified, !lastModified.isEmpty {
                request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        let cacheDirectory = epubCacheDirectory
        let cacheLimitBytes = epubCacheLimitBytes
        let sourceID = volume.sourceID
        let initialRevision = sourceRevision(for: sourceID)
        let revisionsLock = sourceRevisions
        let isSourceStillValid: @Sendable () -> Bool = {
            revisionsLock.withLock { $0[sourceID] } == initialRevision
        }
        let finalRequest = request
        let download = InFlightEPUBCacheDownload(
            sourceID: sourceID,
            onComplete: { [weak self] finished in
                if self?.inFlightEPUBCacheTasks[cacheKey] === finished {
                    self?.inFlightEPUBCacheTasks.removeValue(forKey: cacheKey)
                }
            },
            operation: {
                let (tempURL, response): (URL, URLResponse)
                do {
                    if let explicitSession {
                        (tempURL, response) = try await explicitSession.download(for: finalRequest, authorization: auth)
                    } else {
                        (tempURL, response) = try await AuthenticatedSessionPool.shared.download(
                            for: finalRequest,
                            authHeader: auth
                        )
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if Task.isCancelled {
                        throw CancellationError()
                    }
                    if let urlError = error as? URLError, urlError.code == .cancelled {
                        throw CancellationError()
                    }
                    if offlineFallbackAllowed,
                       error is URLError,
                       isSourceStillValid(),
                       FileManager.default.fileExists(atPath: cacheURL.path)
                    {
                        Self.touchEPUBCacheEntry(at: cacheURL, metaURL: metaURL)
                        return cacheURL
                    }
                    throw error
                }
                return try await Self.persistValidatedEPUBDownload(
                    tempURL: tempURL,
                    response: response,
                    remoteURL: remoteURL,
                    cacheRootDirectory: cacheDirectory,
                    cacheURL: cacheURL,
                    metaURL: metaURL,
                    revalidationMeta: revalidationMeta,
                    cacheLimitBytes: cacheLimitBytes,
                    isOPDS: isOPDS,
                    isSourceStillValid: isSourceStillValid
                )
            }
        )

        inFlightEPUBCacheTasks[cacheKey] = download
        return try await download.awaitResult(waiterID: download.starterID)
    }

    private nonisolated static func persistValidatedEPUBDownload(
        tempURL: URL,
        response: URLResponse,
        remoteURL: URL,
        cacheRootDirectory: URL,
        cacheURL: URL,
        metaURL: URL,
        revalidationMeta: EPUBCacheMetadata?,
        cacheLimitBytes: Int64,
        isOPDS: Bool,
        isSourceStillValid: @escaping @Sendable () -> Bool
    ) async throws -> URL {
        let persistenceTask = Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            var stagedURL: URL?
            defer {
                if fm.fileExists(atPath: tempURL.path) {
                    try? fm.removeItem(at: tempURL)
                }
                if let stagedURL, fm.fileExists(atPath: stagedURL.path) {
                    try? fm.removeItem(at: stagedURL)
                }
            }

            try Task.checkCancellation()
            guard isSourceStillValid() else {
                throw CancellationError()
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                throw isOPDS ? OPDSError.invalidResponse : TaiyakuAPIError.invalidResponse
            }
            if httpResponse.statusCode == 304,
               let existingMeta = revalidationMeta,
               fm.fileExists(atPath: cacheURL.path)
            {
                let updatedMeta = EPUBCacheMetadata(
                    sha256: existingMeta.sha256,
                    remoteURL: remoteURL.absoluteString,
                    etag: httpResponse.value(forHTTPHeaderField: "ETag") ?? existingMeta.etag,
                    lastModified: httpResponse.value(forHTTPHeaderField: "Last-Modified") ?? existingMeta.lastModified,
                    byteSize: existingMeta.byteSize
                )
                Self.writeEPUBCacheMetadata(updatedMeta, to: metaURL)
                Self.touchEPUBCacheEntry(at: cacheURL, metaURL: metaURL)
                return cacheURL
            }
            if httpResponse.statusCode == 401 {
                throw isOPDS ? OPDSError.unauthorized : TaiyakuAPIError.unauthorized
            }
            guard (200...299).contains(httpResponse.statusCode) else {
                throw isOPDS
                    ? OPDSError.httpStatus(httpResponse.statusCode, "")
                    : TaiyakuAPIError.httpStatus(httpResponse.statusCode, "")
            }

            guard EPUBArchive.isEPUBArchive(at: tempURL) else {
                if ZIPVerifier.looksLikeHTML(mimeType: httpResponse.mimeType, fileURL: tempURL) {
                    throw AppEnvironmentError.serverSentWebPage
                }
                throw AppEnvironmentError.unsupportedLocalArchive(remoteURL.lastPathComponent)
            }

            let fileSHA256 = Self.sha256Hex(ofFileAt: tempURL) ?? ""
            let fileByteSize = Self.fileByteSize(at: tempURL)

            try Task.checkCancellation()
            guard isSourceStillValid() else {
                throw CancellationError()
            }
            let sourceCacheDirectory = cacheURL.deletingLastPathComponent()
            try fm.createDirectory(at: sourceCacheDirectory, withIntermediateDirectories: true)
            let siblingTemp = sourceCacheDirectory.appendingPathComponent(
                ".\(UUID().uuidString).epub.tmp",
                isDirectory: false
            )
            stagedURL = siblingTemp
            do {
                try fm.moveItem(at: tempURL, to: siblingTemp)
            } catch {
                try fm.copyItem(at: tempURL, to: siblingTemp)
            }

            try Task.checkCancellation()
            guard isSourceStillValid() else {
                throw CancellationError()
            }
            if fm.fileExists(atPath: cacheURL.path) {
                _ = try fm.replaceItemAt(cacheURL, withItemAt: siblingTemp)
            } else {
                try fm.moveItem(at: siblingTemp, to: cacheURL)
            }

            let meta = EPUBCacheMetadata(
                sha256: fileSHA256,
                remoteURL: remoteURL.absoluteString,
                etag: httpResponse.value(forHTTPHeaderField: "ETag"),
                lastModified: httpResponse.value(forHTTPHeaderField: "Last-Modified"),
                byteSize: fileByteSize
            )
            Self.writeEPUBCacheMetadata(meta, to: metaURL)
            Self.touchEPUBCacheEntry(at: cacheURL, metaURL: metaURL)
            Self.enforceEPUBCacheLimit(
                in: cacheRootDirectory,
                limitBytes: cacheLimitBytes,
                protectedURL: cacheURL
            )
            return cacheURL
        }
        return try await withTaskCancellationHandler {
            try await persistenceTask.value
        } onCancel: {
            persistenceTask.cancel()
        }
    }

    private nonisolated static func readEPUBCacheMetadata(at url: URL) -> EPUBCacheMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(EPUBCacheMetadata.self, from: data)
    }

    private nonisolated static func writeEPUBCacheMetadata(_ meta: EPUBCacheMetadata, to url: URL) {
        guard let data = try? JSONEncoder().encode(meta) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private nonisolated static func touchEPUBCacheEntry(at epubURL: URL, metaURL: URL) {
        let now = Date()
        let fm = FileManager.default
        try? fm.setAttributes([.modificationDate: now], ofItemAtPath: epubURL.path)
        if fm.fileExists(atPath: metaURL.path) {
            try? fm.setAttributes([.modificationDate: now], ofItemAtPath: metaURL.path)
        }
    }

    private nonisolated static func fileByteSize(at url: URL) -> Int64 {
        if let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize {
            return Int64(size)
        }
        if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = attrs[.size] as? NSNumber
        {
            return size.int64Value
        }
        return 0
    }

    private nonisolated static func sha256Hex(ofFileAt url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data
            do {
                guard let read = try handle.read(upToCount: 64 * 1024), !read.isEmpty else {
                    break
                }
                chunk = read
            } catch {
                return nil
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func enforceEPUBCacheLimit(
        in cacheRootDirectory: URL,
        limitBytes: Int64,
        protectedURL: URL?
    ) {
        struct Entry {
            let epubURL: URL
            let metaURL: URL
            let modificationDate: Date
            let totalBytes: Int64
        }

        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: cacheRootDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var entries: [Entry] = []
        for case let fileURL as URL in enumerator {
            guard fileURL.pathExtension.lowercased() == "epub" else { continue }
            let values = try? fileURL.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
            )
            guard values?.isRegularFile == true else { continue }
            let metaURL = epubCacheMetaURL(for: fileURL)
            let epubSize = Int64(values?.fileSize ?? 0)
            let metaSize = fm.fileExists(atPath: metaURL.path) ? fileByteSize(at: metaURL) : 0
            entries.append(
                Entry(
                    epubURL: fileURL,
                    metaURL: metaURL,
                    modificationDate: values?.contentModificationDate ?? .distantPast,
                    totalBytes: epubSize + metaSize
                )
            )
        }

        var currentTotal = entries.reduce(Int64(0)) { $0 + $1.totalBytes }
        guard currentTotal > limitBytes else { return }

        let protectedPath = protectedURL?.standardizedFileURL.path
        entries.sort { $0.modificationDate < $1.modificationDate }

        for entry in entries {
            guard currentTotal > limitBytes else { break }
            if let protectedPath, entry.epubURL.standardizedFileURL.path == protectedPath {
                continue
            }
            try? fm.removeItem(at: entry.epubURL)
            if fm.fileExists(atPath: entry.metaURL.path) {
                try? fm.removeItem(at: entry.metaURL)
            }
            currentTotal -= entry.totalBytes
        }
    }

    private func cancelInFlightEPUBCacheTasks(forSourceID sourceID: String) {
        let matchingKeys = inFlightEPUBCacheTasks.compactMap { key, download in
            download.sourceID == sourceID ? key : nil
        }
        for key in matchingKeys {
            inFlightEPUBCacheTasks.removeValue(forKey: key)?.cancel()
        }
    }

    private func removeEPUBCache(forSourceID sourceID: String) {
        cancelInFlightEPUBCacheTasks(forSourceID: sourceID)
        let sourceDir = epubCacheDirectory(forSourceID: sourceID)
        if FileManager.default.fileExists(atPath: sourceDir.path) {
            try? FileManager.default.removeItem(at: sourceDir)
        }
    }

    /// Resolves a `PageProvider` for a given volume + edition, preferring local offline CBZ archives
    /// before falling back to authenticated remote streaming.
    public func makePageProvider(
        for volume: Volume,
        edition: Edition,
        directProvider: (any PageProvider)? = nil
    ) -> (any PageProvider)? {
        if let directProvider {
            return directProvider
        }

        let listing = pageListing(forSourceID: volume.sourceID)
        let liveState = downloadManager.state(
            sourceID: volume.sourceID,
            volumeID: volume.id,
            editionKey: edition.key
        )
        let localPath = liveState.localPath ?? edition.downloadState.localPath
        if let localPath, FileManager.default.fileExists(atPath: localPath) {
            if let archive = try? CBZArchiveReader(fileURL: URL(fileURLWithPath: localPath), listing: listing) {
                return archive
            }
        }

        if let remoteURL = edition.remoteURL,
           remoteURL.isFileURL,
           FileManager.default.fileExists(atPath: remoteURL.path),
           let archive = try? CBZArchiveReader(fileURL: remoteURL, listing: listing)
        {
            return archive
        }

        guard let source = source(id: volume.sourceID) else {
            return nil
        }

        switch source.kind {
        case .taiyaku:
            guard let baseURL = source.baseURL else { return nil }
            let client = TaiyakuClient(
                baseURL: baseURL,
                credentials: credentials(for: source)?.taiyakuCredentials,
                session: customURLSession
            )
            let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: source.id)
            return TaiyakuRemotePageProvider(
                client: client,
                work: slug,
                edition: edition.key,
                pageCount: edition.pageCount,
                longEdge: 2200
            )
        case .opds:
            guard let streamMetadata = edition.streamMetadata else {
                return nil
            }
            let adapter = makeOPDSAdapter()
            return try? adapter.makePageProvider(
                for: streamMetadata,
                fallbackPageCount: edition.pageCount,
                authHeader: authHeader(for: source)
            )
        case .local:
            return nil
        }
    }

    /// Fetches full `TaiyakuWorkDetail` (sidecar page counts and L0 alignments) for a Taiyaku volume.
    public func fetchTaiyakuWorkDetail(for volume: Volume) async -> TaiyakuWorkDetail? {
        try? await fetchTaiyakuWorkDetailThrowing(for: volume)
    }

    /// Fetches full `TaiyakuWorkDetail`, propagating network or auth failures to callers.
    public func fetchTaiyakuWorkDetailThrowing(for volume: Volume) async throws -> TaiyakuWorkDetail {
        guard let source = source(id: volume.sourceID),
              source.kind == .taiyaku,
              let baseURL = source.baseURL
        else {
            throw AppEnvironmentError.missingSource
        }
        let expectedEpoch = sessionEpoch(for: source.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: source.id)
        let detail = try await client.fetchWorkDetail(slug: slug)
        guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
            throw CancellationError()
        }
        workDetailCache[volume.id] = detail
        persistWorkDetail(detail, volumeID: volume.id, sourceID: source.id)
        return detail
    }

    /// Hydrates an OPDS edition that only carries a `manifestURL` into direct `readingOrder` or PSE streaming.
    public func hydrateOPDSManifest(for volume: Volume, edition: Edition) async throws -> Edition {
        guard let source = source(id: volume.sourceID),
              source.kind == .opds,
              let manifestURL = edition.streamMetadata?.manifestURL
        else {
            throw AppEnvironmentError.streamingUnavailable
        }
        let adapter = makeOPDSAdapter()
        let manifestPub = try await adapter.fetchPublicationManifest(
            url: manifestURL,
            authHeader: authHeader(for: source)
        )
        var mergedMeta = manifestPub.streamMetadata ?? edition.streamMetadata ?? OPDSStreamMetadata()
        if mergedMeta.manifestURL == nil {
            mergedMeta.manifestURL = manifestURL
        }
        guard mergedMeta.hasDirectStream else {
            throw AppEnvironmentError.streamingUnavailable
        }
        var updated = edition
        updated.streamMetadata = mergedMeta
        let hydratedCount = manifestPub.effectivePageCount
        if hydratedCount > 0 {
            updated.pageCount = hydratedCount
        }
        try? catalogStore.updateStream(of: updated)
        return updated
    }

    /// Reconciles remote Taiyaku sidecar details, separates comic vs EPUB editions, and compares
    /// server progress against `ProgressStore` (newest `updatedAt` wins, or remote wins when no
    /// local progress exists).
    public func prepareTaiyakuReader(
        for volume: Volume,
        currentEditions: [Edition],
        explicitEditionKey: String? = nil,
        explicitPage: Int? = nil,
        preferredMediaKind: MediaKind? = nil
    ) async throws -> TaiyakuReaderPreparation {
        guard let source = source(id: volume.sourceID),
              source.kind == .taiyaku,
              let baseURL = source.baseURL
        else {
            throw AppEnvironmentError.missingSource
        }

        let expectedEpoch = sessionEpoch(for: source.id)
        let client = TaiyakuClient(
            baseURL: baseURL,
            credentials: credentials(for: source)?.taiyakuCredentials,
            session: customURLSession
        )
        let slug = TaiyakuClient.workSlug(fromVolumeID: volume.id, sourceID: source.id)

        if (try? catalogStore.hasPendingLibraryMark(volumeID: volume.id)) == true {
            await flushPendingLibraryMarks(forSourceID: source.id)
            guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                throw CancellationError()
            }
        }

        let sends = confirmedSends[volume.id]
        var observationSeqFloor = (try? progressStore.maxConfirmedSaveSequence(volumeID: volume.id)) ?? 0
        async let detailTask = client.fetchWorkDetail(slug: slug)
        async let positionsTask = fetchProgressState(of: volume.id, slug: slug, client: client)

        let detail: TaiyakuWorkDetail?
        var detailFetchError: Error?
        do {
            let fetched = try await detailTask
            guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                _ = try? await positionsTask
                throw CancellationError()
            }
            workDetailCache[volume.id] = fetched
            persistWorkDetail(fetched, volumeID: volume.id, sourceID: source.id)
            detail = fetched
        } catch {
            if sessionEpoch(for: source.id) != expectedEpoch || hasMoved(source) {
                _ = try? await positionsTask
                throw CancellationError()
            }
            // Only fall back to disk-persisted sidecar JSON on connection failures so explicit
            // server errors (e.g. HTTP 500/404 after a refresh evicted memory cache) do not serve stale data.
            detail = workDetailCache[volume.id]
                ?? (Self.isConnectionFailure(error) ? persistedWorkDetail(forVolumeID: volume.id) : nil)
            detailFetchError = error
        }

        var remotePositions: [TaiyakuPositionDTO]
        var remoteClearedID: String?
        var progressFetchError: Error?
        do {
            let remoteState = try await positionsTask
            remotePositions = remoteState.positions
            remoteClearedID = remoteState.cleared
            guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                throw CancellationError()
            }
            // A send can also land after the positions were read, while the detail was still on its way.
            if confirmedSends[volume.id] != sends {
                observationSeqFloor = (try? progressStore.maxConfirmedSaveSequence(volumeID: volume.id)) ?? observationSeqFloor
                let refreshedState = try await fetchProgressState(of: volume.id, slug: slug, client: client)
                remotePositions = refreshedState.positions
                remoteClearedID = refreshedState.cleared
                guard sessionEpoch(for: source.id) == expectedEpoch, !hasMoved(source) else {
                    throw CancellationError()
                }
            }
        } catch {
            if Self.isCancellationError(error) || sessionEpoch(for: source.id) != expectedEpoch || hasMoved(source) {
                throw CancellationError()
            }
            remotePositions = []
            remoteClearedID = nil
            progressFetchError = error
        }

        if detail == nil,
           let error = detailFetchError ?? progressFetchError,
           !currentEditions.contains(where: { isEditionAvailableOffline(volume: volume, edition: $0) || $0.pageCount > 0 })
        {
            throw error
        }

        var comicEditions: [Edition] = []
        var bookEditions: [Edition] = []
        var editionsToPersist: [Edition] = []

        if let detail {
            for edition in currentEditions {
                if let sidecarEdition = detail.editions[edition.key] {
                    var copy = edition
                    if !sidecarEdition.label.isEmpty,
                       edition.label.isEmpty || edition.label == edition.key
                    {
                        copy.label = sidecarEdition.label
                    }
                    if sidecarEdition.totalPages > 0 {
                        copy.pageCount = sidecarEdition.totalPages
                    }
                    let isBook = sidecarEdition.book ?? (edition.mediaKind == .epub || sidecarEdition.isBook)
                    if isBook {
                        copy.mediaKind = .epub
                        bookEditions.append(copy)
                    } else {
                        copy.mediaKind = .comic
                        comicEditions.append(copy)
                    }
                    editionsToPersist.append(copy)
                } else if edition.mediaKind == .epub {
                    bookEditions.append(edition)
                } else if edition.mediaKind == .comic {
                    comicEditions.append(edition)
                }
            }

            let knownKeys = Set(currentEditions.map(\.key))
            for (key, sidecarEdition) in detail.editions.sorted(by: { $0.key < $1.key })
                where !knownKeys.contains(key)
            {
                let isBook = sidecarEdition.isBook
                let resolvedLabel = sidecarEdition.label.isEmpty
                    ? (isBook ? "EPUB" : key)
                    : sidecarEdition.label
                let added = Edition(
                    id: TaiyakuClient.editionID(sourceID: volume.sourceID, slug: slug, key: key),
                    key: key,
                    label: resolvedLabel,
                    pageCount: sidecarEdition.totalPages,
                    isDefault: key == detail.hub,
                    mediaKind: isBook ? .epub : .comic,
                    downloadState: liveDownloadState(
                        sourceID: volume.sourceID,
                        volumeID: volume.id,
                        editionKey: key
                    ),
                    volumeID: volume.id,
                    remoteURL: client.downloadURL(work: slug, edition: key)
                )
                if isBook {
                    bookEditions.append(added)
                } else {
                    comicEditions.append(added)
                }
                editionsToPersist.append(added)
            }

            if !editionsToPersist.isEmpty {
                var volumesToPersist: [Volume] = []
                if comicEditions.isEmpty && !bookEditions.isEmpty {
                    var epubVolume = volume
                    epubVolume.mediaKind = .epub
                    epubVolume.editions = editionsToPersist
                    volumesToPersist = [epubVolume]
                }
                try? catalogStore.upsertCatalog(
                    sourceID: volume.sourceID,
                    series: [],
                    volumes: volumesToPersist,
                    editions: editionsToPersist,
                    pruneMissing: false,
                    volumeAuthorUpdate: .preserveExisting
                )
            }
        } else {
            comicEditions = currentEditions.filter { $0.mediaKind == .comic }
            bookEditions = currentEditions.filter { $0.mediaKind == .epub }
        }

        let isBookTarget: Bool
        if let explicitEditionKey, bookEditions.contains(where: { $0.key == explicitEditionKey }) {
            isBookTarget = true
        } else if let explicitEditionKey, comicEditions.contains(where: { $0.key == explicitEditionKey }) {
            isBookTarget = false
        } else if let preferredMediaKind,
                  (preferredMediaKind == .epub ? !bookEditions.isEmpty : !comicEditions.isEmpty)
        {
            isBookTarget = (preferredMediaKind == .epub)
        } else if volume.mediaKind == .epub && !bookEditions.isEmpty {
            isBookTarget = true
        } else if comicEditions.isEmpty && !bookEditions.isEmpty {
            isBookTarget = true
        } else if let progressEditionKey = volume.progress?.editionKey,
                  bookEditions.contains(where: { $0.key == progressEditionKey }),
                  !comicEditions.contains(where: { $0.key == progressEditionKey })
        {
            isBookTarget = true
        } else {
            isBookTarget = false
        }
        let targetEditions = isBookTarget ? bookEditions : comicEditions

        // Reconcile server positions against local ProgressStore. Without the detail
        // a slot is not a page, and this device's own position cannot be told from another's.
        let targetKeys = Set(targetEditions.map(\.key))
        let allPreparedEditions = comicEditions + bookEditions
        var adoptedProgress: [String: ReadingProgress] = [:]
        var conflictingProgress: [String: ReadingProgress] = [:]
        var pendingOffersByEdition: [String: PendingPositionOffer] = [:]
        var unmappedEditionKeys: Set<String> = []
        var waitingEditions: Set<String> = []

        if progressFetchError == nil {
            if remotePositions.contains(where: { $0.save == nil }) {
                oldServerSources.insert(source.id)
                checkedSaveSources.remove(source.id)
            } else if !remotePositions.isEmpty || remoteClearedID != nil {
                checkedSaveSources.insert(source.id)
                oldServerSources.remove(source.id)
            }
        }
        let usesCheckedSaves: Bool
        if progressFetchError == nil {
            usesCheckedSaves = remotePositions.isEmpty
                ? (remoteClearedID != nil || !oldServerSources.contains(source.id))
                : remotePositions.allSatisfy { $0.save != nil }
        } else {
            usesCheckedSaves = !oldServerSources.contains(source.id)
        }

        // Skip server position reconciliation while a local mark is still queued so a
        // failed mark flush cannot re-adopt a stale position or raise a bogus O916 offer.
        let hasPendingLibraryMark = (try? catalogStore.hasPendingLibraryMark(volumeID: volume.id)) == true
        // Capture before reconciliation updates CatalogStore.serverReadState so this open can tell
        // whether a finish arrived unseen from another device. Use includeEPUB: true so EPUB volumes
        // are not filtered out into a stale caller snapshot.
        let priorVolume = try? catalogStore.fetchVolume(id: volume.id, includeEPUB: true)
        // A volume finished here is known to be finished, though an answer from before that can be stored over the
        // read state. A finish that a sync took over from the server is news until it has been shown.
        let placeHere = priorVolume?.progress.flatMap {
            try? progressStore.fetchStoredProgress(volumeID: volume.id, editionKey: $0.editionKey)
        }
        let isFinishedHere = placeHere.map {
            $0.progress.isCompleted
                && !storedNeedsShownConfirmation(volumeID: volume.id, editionKey: $0.progress.editionKey, stored: $0)
        } ?? false
        let priorWasFinished = isFinishedHere
            || (priorVolume?.serverReadState ?? volume.serverReadState) == .finished

        if let detail, progressFetchError == nil, !hasPendingLibraryMark {
            if usesCheckedSaves {
                for position in remotePositions where detail.editions[position.edition] == nil {
                    unmappedEditionKeys.insert(position.edition)
                }

                let answerEntries = remotePositions.saveAnswerEntries
                let unsyncedForVolume = ((try? progressStore.fetchUnsyncedStoredProgress()) ?? [])
                    .filter { $0.progress.volumeID == volume.id }

                for stored in unsyncedForVolume {
                    let edKey = stored.progress.editionKey
                    waitingEditions.insert(edKey)
                    if stored.metadata.isPreUpgrade {
                        if let position = remotePositions.first(where: { $0.edition == edKey }),
                           let serverSave = position.save
                        {
                            let edition = allPreparedEditions.first(where: { $0.key == edKey })
                            switch reconcileServerPosition(
                                position,
                                detail: detail,
                                edition: edition,
                                volumeID: volume.id
                            ) {
                            case .unknown:
                                unmappedEditionKeys.insert(edKey)
                            case .samePlace:
                                try? progressStore.recordServerPositionKnown(
                                    volumeID: volume.id,
                                    sourceID: source.id,
                                    editionKey: edKey,
                                    saveID: serverSave,
                                    seqFloor: observationSeqFloor
                                )
                                waitingEditions.remove(edKey)
                            case .localIsNewer:
                                try? progressStore.recordServerPositionKnown(
                                    volumeID: volume.id,
                                    sourceID: source.id,
                                    editionKey: edKey,
                                    saveID: serverSave,
                                    seqFloor: observationSeqFloor
                                )
                                _ = upgradePreUpgradeRow(stored.progress)
                            case .serverIsNewer(let remote):
                                adoptedProgress[edKey] = remote
                                waitingEditions.remove(edKey)
                            case .conflict(let remote):
                                conflictingProgress[edKey] = remote
                                pendingOffersByEdition[edKey] = PendingPositionOffer(
                                    volumeID: volume.id,
                                    sourceID: source.id,
                                    refusedEditionKey: edKey,
                                    offeredPosition: remote,
                                    offeredSaveID: serverSave,
                                    answerPositions: answerEntries,
                                    seqFloor: observationSeqFloor,
                                    offeredClearedID: remoteClearedID
                                )
                            }
                        } else {
                            _ = upgradePreUpgradeRow(stored.progress)
                        }
                        continue
                    }

                    guard let saveID = stored.metadata.saveID else { continue }
                    let thisPos = remotePositions.first(where: { $0.edition == edKey })
                    // If our own save already landed on the server, settle it preserving exact bookLocator.
                    if let thisPos, thisPos.save == saveID {
                        confirmedSends[volume.id, default: 0] += 1
                        try? progressStore.recordOwnSaveConfirmed(
                            volumeID: volume.id,
                            sourceID: source.id,
                            editionKey: edKey,
                            saveID: saveID,
                            seq: stored.metadata.saveSeq
                        )
                        try? progressStore.clearPendingOffers(volumeID: volume.id, targetingEditionKey: edKey)
                        try? progressStore.markSynced(
                            volumeID: volume.id,
                            editionKey: edKey,
                            ifUpdatedAtAtMost: stored.progress.updatedAt
                        )
                        waitingEditions.remove(edKey)
                        continue
                    }
                    let clearUnknown = remoteClearedID != nil && remoteClearedID != stored.metadata.knewClear
                    // An offline finish that has not mayHaveArrived omits knew (Decision 4),
                    // so only an unknown clear refuses it before its first send.
                    if stored.progress.isCompleted && !stored.metadata.mayHaveArrived && !clearUnknown {
                        try? progressStore.clearPendingOffer(volumeID: volume.id, refusedEditionKey: edKey)
                        continue
                    }

                    let knew = stored.metadata.turnKnew ?? [:]
                    func knows(_ edition: String, _ id: String) -> Bool {
                        id == saveID || (knew[edition]?.contains(id) ?? false)
                    }
                    let thisUnknown = thisPos.flatMap(\.save).map { !knows(edKey, $0) } ?? false
                    let newestUnknownOther = remotePositions.first.map { newest in
                        newest.edition != edKey
                            && (newest.save.map { !knows(newest.edition, $0) } ?? false)
                    } ?? false
                    let clearedThis = thisPos == nil && !(knew[edKey]?.isEmpty ?? true)
                    let clearedAll = remotePositions.isEmpty && knew.values.contains { !$0.isEmpty }

                    if clearUnknown || thisUnknown || newestUnknownOther || clearedThis || clearedAll {
                        let context = (try? progressStore.fetchRefusalContext(
                            volumeID: volume.id,
                            saveSeq: stored.metadata.saveSeq,
                            excludingSaveID: saveID,
                            editionKey: stored.progress.isCompleted ? edKey : nil
                        )) ?? (laterOwn: [], unconfirmedOwn: [:], isNewest: true)
                        let isVolumeSuperseded: Bool
                        if stored.progress.isCompleted {
                            let volumeContext = (try? progressStore.fetchRefusalContext(
                                volumeID: volume.id,
                                saveSeq: stored.metadata.saveSeq,
                                excludingSaveID: saveID
                            )) ?? (laterOwn: [], unconfirmedOwn: [:], isNewest: true)
                            isVolumeSuperseded = !volumeContext.isNewest
                        } else {
                            isVolumeSuperseded = !context.isNewest
                        }
                        let refusalPositions: [PositionSaveRefusalPosition] = remotePositions.compactMap { pos in
                            pos.save.map {
                                PositionSaveRefusalPosition(
                                    edition: pos.edition,
                                    save: $0,
                                    finished: pos.end != nil,
                                    onScreen: false
                                )
                            }
                        }
                        var effectiveKnew = mergingOwnSaves(
                            into: knew,
                            matching: remotePositions,
                            volumeID: volume.id,
                            seqAtMost: stored.metadata.saveSeq,
                            excludingSaveID: saveID,
                            unboundedExceptEdition: stored.progress.isCompleted ? edKey : nil
                        )
                        if isVolumeSuperseded {
                            effectiveKnew = mergingConfirmedKnownSaves(
                                into: effectiveKnew,
                                matching: remotePositions,
                                volumeID: volume.id
                            )
                        }
                        let edMediaKind = editionMediaKind(
                            for: edKey,
                            detail: detail,
                            fallbackEditions: allPreparedEditions
                        )
                        let isOpenLiveTurn = activeReaderSession(
                            for: volume.id,
                            editionKey: edKey,
                            mediaKind: edMediaKind
                        )?.hasMoved == true
                        let action = PositionSaveCheck.classifyRefusal(PositionSaveRefusalCase(
                            answer: refusalPositions,
                            cleared: remoteClearedID,
                            save: PositionSaveRefusalSave(
                                edition: edKey,
                                id: saveID,
                                knew: effectiveKnew,
                                knewClear: stored.metadata.knewClear
                            ),
                            laterOwn: context.laterOwn,
                            unconfirmedOwn: context.unconfirmedOwn,
                            openReader: isOpenLiveTurn,
                            isNewest: context.isNewest
                        ))
                        switch action {
                        case .ignore:
                            try? progressStore.markSynced(
                                volumeID: volume.id,
                                editionKey: edKey,
                                ifUpdatedAtAtMost: stored.progress.updatedAt
                            )
                            try? progressStore.clearPendingOffer(volumeID: volume.id, refusedEditionKey: edKey)
                            waitingEditions.remove(edKey)
                        case .offer(let offeredEdition, let offeredSave):
                            if let offeredDTO = remotePositions.first(where: { $0.edition == offeredEdition }),
                               let remote = mappedReadingProgress(
                                   from: offeredDTO,
                                   detail: detail,
                                   editions: allPreparedEditions,
                                   volumeID: volume.id
                               )
                            {
                                conflictingProgress[edKey] = remote
                                pendingOffersByEdition[edKey] = PendingPositionOffer(
                                    volumeID: volume.id,
                                    sourceID: source.id,
                                    refusedEditionKey: edKey,
                                    offeredPosition: remote,
                                    offeredSaveID: offeredSave,
                                    answerPositions: answerEntries,
                                    seqFloor: observationSeqFloor,
                                    offeredClearedID: remoteClearedID
                                )
                            }
                        case .drop:
                            try? progressStore.clearPendingOffer(volumeID: volume.id, refusedEditionKey: edKey)
                            if context.isNewest {
                                let goneEditions = remotePositions.isEmpty ? Array(knew.keys) : [edKey]
                                if !goneEditions.isEmpty {
                                    try? progressStore.dropKnownEditions(
                                        volumeID: volume.id,
                                        editions: goneEditions,
                                        seqFloor: stored.metadata.saveSeq
                                    )
                                }
                                _ = try? progressStore.deleteProgress(
                                    volumeID: volume.id,
                                    editionKey: edKey,
                                    ifSaveID: saveID
                                )
                            } else {
                                try? progressStore.markSynced(
                                    volumeID: volume.id,
                                    editionKey: edKey,
                                    ifUpdatedAtAtMost: stored.progress.updatedAt
                                )
                            }
                            waitingEditions.remove(edKey)
                        case .resend(let dropEditions):
                            if !dropEditions.isEmpty {
                                try? progressStore.dropKnownEditions(
                                    volumeID: volume.id,
                                    editions: dropEditions,
                                    seqFloor: stored.metadata.saveSeq
                                )
                            }
                            let newKnew = (try? progressStore.buildTurnKnew(volumeID: volume.id)) ?? [:]
                            let newSaveID = PositionSaveID.generate()
                            let newSeq = isVolumeSuperseded
                                ? stored.metadata.saveSeq
                                : ((try? progressStore.nextSaveSequence(volumeID: volume.id)) ?? (stored.metadata.saveSeq + 1))
                            var resolvedClear: String?
                            if let remoteClearedID {
                                try? progressStore.recordServerClearKnown(
                                    volumeID: volume.id,
                                    sourceID: source.id,
                                    clearID: remoteClearedID,
                                    seqFloor: observationSeqFloor
                                )
                                resolvedClear = (try? progressStore.fetchKnownClear(volumeID: volume.id)) ?? remoteClearedID
                            }
                            _ = try? progressStore.updatePendingTurnMetadata(
                                volumeID: volume.id,
                                editionKey: edKey,
                                expectedSaveID: saveID,
                                newSaveID: newSaveID,
                                newKnew: newKnew,
                                newKnewClear: resolvedClear,
                                newSeq: newSeq,
                                mayHaveArrived: stored.progress.isCompleted && stored.metadata.mayHaveArrived
                            )
                            try? progressStore.clearPendingOffer(volumeID: volume.id, refusedEditionKey: edKey)
                        case .acceptOnScreen:
                            break
                        }
                    } else {
                        try? progressStore.clearPendingOffer(volumeID: volume.id, refusedEditionKey: edKey)
                    }
                }

                if let remoteClearedID {
                    try? progressStore.recordServerClearKnown(
                        volumeID: volume.id,
                        sourceID: source.id,
                        clearID: remoteClearedID,
                        seqFloor: observationSeqFloor
                    )
                }

                let activeEditionSaves = Dictionary(
                    remotePositions.compactMap { pos in pos.save.map { (pos.edition, $0) } },
                    uniquingKeysWith: { first, _ in first }
                )
                try? progressStore.pruneStalePendingOffers(
                    volumeID: volume.id,
                    activeEditionSaves: activeEditionSaves,
                    unmappedEditions: unmappedEditionKeys
                )

                // Adopt remote positions for editions without waiting turns without marking them known until shown.
                for position in remotePositions {
                    guard detail.editions[position.edition] != nil else { continue }
                    guard !waitingEditions.contains(position.edition) else { continue }
                    if explicitEditionKey != position.edition,
                       pendingOffersByEdition.values.contains(where: {
                           $0.offeredPosition.editionKey == position.edition
                               && $0.offeredPosition.editionKey != $0.refusedEditionKey
                               && (targetKeys.isEmpty || targetKeys.contains($0.refusedEditionKey))
                       })
                    {
                        continue
                    }
                    guard let remote = mappedReadingProgress(
                        from: position,
                        detail: detail,
                        editions: allPreparedEditions,
                        volumeID: volume.id
                    ) else { continue }
                    let editionSyncKey = syncKey(volume.id, position.edition)
                    let localStored = try? progressStore.fetchStoredProgress(
                        volumeID: volume.id,
                        editionKey: position.edition
                    )
                    if let localStored,
                       localStored.metadata.saveID == position.save
                           || names(position, samePlaceAs: localStored.progress, detail: detail)
                    {
                        if !localStored.needsSync {
                            let stillUnshown: Bool
                            if unshownPositions.contains(editionSyncKey) {
                                stillUnshown = true
                            } else if localStored.metadata.turnKnew == nil,
                                      localStored.metadata.saveSeq == 0,
                                      let serverSave = position.save
                            {
                                stillUnshown = !((try? progressStore.isSaveConfirmedKnown(
                                    volumeID: volume.id,
                                    editionKey: position.edition,
                                    saveID: serverSave
                                )) ?? true)
                            } else {
                                stillUnshown = false
                            }
                            if stillUnshown {
                                adoptedProgress[position.edition] = remote
                            }
                        }
                        continue
                    }
                    // Preserve a synced local turn that already moved past a known or earlier own server write.
                    if let localStored,
                       !localStored.needsSync,
                       localStored.metadata.saveSeq > 0,
                       let serverSave = position.save,
                       persistedPendingOffer(for: volume.id, editionKey: position.edition)?.offeredSaveID != serverSave,
                       (try? progressStore.isSaveKnownAtOrBeforeOwnSequence(
                           volumeID: volume.id,
                           editionKey: position.edition,
                           saveID: serverSave,
                           maxOwnSeq: localStored.metadata.saveSeq
                       )) == true
                    {
                        continue
                    }
                    unshownPositions.insert(editionSyncKey)
                    try? progressStore.saveProgress(
                        remote,
                        needsSync: false,
                        metadata: PendingProgressSaveMetadata(saveID: position.save)
                    )
                    adoptedProgress[position.edition] = remote
                }
            } else {
                for position in remotePositions {
                    if !targetKeys.isEmpty && !targetKeys.contains(position.edition) {
                        continue
                    }
                    if targetKeys.isEmpty && detail.editions[position.edition]?.isBook == true {
                        continue
                    }
                    switch reconcileServerPosition(
                        position,
                        detail: detail,
                        edition: targetEditions.first(where: { $0.key == position.edition }),
                        volumeID: volume.id
                    ) {
                    case .unknown:
                        unmappedEditionKeys.insert(position.edition)
                    case .localIsNewer, .samePlace:
                        break
                    case .serverIsNewer(let remote):
                        adoptedProgress[position.edition] = remote
                    case .conflict(let remote):
                        conflictingProgress[position.edition] = remote
                    }
                }
            }

            if remotePositions.isEmpty {
                let delta = (try? progressStore.reconcileServerReadStates([(volume.id, .unread)]))
                    ?? ProgressStore.ReconciledProgressDelta()
                removeUnshownPositions(for: delta.deletedEditions)
                try? catalogStore.setServerReadState(.unread, forVolumeID: volume.id)
                recalculateUnreadCount(forSeriesID: volume.seriesID)
            } else {
                let prunedEditions = (try? progressStore.pruneSyncedEditions(
                    volumeID: volume.id,
                    inSidecarEditions: Set(detail.editions.keys),
                    absentFromRemoteEditions: Set(remotePositions.map(\.edition))
                )) ?? []
                removeUnshownPositions(for: prunedEditions.map { (volumeID: volume.id, editionKey: $0) })
                let newestFinished: Bool
                if let newest = remotePositions.first {
                    let localMatchesNewestCompleted: Bool
                    if newest.end == nil,
                       let localStored = try? progressStore.fetchStoredProgress(
                           volumeID: volume.id,
                           editionKey: newest.edition
                       ),
                       localStored.progress.isCompleted
                    {
                        let sameSave = newest.save != nil && localStored.metadata.saveID == newest.save
                        let samePlace = names(newest, samePlaceAs: localStored.progress, detail: detail)
                        let sameSlotOnOldServer = !usesCheckedSaves
                            && !localStored.needsSync
                            && (localStored.progress.bookLocator?.blockIndex.map { max(0, $0) }
                                ?? detail.progressPayload(
                                    editionKey: localStored.progress.editionKey,
                                    pageIndex: localStored.progress.pageIndex,
                                    isCompleted: localStored.progress.isCompleted,
                                    bookProgress: localStored.progress.bookLocator?.bookProgress
                                )?.slot) == newest.slot
                        localMatchesNewestCompleted = sameSave || samePlace || sameSlotOnOldServer
                    } else {
                        localMatchesNewestCompleted = false
                    }
                    newestFinished = newest.end != nil
                        || adoptedProgress[newest.edition]?.isCompleted == true
                        || localMatchesNewestCompleted
                } else {
                    newestFinished = false
                }
                try? catalogStore.setServerReadState(
                    newestFinished ? .finished : .inProgress,
                    forVolumeID: volume.id
                )
                recalculateUnreadCount(forSeriesID: volume.seriesID)
            }
            if let priorVolume {
                try? catalogStore.overtakeServerContinue(byNewsOf: priorVolume)
            }
        }

        let merged = (try? progressStore.fetchProgress(volumeID: volume.id)) ?? []
        let validMerged = merged.filter { targetKeys.isEmpty || targetKeys.contains($0.editionKey) }
        let resolvedEditionKey: String?
        if let explicitEditionKey, targetKeys.isEmpty || targetKeys.contains(explicitEditionKey) {
            resolvedEditionKey = explicitEditionKey
        } else if let offerEditionKey = validMerged.first(where: { pendingOffersByEdition[$0.editionKey] != nil })?.editionKey {
            resolvedEditionKey = offerEditionKey
        } else if let waitingEditionKey = validMerged.first(where: { waitingEditions.contains($0.editionKey) })?.editionKey {
            resolvedEditionKey = waitingEditionKey
        } else {
            resolvedEditionKey = validMerged.first?.editionKey
                ?? targetEditions.first(where: \.isDefault)?.key
                ?? targetEditions.first?.key
        }

        let resolvedPageIndex: Int
        if let explicitPage {
            resolvedPageIndex = max(0, explicitPage)
        } else if let resolvedEditionKey,
                  let saved = validMerged.first(where: { $0.editionKey == resolvedEditionKey })
        {
            resolvedPageIndex = saved.isCompleted ? 0 : max(0, saved.pageIndex)
        } else {
            resolvedPageIndex = 0
        }

        let resolvedEdition = targetEditions.first(where: { $0.key == resolvedEditionKey })
        let resolvedIsBook = (resolvedEdition?.mediaKind ?? (isBookTarget ? .epub : volume.mediaKind)) == .epub
        let resolvedBookLocator: BookLocator?
        if resolvedIsBook {
            let savedForEdition = resolvedEditionKey.flatMap { key in
                validMerged.first(where: { $0.editionKey == key })
            }
            let editionTotal = resolvedEdition?.pageCount ?? 0
            let knownTotal = editionTotal > 0 ? editionTotal : (savedForEdition?.totalPages ?? 0)
            if let explicitPage {
                let clampedPage = max(0, explicitPage)
                resolvedBookLocator = clampedPage > 0
                    ? Self.proportionalBookLocator(pageIndex: clampedPage, totalPages: knownTotal)
                    : nil
            } else if let saved = savedForEdition {
                resolvedBookLocator = Self.resolvedBookLocator(
                    from: saved,
                    fallbackTotalPages: knownTotal
                )
            } else {
                resolvedBookLocator = nil
            }
        } else {
            resolvedBookLocator = nil
        }

        let adoptedFinishPosition: ReadingProgress?
        let adoptedFinishOffer: PendingPositionOffer?
        if !priorWasFinished,
           !hasPendingLibraryMark,
           let newest = remotePositions.first,
           let finish = adoptedProgress[newest.edition],
           finish.isCompleted,
           let resolvedKey = resolvedEditionKey ?? Optional(newest.edition),
           pendingOffersByEdition[resolvedKey] == nil
        {
            adoptedFinishPosition = finish
            if usesCheckedSaves, let saveID = newest.save {
                let answerEntries = remotePositions.saveAnswerEntries
                // Keep adopted-finish offers in memory only: there is no waiting local turn to guard.
                adoptedFinishOffer = PendingPositionOffer(
                    volumeID: volume.id,
                    sourceID: source.id,
                    refusedEditionKey: resolvedKey,
                    offeredPosition: finish,
                    offeredSaveID: saveID,
                    answerPositions: answerEntries,
                    seqFloor: observationSeqFloor,
                    offeredClearedID: remoteClearedID
                )
            } else {
                adoptedFinishOffer = nil
            }
        } else {
            adoptedFinishPosition = nil
            adoptedFinishOffer = nil
        }

        return TaiyakuReaderPreparation(
            detail: detail,
            comicEditions: comicEditions,
            bookEditions: bookEditions,
            isBookTarget: isBookTarget,
            resolvedEditionKey: resolvedEditionKey,
            resolvedPageIndex: resolvedPageIndex,
            resolvedBookLocator: resolvedBookLocator,
            adoptedProgress: adoptedProgress,
            conflictingProgress: conflictingProgress,
            didReadServerPositions: detail != nil && progressFetchError == nil && !hasPendingLibraryMark,
            unmappedEditionKeys: unmappedEditionKeys,
            remotePositions: hasPendingLibraryMark ? [] : remotePositions,
            remoteClearedID: hasPendingLibraryMark ? nil : remoteClearedID,
            usesCheckedSaves: usesCheckedSaves,
            pendingOffersByEdition: pendingOffersByEdition,
            observationSeqFloor: observationSeqFloor,
            priorWasFinished: priorWasFinished,
            adoptedFinishPosition: adoptedFinishPosition,
            adoptedFinishOffer: adoptedFinishOffer
        )
    }

    // MARK: - Regroup Breakpoints & Cache

    public func regroupBreakpoints(forVolumeID volumeID: String) -> [String: Set<Int>] {
        (try? readerLayoutStore.fetchAllBreakpoints(volumeID: volumeID)) ?? [:]
    }

    public func regroupBreakpoints(forVolumeID volumeID: String, editionKey: String) -> Set<Int>? {
        try? readerLayoutStore.fetchBreakpoints(volumeID: volumeID, editionKey: editionKey)
    }

    public func saveRegroupBreakpoints(_ breakpoints: Set<Int>, volumeID: String, editionKey: String) {
        do {
            try readerLayoutStore.saveBreakpoints(
                breakpoints,
                volumeID: volumeID,
                editionKey: editionKey
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func clearRegroupBreakpoints(volumeID: String, editionKey: String) {
        do {
            try readerLayoutStore.clearBreakpoints(volumeID: volumeID, editionKey: editionKey)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func landscapePages(forVolumeID volumeID: String) -> [String: Set<Int>] {
        (try? readerLayoutStore.fetchAllLandscapePages(volumeID: volumeID)) ?? [:]
    }

    public func landscapePages(forVolumeID volumeID: String, editionKey: String) -> Set<Int>? {
        try? readerLayoutStore.fetchLandscapePages(volumeID: volumeID, editionKey: editionKey)
    }

    public func saveLandscapePages(_ pages: Set<Int>, volumeID: String, editionKey: String) {
        do {
            try readerLayoutStore.saveLandscapePages(
                pages,
                volumeID: volumeID,
                editionKey: editionKey
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func clearLandscapePages(volumeID: String, editionKey: String) {
        do {
            try readerLayoutStore.clearLandscapePages(volumeID: volumeID, editionKey: editionKey)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func companionEditionKey(forVolumeID volumeID: String) -> String? {
        try? readerLayoutStore.fetchCompanionEditionKey(volumeID: volumeID)
    }

    public func saveCompanionEditionKey(_ editionKey: String, volumeID: String, sourceID: String) {
        do {
            try readerLayoutStore.saveCompanionEditionKey(
                editionKey,
                volumeID: volumeID,
                sourceID: sourceID
            )
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    public func clearCompanionEditionKey(volumeID: String) {
        do {
            try readerLayoutStore.clearCompanionEditionKey(volumeID: volumeID)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Cache & Preferences

    public func clearImageCache() {
        coverCache.clear()
        clearEPUBCache()
        try? bookCacheStore.clearStreamedCache()
        bookProgressRevisions.removeAll()
        bumpCoverRefreshToken()
    }

    public func clearEPUBCache() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: epubCacheDirectory,
            includingPropertiesForKeys: [.isDirectoryKey]
        ) else {
            return
        }
        for url in entries {
            let isDir = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
            if isDir {
                if let children = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                    for child in children {
                        let ext = child.pathExtension.lowercased()
                        if ext == "epub" || ext == "meta" {
                            try? fm.removeItem(at: child)
                        }
                    }
                }
                if let remaining = try? fm.contentsOfDirectory(atPath: url.path), remaining.isEmpty {
                    try? fm.removeItem(at: url)
                }
            } else {
                let ext = url.pathExtension.lowercased()
                if ext == "epub" || ext == "meta" {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    private func persistPreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            userDefaults.set(data, forKey: Self.preferencesDefaultsKey)
        }
    }

    private static func loadPreferences(from defaults: UserDefaults) -> ReaderPreferences {
        guard let data = defaults.data(forKey: preferencesDefaultsKey),
              let decoded = try? JSONDecoder().decode(ReaderPreferences.self, from: data)
        else {
            return .default
        }
        return decoded
    }
}

final class InFlightEPUBCacheDownload: @unchecked Sendable {
    private let lock = NSLock()
    private let task: Task<URL, Error>
    let sourceID: String
    /// The place of the caller that starts the download. It is taken from the start, because the download
    /// can end before that caller gets to wait, and its file or its error is still that caller's.
    let starterID = UUID()
    private var waiters: [UUID: CheckedContinuation<URL, Error>] = [:]
    private var cancelledIDs: Set<UUID> = []
    private var pendingRegistrations: Int = 1
    private var result: Result<URL, Error>?
    private var isAbandoned = false
    private var onComplete: (@MainActor @Sendable (InFlightEPUBCacheDownload) -> Void)?

    init(
        sourceID: String = "",
        onComplete: @escaping @MainActor @Sendable (InFlightEPUBCacheDownload) -> Void,
        operation: @escaping @Sendable () async throws -> URL
    ) {
        self.sourceID = sourceID
        self.onComplete = onComplete
        self.task = Task<URL, Error> {
            try await operation()
        }
        let runningTask = self.task
        Task { [weak self] in
            let outcome: Result<URL, Error>
            do {
                outcome = .success(try await runningTask.value)
            } catch {
                outcome = .failure(error)
            }
            self?.finish(with: outcome)
        }
    }

    func cancel() {
        let (activeWaiters, completionCallback) = lock.withLock {
            () -> ([CheckedContinuation<URL, Error>], (@MainActor @Sendable (InFlightEPUBCacheDownload) -> Void)?) in
            guard result == nil else { return ([], nil) }
            isAbandoned = true
            result = .failure(CancellationError())
            let list = Array(waiters.values)
            waiters.removeAll()
            let callback = onComplete
            onComplete = nil
            return (list, callback)
        }
        task.cancel()
        for continuation in activeWaiters {
            continuation.resume(throwing: CancellationError())
        }
        if let completionCallback {
            Task { @MainActor in
                completionCallback(self)
            }
        }
    }

    var activeWaiterCount: Int {
        lock.withLock {
            waiters.count + pendingRegistrations
        }
    }

    func reserveWaiter() -> UUID? {
        lock.withLock {
            guard result == nil, !isAbandoned else { return nil }
            let id = UUID()
            pendingRegistrations += 1
            return id
        }
    }

    func awaitResult(waiterID: UUID) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var immediate: Result<URL, Error>?
                lock.withLock {
                    if let result {
                        if cancelledIDs.remove(waiterID) == nil {
                            pendingRegistrations = max(0, pendingRegistrations - 1)
                        }
                        immediate = result
                    } else if cancelledIDs.remove(waiterID) != nil {
                        immediate = .failure(CancellationError())
                    } else {
                        pendingRegistrations = max(0, pendingRegistrations - 1)
                        waiters[waiterID] = continuation
                    }
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let (contToCancel, shouldCancelTask, completionCallback): (
                CheckedContinuation<URL, Error>?,
                Bool,
                (@MainActor @Sendable (InFlightEPUBCacheDownload) -> Void)?
            ) = lock.withLock {
                guard result == nil else {
                    return (nil, false, nil)
                }
                let removedCont = waiters.removeValue(forKey: waiterID)
                if removedCont == nil {
                    if cancelledIDs.insert(waiterID).inserted {
                        pendingRegistrations = max(0, pendingRegistrations - 1)
                    }
                }
                let noWaitersRemain = waiters.isEmpty && pendingRegistrations == 0
                if noWaitersRemain && !isAbandoned {
                    isAbandoned = true
                    let callback = onComplete
                    onComplete = nil
                    return (removedCont, true, callback)
                }
                return (removedCont, false, nil)
            }

            contToCancel?.resume(throwing: CancellationError())
            if shouldCancelTask {
                task.cancel()
                if let completionCallback {
                    Task { @MainActor in
                        completionCallback(self)
                    }
                }
            }
        }
    }

    private func finish(with outcome: Result<URL, Error>) {
        let (activeWaiters, completionCallback) = lock.withLock {
            () -> ([CheckedContinuation<URL, Error>], (@MainActor @Sendable (InFlightEPUBCacheDownload) -> Void)?) in
            guard result == nil else { return ([], nil) }
            result = outcome
            let list = Array(waiters.values)
            waiters.removeAll()
            let callback = onComplete
            onComplete = nil
            return (list, callback)
        }
        for continuation in activeWaiters {
            continuation.resume(with: outcome)
        }
        if let completionCallback {
            Task { @MainActor in
                completionCallback(self)
            }
        }
    }
}

extension Collection where Element == TaiyakuPositionDTO {
    /// Extracts compact `(edition, saveID)` entries for positions carrying a server save id.
    var saveAnswerEntries: [PositionSaveAnswerEntry] {
        compactMap { pos in
            pos.save.map { PositionSaveAnswerEntry(edition: pos.edition, saveID: $0) }
        }
    }
}

/// Target reader navigation chosen when accepting a server position offer (including cross-edition
/// and cross-media-kind finishes).
enum ReconciledOfferDestination: Equatable, Sendable {
    case sameModeTarget(ReconciledReaderTarget)
    case switchBookEdition(Edition, target: ReconciledReaderTarget)
    case switchToBookMode(Edition, target: ReconciledReaderTarget)
    case switchToComicMode(Edition, target: ReconciledReaderTarget)
    case fallbackCurrentEditionEnd(editionKey: String, isBook: Bool)
    case offlineEditionUnavailable(Edition)

    static func resolve(
        accepted: ReadingProgress,
        currentEditionKey: String?,
        isBookSession: Bool,
        hydratedEditions: [Edition],
        allVolumeEditions: [Edition],
        bookDocument: TaiyakuBookDocument? = nil,
        isOffline: Bool = false
    ) -> ReconciledOfferDestination {
        let landAtEnd = accepted.isCompleted
        if let currentEditionKey, currentEditionKey == accepted.editionKey {
            let bookProgress: Double? = isBookSession
                ? (landAtEnd ? 1.0 : accepted.bookLocator?.bookProgress)
                : nil
            let blockIndex: Int?
            if isBookSession, let bookDocument, let edition = bookDocument.editions[accepted.editionKey] {
                blockIndex = landAtEnd ? max(0, edition.blocks.count - 1) : accepted.bookLocator?.blockIndex
            } else {
                blockIndex = isBookSession ? accepted.bookLocator?.blockIndex : nil
            }
            return .sameModeTarget(ReconciledReaderTarget(
                editionKey: accepted.editionKey,
                pageIndex: accepted.pageIndex,
                landAtEnd: landAtEnd,
                bookProgress: bookProgress,
                blockIndex: blockIndex
            ))
        }

        if isBookSession,
           !landAtEnd,
           let currentEditionKey,
           let bookDocument,
           bookDocument.hub != nil,
           bookDocument.editions[accepted.editionKey] != nil,
           let targetBookEdition = bookDocument.editions[currentEditionKey]
        {
            let sourceBlock = accepted.bookLocator?.blockIndex ?? accepted.pageIndex
            let mappedBlock = TaiyakuBookEngine.counterpart(
                in: bookDocument,
                from: accepted.editionKey,
                to: currentEditionKey,
                blockIndex: sourceBlock
            )
            let clampedBlock = targetBookEdition.blocks.isEmpty
                ? max(0, mappedBlock)
                : min(max(0, mappedBlock), targetBookEdition.blocks.count - 1)
            let starts = TaiyakuBookEngine.characterStarts(of: targetBookEdition.blocks)
            let mappedProgress = TaiyakuBookEngine.bookProgress(starts: starts, blockIndex: clampedBlock)
            return .sameModeTarget(ReconciledReaderTarget(
                editionKey: currentEditionKey,
                pageIndex: clampedBlock,
                landAtEnd: false,
                bookProgress: mappedProgress,
                blockIndex: clampedBlock
            ))
        }

        let matchedEdition = hydratedEditions.first(where: { $0.key == accepted.editionKey })
            ?? allVolumeEditions.first(where: { $0.key == accepted.editionKey })
        guard let targetEdition = matchedEdition else {
            let fallbackKey = currentEditionKey ?? hydratedEditions.first?.key ?? accepted.editionKey
            return .fallbackCurrentEditionEnd(editionKey: fallbackKey, isBook: isBookSession)
        }

        switch targetEdition.mediaKind {
        case .epub:
            if isBookSession && isOffline && !targetEdition.downloadState.isCompleted {
                if landAtEnd {
                    let fallbackKey = currentEditionKey ?? hydratedEditions.first?.key ?? accepted.editionKey
                    return .fallbackCurrentEditionEnd(editionKey: fallbackKey, isBook: true)
                }
                return .offlineEditionUnavailable(targetEdition)
            }
            let bookProgress = landAtEnd ? 1.0 : (accepted.bookLocator?.bookProgress ?? 0.0)
            let blockIndex: Int?
            if let bookDocument, let targetBookEdition = bookDocument.editions[targetEdition.key] {
                blockIndex = landAtEnd ? max(0, targetBookEdition.blocks.count - 1) : accepted.bookLocator?.blockIndex
            } else {
                blockIndex = accepted.bookLocator?.blockIndex
            }
            let target = ReconciledReaderTarget(
                editionKey: targetEdition.key,
                pageIndex: accepted.pageIndex,
                landAtEnd: landAtEnd,
                bookProgress: bookProgress,
                blockIndex: blockIndex
            )
            return isBookSession
                ? .switchBookEdition(targetEdition, target: target)
                : .switchToBookMode(targetEdition, target: target)

        case .comic:
            let resolvedPage = landAtEnd && targetEdition.pageCount > 0
                ? max(0, targetEdition.pageCount - 1)
                : accepted.pageIndex
            let target = ReconciledReaderTarget(
                editionKey: targetEdition.key,
                pageIndex: resolvedPage,
                landAtEnd: landAtEnd,
                bookProgress: nil
            )
            return isBookSession
                ? .switchToComicMode(targetEdition, target: target)
                : .sameModeTarget(target)
        }
    }

    /// Resolves the non-empty target edition label for a cross-edition non-finish offer banner.
    /// Falls back to `position.editionKey` when edition and sidecar labels are blank.
    static func offerEditionLabel(
        for position: ReadingProgress,
        currentEditionKey: String?,
        editions: [Edition],
        workDetail: TaiyakuWorkDetail?
    ) -> String? {
        guard !position.isCompleted,
              let currentEditionKey,
              position.editionKey != currentEditionKey
        else {
            return nil
        }
        if let label = editions
            .compactMap({ $0.key == position.editionKey ? $0.label.trimmingCharacters(in: .whitespacesAndNewlines) : nil })
            .first(where: { !$0.isEmpty })
        {
            return label
        }
        if let sidecarLabel = workDetail?.editions[position.editionKey]?.label.trimmingCharacters(in: .whitespacesAndNewlines),
           !sidecarLabel.isEmpty
        {
            return sidecarLabel
        }
        return position.editionKey
    }
}

#if canImport(UIKit)
/// Adaptive root navigation shell: `NavigationSplitView` on regular width (iPad / large screens)
/// and native 4-tab `TabView` on compact width (iPhone) across iOS 17, 18, and 26+.
@MainActor
public struct RootNavigationView: View {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var environment: AppEnvironment
    @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
    @State private var libraryNavigationPath = NavigationPath()

    private var usesPadLayout: Bool {
        TaiyakuChromeMetrics.usesPadLayout(
            isRegularWidth: horizontalSizeClass == .regular,
            isRegularHeight: verticalSizeClass == .regular
        )
    }

    public init(
        environment: AppEnvironment,
        initialColumnVisibility: NavigationSplitViewVisibility = .automatic
    ) {
        _environment = State(initialValue: environment)
        _columnVisibility = State(initialValue: initialColumnVisibility)
    }

    public var body: some View {
        Group {
            if usesPadLayout {
                splitViewShell
            } else {
                tabViewShell
            }
        }
        .environment(environment)
        .tint(TaiyakuTheme.accent)
        .fullScreenCover(
            item: $environment.activeReaderSession,
            onDismiss: {
                environment.didDismissReaderSession()
            }
        ) { session in
            ReaderSessionHostView(initialSession: session)
                .environment(environment)
        }
        .onChange(of: environment.activeReaderSession != nil, initial: true) { _, isPresented in
            if isPresented {
                environment.didPresentReaderSession()
            }
        }
        .sheet(
            item: $environment.pendingConnectRequest,
            onDismiss: {
                environment.didDismissConnectSheet()
            }
        ) { request in
            SourceEditorSheet(
                kind: .taiyaku,
                existingSource: request.existingSource,
                initialDraft: request.draft,
                incomingConnectPayload: request.payload,
                persistsDraft: false
            )
            .id(request.id)
            .environment(environment)
        }
        .onChange(of: environment.pendingConnectRequest != nil, initial: true) { _, isPresented in
            if isPresented {
                environment.didPresentConnectSheet()
            }
        }
        .readingLockScreen(of: environment)
        .alert(
            environment.rootAlertTitle,
            isPresented: Binding(
                get: { environment.canPresentRootAlert },
                set: { isPresented in
                    if !isPresented, environment.canPresentRootAlert {
                        environment.lastErrorMessage = nil
                    }
                }
            )
        ) {
            Button("OK", role: .cancel) {
                environment.lastErrorMessage = nil
            }
        } message: {
            Text(environment.lastErrorMessage ?? "")
        }
        .task {
            environment.reloadFromStore()
        }
    }

    private var tabViewShell: some View {
        TabView(selection: $environment.selectedTab) {
            LibraryTabStack()
                .tabItem {
                    Label(AppTab.library.title, systemImage: AppTab.library.systemImage)
                }
                .tag(AppTab.library)

            NavigationStack {
                DownloadsView()
            }
            .tabItem {
                Label(AppTab.downloads.title, systemImage: AppTab.downloads.systemImage)
            }
            .badge(environment.activeDownloadCount)
            .tag(AppTab.downloads)

            NavigationStack {
                SourcesView()
            }
            .tabItem {
                Label(AppTab.sources.title, systemImage: AppTab.sources.systemImage)
            }
            .tag(AppTab.sources)

            NavigationStack {
                SettingsView()
            }
            .tabItem {
                Label(AppTab.settings.title, systemImage: AppTab.settings.systemImage)
            }
            .tag(AppTab.settings)
        }
    }

    private var sidebarSelectionBinding: Binding<SidebarDestination?> {
        Binding(
            get: { environment.selectedSidebarRow },
            set: { next in
                if let next {
                    environment.selectedDestination = next
                }
            }
        )
    }

    private var splitViewShell: some View {
        let layout = environment.sidebarLayout

        return NavigationSplitView(columnVisibility: $columnVisibility) {
            List(selection: sidebarSelectionBinding) {
                if layout.mergesSingleTaiyakuSectionIntoRoot {
                    Section(BrowseLabelFormatter.sidebarHeading) {
                        allLibrariesRow
                        TaiyakuLibraryRows(entries: layout.taiyakuSections[0].entries)
                    }
                } else if environment.sources.isEmpty {
                    Section(BrowseLabelFormatter.sidebarHeading) {
                        allLibrariesRow
                    }
                } else {
                    Section(BrowseLabelFormatter.sidebarHeading) {
                        allLibrariesRow
                    }

                    ForEach(layout.taiyakuSections) { entry in
                        SidebarSourceSection(source: entry.source) {
                            TaiyakuLibraryRows(entries: entry.entries)
                        }
                    }

                    ForEach(layout.opdsSections) { entry in
                        SidebarSourceSection(source: entry.source) {
                            ForEach(entry.libraries) { library in
                                opdsLibraryRow(
                                    sourceID: entry.source.id,
                                    library: library
                                )
                            }
                        }
                    }

                    if !layout.otherSources.isEmpty {
                        Section("Other Sources") {
                            ForEach(layout.otherSources) { source in
                                otherSourceRow(source)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Taiyaku")
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(
                min: TaiyakuChromeMetrics.sidebarMinWidth,
                ideal: TaiyakuChromeMetrics.sidebarIdealWidth,
                max: TaiyakuChromeMetrics.sidebarMaxWidth
            )
            .safeAreaInset(edge: .bottom, spacing: 0) {
                sidebarFooter
            }
        } detail: {
            detailStack(for: environment.selectedDestination)
                .id(environment.selectedDestination.detailStackID)
                .onChange(of: environment.selectedDestination) { _, _ in
                    if !libraryNavigationPath.isEmpty {
                        libraryNavigationPath = NavigationPath()
                    }
                }
        }
    }

    private var allLibrariesRow: some View {
        NavigationLink(value: SidebarDestination.library(.all)) {
            Label("All Libraries", systemImage: "books.vertical")
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func opdsLibraryRow(sourceID: String, library: OPDSLibrary) -> some View {
        NavigationLink(
            value: SidebarDestination.library(
                .opdsLibrary(sourceID: sourceID, libraryID: library.id)
            )
        ) {
            Label(library.name, systemImage: "tray.full")
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func otherSourceRow(_ source: Source) -> some View {
        NavigationLink(value: SidebarDestination.library(.source(sourceID: source.id))) {
            Label(source.name, systemImage: CompactScopeModel.icon(for: source.kind))
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private var sidebarFooter: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(spacing: 2) {
                sidebarFooterButton(
                    title: AppTab.downloads.title,
                    systemImage: AppTab.downloads.systemImage,
                    destination: .downloads,
                    badgeCount: environment.activeDownloadCount
                )
                sidebarFooterButton(
                    title: AppTab.sources.title,
                    systemImage: AppTab.sources.systemImage,
                    destination: .sources,
                    badgeCount: 0
                )
                sidebarFooterButton(
                    title: AppTab.settings.title,
                    systemImage: AppTab.settings.systemImage,
                    destination: .settings,
                    badgeCount: 0
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }

    private func sidebarFooterButton(
        title: String,
        systemImage: String,
        destination: SidebarDestination,
        badgeCount: Int
    ) -> some View {
        let isSelected = environment.selectedDestination == destination

        return Button {
            environment.selectedDestination = destination
        } label: {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .frame(width: 24)
                Text(title)
                    .font(.body.weight(isSelected ? .semibold : .regular))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if badgeCount > 0 {
                    Text("\(badgeCount)")
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .fixedSize()
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(TaiyakuTheme.accent, in: Capsule())
                }
            }
            .foregroundStyle(isSelected ? TaiyakuTheme.accent : .primary)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(TaiyakuTheme.accent.opacity(0.16))
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private func detailStack(for destination: SidebarDestination) -> some View {
        switch destination {
        case .library:
            NavigationStack(path: $libraryNavigationPath) {
                LibraryView()
            }
        case .downloads:
            NavigationStack {
                DownloadsView()
            }
        case .sources:
            NavigationStack {
                SourcesView()
            }
        case .settings:
            NavigationStack {
                SettingsView()
            }
        }
    }
}

/// Owns the full-screen reader presentation lifecycle across in-place next-volume swaps
/// so `RootNavigationView`'s `.fullScreenCover` stays mounted and incoming volumes stage
/// offscreen behind the active reader until their first page is painted.
@MainActor
private struct ReaderSessionHostView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    @State private var handoffState: ReaderSessionHandoffState
    @State private var pendingCommitAction: (@MainActor () -> Void)?
    @State private var slowHandoffLabel: String?
    @State private var slowHandoffTask: Task<Void, Never>?
    @State private var fadeCleanupTask: Task<Void, Never>?
    @State private var handoffResetToken: Int = 0
    @State private var hudVisibleBySessionID: [UUID: Bool] = [:]
    @State private var didFinishSession = false

    init(initialSession: ReaderSession) {
        _handoffState = State(initialValue: ReaderSessionHandoffState(initialSession: initialSession))
    }

    private var activeIsBookSession: Bool {
        let session = handoffState.activeSession
        let edition = session.editions.first(where: { $0.key == session.initialEditionKey })
            ?? session.editions.first(where: \.isDefault)
            ?? session.editions.first
        return (edition?.mediaKind ?? session.preferredMediaKind ?? session.volume.mediaKind) == .epub
    }

    private var hostBackgroundColor: Color {
        if activeIsBookSession {
            let rgb = environment.preferences.bookPreferences.theme.backgroundRGB
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }
        return .black
    }

    private var hostColorScheme: ColorScheme {
        if activeIsBookSession {
            return environment.preferences.bookPreferences.theme.isDark ? .dark : .light
        }
        return .dark
    }

    private var hostHidesStatusBar: Bool {
        !(hudVisibleBySessionID[handoffState.activeSessionID] ?? false)
    }

    private func shouldAnimateVolumeSwap(for session: ReaderSession) -> Bool {
        let edition = session.editions.first(where: { $0.key == session.initialEditionKey })
            ?? session.editions.first(where: \.isDefault)
            ?? session.editions.first
        let isBook = (edition?.mediaKind ?? session.preferredMediaKind ?? session.volume.mediaKind) == .epub
        if isBook {
            return environment.preferences.bookPreferences.pageTransition != .instant
        }
        return !environment.preferences.instantPageTurns
    }

    var body: some View {
        ZStack {
            hostBackgroundColor.ignoresSafeArea()

            ForEach(handoffState.mountedEntries) { entry in
                let isActive = entry.id == handoffState.activeSessionID
                let isInteractive = handoffState.isInteractive(entry.id)
                let isFadingOut = entry.id == handoffState.fadingOutSessionID

                ReaderPresentationView(
                    environment: environment,
                    session: entry.session,
                    previousVolumeShortLabel: entry.previousVolumeShortLabel,
                    isActiveSession: isInteractive,
                    handoffResetToken: handoffResetToken,
                    onAdvanceToNextVolume: { previousSnapshot, nextSession, onCommit in
                        startStagedHandoff(
                            previousSnapshot: previousSnapshot,
                            previousVolumeShortLabel: NextVolumeResolver.shortLabel(for: previousSnapshot.volume),
                            nextSession: nextSession,
                            onCommit: onCommit
                        )
                    },
                    onReturnToPreviousVolume: {
                        guard let previousSession = handoffState.previousSession else { return }
                        startStagedHandoff(
                            previousSnapshot: nil,
                            previousVolumeShortLabel: nil,
                            nextSession: previousSession,
                            onCommit: nil
                        )
                    },
                    onFirstContentReady: {
                        handleStagedSessionReady(entry.id, session: entry.session)
                    },
                    onLoadError: {
                        handleStagedSessionFailed(entry.id)
                    },
                    onHUDVisibilityChange: { visible in
                        hudVisibleBySessionID[entry.id] = visible
                    },
                    onCloseReader: {
                        finishSessionOnce()
                        dismiss()
                    }
                )
                .zIndex(handoffState.zIndex(for: entry.id))
                .opacity(isFadingOut ? 0 : 1)
                .allowsHitTesting(handoffState.isInteractive(entry.id))
                .accessibilityHidden(!isActive)
            }

            if let slowHandoffLabel {
                VStack {
                    Spacer()
                    HStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(slowHandoffLabel)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Button("Cancel") {
                            cancelStagedHandoff()
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.9))
                    }
                    .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .taiyakuGlassSurface(in: Capsule(), role: .mediaOverlay(), interactive: true)
                    .padding(.bottom, 32)
                }
                .zIndex(3)
                .transition(.opacity)
            }
        }
        .statusBarHidden(hostHidesStatusBar)
        .persistentSystemOverlays((activeIsBookSession && hostHidesStatusBar) ? .hidden : .visible)
        .preferredColorScheme(hostColorScheme)
        .onChange(of: handoffState.activeSession.volume.id, initial: true) { _, volumeID in
            environment.volumeIDReachedInReader = volumeID
        }
        .onDisappear {
            slowHandoffTask?.cancel()
            slowHandoffTask = nil
            fadeCleanupTask?.cancel()
            fadeCleanupTask = nil
            finishSessionOnce()
        }
    }

    private func startStagedHandoff(
        previousSnapshot: ReaderSession?,
        previousVolumeShortLabel: String?,
        nextSession: ReaderSession,
        onCommit: (@MainActor () -> Void)?
    ) {
        fadeCleanupTask?.cancel()
        fadeCleanupTask = nil
        guard handoffState.beginHandoff(
            previousSnapshot: previousSnapshot,
            previousVolumeShortLabel: previousVolumeShortLabel,
            nextSession: nextSession
        ) else {
            return
        }
        let mountedIDs = Set(handoffState.mountedEntries.map(\.session.id))
        hudVisibleBySessionID = hudVisibleBySessionID.filter { mountedIDs.contains($0.key) }
        pendingCommitAction = onCommit

        slowHandoffTask?.cancel()
        let stagedID = nextSession.id
        let targetLabel = NextVolumeResolver.shortLabel(for: nextSession.volume)
        slowHandoffTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, handoffState.stagingSessionID == stagedID else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                slowHandoffLabel = "Opening \(targetLabel)…"
            }
        }
    }

    private func handleStagedSessionReady(_ sessionID: UUID, session: ReaderSession) {
        guard handoffState.stagingSessionID == sessionID else { return }
        slowHandoffTask?.cancel()
        slowHandoffTask = nil
        slowHandoffLabel = nil

        let commit = pendingCommitAction
        pendingCommitAction = nil
        commit?()

        let shouldAnimate = shouldAnimateVolumeSwap(for: session)
        let outcome: (promoted: Bool, fadingOutID: UUID?)
        if shouldAnimate {
            outcome = withAnimation(.easeOut(duration: 0.14)) {
                handoffState.promoteReadySession(sessionID, animateOutgoingFade: true)
            }
        } else {
            outcome = handoffState.promoteReadySession(sessionID, animateOutgoingFade: false)
        }

        if let fadingID = outcome.fadingOutID {
            fadeCleanupTask?.cancel()
            fadeCleanupTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                handoffState.finishFadeOut(of: fadingID)
                hudVisibleBySessionID.removeValue(forKey: fadingID)
            }
        } else {
            let liveIDs = Set(handoffState.mountedEntries.map(\.id))
            hudVisibleBySessionID = hudVisibleBySessionID.filter { liveIDs.contains($0.key) }
        }
    }

    private func handleStagedSessionFailed(_ sessionID: UUID) {
        guard handoffState.stagingSessionID == sessionID else { return }
        slowHandoffTask?.cancel()
        slowHandoffTask = nil
        slowHandoffLabel = nil

        let commit = pendingCommitAction
        pendingCommitAction = nil
        commit?()

        fadeCleanupTask?.cancel()
        fadeCleanupTask = nil
        handoffState.promoteFailedSession(sessionID)
    }

    private func cancelStagedHandoff() {
        slowHandoffTask?.cancel()
        slowHandoffTask = nil
        withAnimation(.easeOut(duration: 0.12)) {
            slowHandoffLabel = nil
        }
        pendingCommitAction = nil
        if handoffState.cancelStaging() {
            handoffResetToken &+= 1
        }
    }

    private func finishSessionOnce() {
        guard !didFinishSession else { return }
        didFinishSession = true
        environment.finishReaderSession(of: handoffState.activeSession.volume)
    }
}

/// Hosts `MangaReaderView` or `BookReaderView`, asynchronously hydrating remote Taiyaku
/// sidecars/progress, OPDS publication manifests, and cached EPUB archives while gating
/// progress writes until reconciliation finishes.
@MainActor
private struct ReaderPresentationView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase

    let session: ReaderSession
    let previousVolumeShortLabel: String?
    let isActiveSession: Bool
    let handoffResetToken: Int
    let onAdvanceToNextVolume: (
        _ previousSnapshot: ReaderSession,
        _ nextSession: ReaderSession,
        _ onCommit: (@MainActor () -> Void)?
    ) -> Void
    let onReturnToPreviousVolume: () -> Void
    let onFirstContentReady: () -> Void
    let onLoadError: () -> Void
    let onHUDVisibilityChange: (Bool) -> Void
    let onCloseReader: () -> Void

    @State private var hydratedEditions: [Edition]
    @State private var resolvedEditionKey: String?
    @State private var liveEditionKey: String?
    @State private var resolvedInitialPage: Int
    @State private var resolvedInitialLocator: BookLocator?
    @State private var workDetail: TaiyakuWorkDetail?
    @State private var loadedBookDocument: TaiyakuBookDocument?
    @State private var bookIsOffline = false
    @State private var pendingRequestedBookEditionKey: String?
    @State private var userChangedBookEditionDuringRevalidation = false
    @State private var bookModeUnavailableMessage: String?
    @State private var bookRevalidationTask: Task<Void, Never>?
    @State private var loadedEPUBArchive: EPUBArchive?
    @State private var loadedEPUBEditionKey: String?
    @State private var activeSwitchID: UUID?
    @State private var editionSwitchError: String?
    @State private var editionSwitchTask: Task<Void, Never>?

    private var isSwitchingBookEdition: Bool {
        activeSwitchID != nil
    }
    @State private var isAwaitingHydration: Bool
    @State private var progressSession: ReaderProgressSession
    @State private var positionProbe: ReaderPositionProbe
    @State private var hasHandedOff = false
    @State private var latestReportedProgress: ReadingProgress?
    @State private var reconciledTarget: ReconciledReaderTarget?
    @State private var loadError: String?
    @State private var hydrationGeneration = 0

    init(
        environment: AppEnvironment,
        session: ReaderSession,
        previousVolumeShortLabel: String? = nil,
        isActiveSession: Bool = true,
        handoffResetToken: Int = 0,
        onAdvanceToNextVolume: @escaping (
            _ previousSnapshot: ReaderSession,
            _ nextSession: ReaderSession,
            _ onCommit: (@MainActor () -> Void)?
        ) -> Void,
        onReturnToPreviousVolume: @escaping () -> Void,
        onFirstContentReady: @escaping () -> Void = {},
        onLoadError: @escaping () -> Void = {},
        onHUDVisibilityChange: @escaping (Bool) -> Void = { _ in },
        onCloseReader: @escaping () -> Void
    ) {
        self.session = session
        self.previousVolumeShortLabel = previousVolumeShortLabel
        self.isActiveSession = isActiveSession
        self.handoffResetToken = handoffResetToken
        self.onAdvanceToNextVolume = onAdvanceToNextVolume
        self.onReturnToPreviousVolume = onReturnToPreviousVolume
        self.onFirstContentReady = onFirstContentReady
        self.onLoadError = onLoadError
        self.onHUDVisibilityChange = onHUDVisibilityChange
        self.onCloseReader = onCloseReader

        let activeEdition = session.editions.first(where: { $0.key == session.initialEditionKey })
            ?? session.editions.first(where: \.isDefault)
            ?? session.editions.first

        _hydratedEditions = State(initialValue: session.editions)
        _resolvedEditionKey = State(initialValue: session.initialEditionKey)
        _liveEditionKey = State(initialValue: session.initialEditionKey ?? activeEdition?.key)
        _resolvedInitialPage = State(initialValue: session.initialPage)
        _resolvedInitialLocator = State(initialValue: session.initialBookLocator)
        _workDetail = State(initialValue: session.workDetail)

        let shouldAwaitInitialHydration = ReaderHydrationPolicy.shouldAwaitInitialHydration(
            session: session,
            activeEdition: activeEdition,
            isHandoffSession: previousVolumeShortLabel != nil
        )

        _isAwaitingHydration = State(initialValue: shouldAwaitInitialHydration)

        let probe = ReaderPositionProbe()
        _positionProbe = State(initialValue: probe)
        _progressSession = State(initialValue: ReaderProgressSession(
            environment: environment,
            session: session,
            isShowing: { probe.isShowing($0) },
            hasBeenScrolled: { probe.hasBeenScrolled }
        ))
    }

    private var activeEdition: Edition? {
        hydratedEditions.first(where: { $0.key == resolvedEditionKey })
            ?? hydratedEditions.first(where: \.isDefault)
            ?? hydratedEditions.first
    }

    private var isBookSession: Bool {
        (activeEdition?.mediaKind ?? session.preferredMediaKind ?? session.volume.mediaKind) == .epub
    }

    private var isHandoffSession: Bool {
        previousVolumeShortLabel != nil
    }

    private var currentActiveEditionKey: String? {
        if isBookSession {
            return liveEditionKey ?? loadedEPUBEditionKey ?? resolvedEditionKey ?? activeEdition?.key
        }
        return liveEditionKey ?? resolvedEditionKey ?? activeEdition?.key
    }

    private var currentActiveMediaKind: MediaKind {
        if let currentActiveEditionKey,
           let matched = hydratedEditions.first(where: { $0.key == currentActiveEditionKey })
        {
            return matched.mediaKind
        }
        return isBookSession ? .epub : .comic
    }

    private var currentNextVolumeResolution: NextVolumeResolution? {
        _ = environment.dataVersion
        return environment.nextVolumeResolution(
            after: session.volume,
            activeEditionKey: currentActiveEditionKey,
            activeMediaKind: currentActiveMediaKind
        )
    }

    private var currentPreviousVolumeResolution: NextVolumeResolution? {
        _ = environment.dataVersion
        return environment.previousVolumeResolution(
            before: session.volume,
            activeEditionKey: currentActiveEditionKey,
            activeMediaKind: currentActiveMediaKind
        )
    }

    private var readerBackgroundColor: Color {
        if loadError == nil && isBookSession {
            let rgb = environment.preferences.bookPreferences.theme.backgroundRGB
            return Color(red: rgb.r, green: rgb.g, blue: rgb.b)
        }
        return .black
    }

    private var loadingUsesDarkForeground: Bool {
        loadError == nil && isBookSession && !environment.preferences.bookPreferences.theme.isDark
    }

    private var preferredReaderColorScheme: ColorScheme {
        if loadError == nil && isBookSession {
            return environment.preferences.bookPreferences.theme.isDark ? .dark : .light
        }
        return .dark
    }

    var body: some View {
        ZStack {
            readerBackgroundColor.ignoresSafeArea()
            readerContent
        }
        .preferredColorScheme(preferredReaderColorScheme)
        .onChange(of: loadError != nil, initial: true) { _, hasError in
            if hasError {
                onLoadError()
            }
        }
        .onChange(of: handoffResetToken) { _, _ in
            hasHandedOff = false
        }
        .onDisappear {
            editionSwitchTask?.cancel()
            editionSwitchTask = nil
            bookRevalidationTask?.cancel()
            bookRevalidationTask = nil
            activeSwitchID = nil
            progressSession.close()
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                progressSession.sceneLeftForeground()
            case .active:
                progressSession.sceneReturnedToForeground()
            default:
                break
            }
        }
        .task(id: hydrationGeneration) {
            await hydrateIfNeeded()
        }
    }

    @ViewBuilder
    private var readerContent: some View {
        if let loadError {
            loadErrorView(message: loadError)
        } else if isAwaitingHydration || (isBookSession && loadedBookDocument == nil && loadedEPUBArchive == nil) {
            loadingView
        } else if isBookSession, let book = loadedBookDocument {
            taiyakuBookReaderContent(
                book: book,
                currentShortLabel: NextVolumeResolver.shortLabel(for: session.volume),
                nextHint: currentNextVolumeResolution?.hint,
                previousHint: currentPreviousVolumeResolution?.hint
            )
        } else if isBookSession, let archive = loadedEPUBArchive {
            bookReaderContent(
                archive: archive,
                currentShortLabel: NextVolumeResolver.shortLabel(for: session.volume),
                nextHint: currentNextVolumeResolution?.hint,
                previousHint: currentPreviousVolumeResolution?.hint
            )
        } else {
            mangaReaderContent(
                currentShortLabel: NextVolumeResolver.shortLabel(for: session.volume),
                nextHint: currentNextVolumeResolution?.hint,
                previousHint: currentPreviousVolumeResolution?.hint
            )
        }
    }

    private func loadErrorView(message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "wifi.exclamationmark")
                .font(.largeTitle)
                .foregroundStyle(.white.opacity(0.75))
            Text("Unable to Open Volume")
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    errorRecoveryButtons
                }
                VStack(spacing: 10) {
                    errorRecoveryButtons
                }
            }
            .padding(.top, 4)
            .padding(.horizontal, 20)
        }
    }

    private var loadingView: some View {
        let primaryTint: Color = loadingUsesDarkForeground ? .primary : .white
        let secondaryTint: Color = loadingUsesDarkForeground ? .secondary : .white.opacity(0.8)
        let cancelTint: Color = loadingUsesDarkForeground ? .secondary : .white.opacity(0.75)

        return VStack(spacing: 14) {
            ProgressView()
                .tint(primaryTint)
            Text("Loading \(session.volume.title)…")
                .font(.subheadline)
                .foregroundStyle(secondaryTint)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            Button("Cancel") {
                onCloseReader()
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(cancelTint)
            .padding(.top, 4)
        }
    }

    private func taiyakuBookReaderContent(
        book: TaiyakuBookDocument,
        currentShortLabel: String,
        nextHint: NextVolumeHint?,
        previousHint: NextVolumeHint?
    ) -> some View {
        let candidateKey = resolvedEditionKey ?? activeEdition?.key
        let activeKey = candidateKey.flatMap { book.editions[$0] != nil ? $0 : nil }
            ?? TaiyakuBookEngine.editionOrder(in: book).first
            ?? "default"
        let liveEditions = hydratedEditions.map { edition -> Edition in
            var copy = edition
            let state = environment.liveDownloadState(
                sourceID: session.volume.sourceID,
                volumeID: session.volume.id,
                editionKey: edition.key
            )
            if state != .remote || edition.downloadState != .remote {
                copy.downloadState = state
            }
            return copy
        }
        let volume = session.volume
        let source = session.source
        let env = environment
        let imageLoader: TaiyakuBookImageLoader = { editionKey, imageIndex, imageVersion in
            await env.loadTaiyakuBookImage(
                volume: volume,
                source: source,
                editionKey: editionKey,
                imageIndex: imageIndex,
                imageVersion: imageVersion
            )
        }
        return TaiyakuBookReaderView(
            volume: session.volume,
            book: book,
            editions: liveEditions,
            activeEditionKey: activeKey,
            initialCompanionEditionKey: session.initialCompanionEditionKey
                ?? environment.companionEditionKey(forVolumeID: session.volume.id),
            isOffline: bookIsOffline,
            initialLocator: resolvedInitialLocator,
            isActiveSession: isActiveSession,
            managesStatusBar: false,
            initialPreferences: environment.preferences.bookPreferences,
            reconciledTarget: reconciledTarget,
            serverPositionOffer: serverPositionOffer,
            positionProbe: positionProbe,
            currentVolumeShortLabel: currentShortLabel,
            nextVolumeHint: nextHint,
            previousVolumeHint: previousHint,
            imageLoader: imageLoader,
            onProgressChange: { progress, began in
                handleReaderProgress(progress, began: began)
            },
            onPreferencesChange: { updatedBookPrefs in
                environment.preferences.bookPreferences = updatedBookPrefs
            },
            onCompanionEditionChange: { editionKey in
                environment.saveCompanionEditionKey(
                    editionKey,
                    volumeID: session.volume.id,
                    sourceID: session.volume.sourceID
                )
            },
            onActiveEditionChange: { editionKey in
                if bookRevalidationTask != nil && editionKey != resolvedEditionKey {
                    userChangedBookEditionDuringRevalidation = true
                    pendingRequestedBookEditionKey = nil
                }
                if resolvedEditionKey != editionKey {
                    resolvedEditionKey = editionKey
                }
                if liveEditionKey != editionKey {
                    liveEditionKey = editionKey
                }
            },
            onAdvanceToNextVolume: {
                advanceToNextVolume()
            },
            onRetreatToPreviousVolume: {
                retreatToPreviousVolume()
            },
            onFirstContentReady: {
                onFirstContentReady()
            },
            onHUDVisibilityChange: { visible in
                onHUDVisibilityChange(visible)
            },
            onDismiss: {
                progressSession.close()
                onCloseReader()
            }
        )
    }

    private func bookReaderContent(
        archive: EPUBArchive,
        currentShortLabel: String,
        nextHint: NextVolumeHint?,
        previousHint: NextVolumeHint?
    ) -> some View {
        let bookEditionKey = loadedEPUBEditionKey
            ?? activeEdition?.key
            ?? resolvedEditionKey
            ?? "default"
        return BookReaderView(
            volume: session.volume,
            archive: archive,
            editions: hydratedEditions,
            activeEditionKey: bookEditionKey,
            initialLocator: resolvedInitialLocator,
            isActiveSession: isActiveSession,
            managesStatusBar: false,
            initialPreferences: environment.preferences.bookPreferences,
            reconciledTarget: reconciledTarget,
            serverPositionOffer: serverPositionOffer,
            positionProbe: positionProbe,
            currentVolumeShortLabel: currentShortLabel,
            nextVolumeHint: nextHint,
            previousVolumeHint: previousHint,
            bookModeUnavailableMessage: bookModeUnavailableMessage,
            onProgressChange: { progress, began in
                handleReaderProgress(progress, began: began)
            },
            onPreferencesChange: { updatedBookPrefs in
                environment.preferences.bookPreferences = updatedBookPrefs
            },
            onSelectEdition: { edition in
                editionSwitchTask?.cancel()
                let switchID = UUID()
                activeSwitchID = switchID
                editionSwitchTask = Task {
                    await switchBookEdition(to: edition, switchID: switchID)
                }
            },
            onAdvanceToNextVolume: {
                advanceToNextVolume()
            },
            onRetreatToPreviousVolume: {
                retreatToPreviousVolume()
            },
            onFirstContentReady: {
                onFirstContentReady()
            },
            onHUDVisibilityChange: { visible in
                onHUDVisibilityChange(visible)
            },
            onDismiss: {
                progressSession.close()
                onCloseReader()
            }
        )
        .overlay {
            if isSwitchingBookEdition {
                ZStack {
                    Color.black.opacity(0.32)
                        .ignoresSafeArea()
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text("Switching edition…")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.55), radius: 1.5, y: 0.5)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
                    .taiyakuGlassSurface(
                        in: RoundedRectangle(cornerRadius: 18, style: .continuous),
                        role: .mediaOverlay()
                    )
                }
            }
        }
        .alert(
            "Unable to Switch Edition",
            isPresented: Binding(
                get: { editionSwitchError != nil },
                set: { if !$0 { editionSwitchError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                editionSwitchError = nil
            }
        } message: {
            Text(editionSwitchError ?? "")
        }
    }

    private func mangaReaderContent(
        currentShortLabel: String,
        nextHint: NextVolumeHint?,
        previousHint: NextVolumeHint?
    ) -> some View {
        let initialFailureHandler: (@MainActor (String) -> Void)?
        if isHandoffSession {
            initialFailureHandler = { message in
                if loadError == nil {
                    loadError = message
                }
            }
        } else {
            initialFailureHandler = nil
        }

        return MangaReaderView(
            volume: session.volume,
            editions: hydratedEditions,
            initialEditionKey: resolvedEditionKey,
            initialPage: resolvedInitialPage,
            landAtEnd: session.landAtEnd,
            isActiveSession: isActiveSession,
            managesStatusBar: false,
            initialPreferences: environment.preferences,
            directionChoice: session.directionChoice,
            directionScopeLabel: DirectionPresentation.scopeLabel(for: session.directionContext),
            initialInstantPageTurns: environment.preferences.instantPageTurns,
            initialRegroupBreakpointsByEdition: session.initialRegroupBreakpointsByEdition,
            initialLandscapePagesByEdition: session.initialLandscapePagesByEdition,
            initialCompanionEditionKey: session.initialCompanionEditionKey,
            workDetail: workDetail,
            reconciledTarget: reconciledTarget,
            serverPositionOffer: serverPositionOffer,
            positionProbe: positionProbe,
            currentVolumeShortLabel: currentShortLabel,
            nextVolumeHint: nextHint,
            previousVolumeHint: previousHint,
            providerFactory: { edition in
                environment.makePageProvider(
                    for: session.volume,
                    edition: edition,
                    directProvider: session.directPageProvider
                )
            },
            onProgressChange: { progress, began in
                handleReaderProgress(progress, began: began)
            },
            onRegroupBreakpointsChange: { editionKey, breakpoints in
                environment.saveRegroupBreakpoints(
                    breakpoints,
                    volumeID: session.volume.id,
                    editionKey: editionKey
                )
            },
            onLandscapePagesChange: { editionKey, pages in
                environment.saveLandscapePages(
                    pages,
                    volumeID: session.volume.id,
                    editionKey: editionKey
                )
            },
            onCompanionEditionChange: { editionKey in
                environment.saveCompanionEditionKey(
                    editionKey,
                    volumeID: session.volume.id,
                    sourceID: session.volume.sourceID
                )
            },
            onDirectionChange: { direction in
                _ = environment.applyReaderSessionDirection(direction, for: session)
            },
            onPreferencesChange: { updated in
                environment.applyMangaReaderPreferencesUpdate(updated)
            },
            onInstantPageTurnsChanged: { updated in
                if environment.preferences.instantPageTurns != updated {
                    environment.preferences.instantPageTurns = updated
                }
            },
            onAdvanceToNextVolume: {
                advanceToNextVolume()
            },
            onRetreatToPreviousVolume: {
                retreatToPreviousVolume()
            },
            onInitialPageLoadFailure: initialFailureHandler,
            onFirstContentReady: {
                onFirstContentReady()
            },
            onHUDVisibilityChange: { visible in
                onHUDVisibilityChange(visible)
            },
            onDismiss: {
                progressSession.close()
                onCloseReader()
            },
            pageMeasurer: environment.readerPageMeasurer
        )
    }

    @ViewBuilder
    private var errorRecoveryButtons: some View {
        Button("Try Again") {
            self.loadError = nil
            self.isAwaitingHydration = true
            self.hydrationGeneration &+= 1
        }
        .taiyakuGlassButtonStyle(prominent: true)
        if let previousVolumeShortLabel {
            Button("Back to \(previousVolumeShortLabel)") {
                onReturnToPreviousVolume()
            }
            .taiyakuGlassButtonStyle(prominent: false)
            .tint(.white)
        }
        Button("Close") {
            onCloseReader()
        }
        .taiyakuGlassButtonStyle(prominent: false)
        .tint(.white)
    }

    private func advanceToNextVolume() {
        guard !hasHandedOff else { return }
        guard let resolution = currentNextVolumeResolution else { return }
        hasHandedOff = true

        let activeKey = currentActiveEditionKey ?? "default"
        let mediaKind = currentActiveMediaKind
        let editionPageCount = hydratedEditions.first(where: { $0.key == activeKey })?.pageCount
            ?? activeEdition?.pageCount
            ?? 0
        let progressTotalPages = (latestReportedProgress?.editionKey == activeKey)
            ? (latestReportedProgress?.totalPages ?? 0)
            : 0
        let storedTotalPages = session.volume.progress?.totalPages ?? 0
        let bookBlockCount = isBookSession ? (loadedBookDocument?.editions[activeKey]?.blocks.count ?? 0) : 0
        let epubSpineCount = isBookSession ? (loadedEPUBArchive?.spine.count ?? 0) : 0
        let totalPages = max(editionPageCount, progressTotalPages, storedTotalPages, bookBlockCount, epubSpineCount, session.initialPage + 1, 1)
        let finalChapterIndex: Int? = if isBookSession {
            loadedBookDocument != nil ? 0 : loadedEPUBArchive.map { max(0, $0.spine.count - 1) }
        } else {
            nil
        }
        let finalBlockIndex: Int? = isBookSession && loadedBookDocument != nil
            ? max(0, bookBlockCount - 1)
            : nil

        let pinnedFinalPage = max(0, totalPages - 1)
        let pinnedFinalLocator: BookLocator? = isBookSession
            ? BookLocator(
                chapterIndex: max(0, finalChapterIndex ?? latestReportedProgress?.bookLocator?.chapterIndex ?? 0),
                chapterProgress: 1.0,
                bookProgress: 1.0,
                blockIndex: finalBlockIndex,
                charOffsetInBlock: finalBlockIndex != nil ? 0 : nil
            )
            : nil

        let basePrevious = environment.makeReaderSession(
            volume: session.volume,
            editionKey: activeKey,
            page: pinnedFinalPage,
            bookLocator: pinnedFinalLocator,
            preferredMediaKind: session.preferredMediaKind ?? mediaKind,
            landAtEnd: !isBookSession && pinnedFinalPage == 0
        )
        let previousSnapshot = ReaderSession(
            volume: basePrevious.volume,
            editions: hydratedEditions.isEmpty ? basePrevious.editions : hydratedEditions,
            initialEditionKey: basePrevious.initialEditionKey,
            initialPage: basePrevious.initialPage,
            explicitEditionKey: basePrevious.explicitEditionKey,
            explicitPage: basePrevious.explicitPage,
            source: session.source ?? basePrevious.source,
            workDetail: workDetail ?? basePrevious.workDetail,
            directPageProvider: session.directPageProvider ?? basePrevious.directPageProvider,
            initialRegroupBreakpointsByEdition: basePrevious.initialRegroupBreakpointsByEdition,
            initialLandscapePagesByEdition: basePrevious.initialLandscapePagesByEdition,
            initialCompanionEditionKey: basePrevious.initialCompanionEditionKey,
            initialBookLocator: basePrevious.initialBookLocator,
            explicitBookLocator: basePrevious.explicitBookLocator,
            preferredMediaKind: basePrevious.preferredMediaKind,
            directionContext: basePrevious.directionContext,
            directionChoice: basePrevious.directionChoice
        )

        let nextSession = environment.makeHandoffReaderSession(
            for: resolution,
            preferredMediaKind: mediaKind
        )

        let completedVolume = session.volume
        onAdvanceToNextVolume(previousSnapshot, nextSession) { [environment] in
            environment.completeVolumeForHandoff(
                volume: completedVolume,
                editionKey: activeKey,
                mediaKind: mediaKind,
                totalPages: totalPages,
                finalChapterIndex: finalChapterIndex,
                finalBlockIndex: finalBlockIndex
            )
        }
    }

    private func retreatToPreviousVolume() {
        guard !hasHandedOff else { return }
        guard let resolution = currentPreviousVolumeResolution else { return }
        hasHandedOff = true

        let activeKey = currentActiveEditionKey ?? "default"
        let mediaKind = currentActiveMediaKind

        let pinnedStartLocator: BookLocator? = isBookSession
            ? BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: 0.0)
            : nil

        let baseCurrent = environment.makeReaderSession(
            volume: session.volume,
            editionKey: activeKey,
            page: 0,
            bookLocator: pinnedStartLocator,
            preferredMediaKind: session.preferredMediaKind ?? mediaKind
        )
        let currentSnapshot = ReaderSession(
            volume: baseCurrent.volume,
            editions: hydratedEditions.isEmpty ? baseCurrent.editions : hydratedEditions,
            initialEditionKey: baseCurrent.initialEditionKey,
            initialPage: baseCurrent.initialPage,
            explicitEditionKey: baseCurrent.explicitEditionKey,
            explicitPage: baseCurrent.explicitPage,
            source: session.source ?? baseCurrent.source,
            workDetail: workDetail ?? baseCurrent.workDetail,
            directPageProvider: session.directPageProvider ?? baseCurrent.directPageProvider,
            initialRegroupBreakpointsByEdition: baseCurrent.initialRegroupBreakpointsByEdition,
            initialLandscapePagesByEdition: baseCurrent.initialLandscapePagesByEdition,
            initialCompanionEditionKey: baseCurrent.initialCompanionEditionKey,
            initialBookLocator: baseCurrent.initialBookLocator,
            explicitBookLocator: baseCurrent.explicitBookLocator,
            preferredMediaKind: baseCurrent.preferredMediaKind,
            directionContext: baseCurrent.directionContext,
            directionChoice: baseCurrent.directionChoice
        )

        let previousSession = environment.makeHandoffReaderSession(
            for: resolution,
            preferredMediaKind: mediaKind,
            landAtEnd: true
        )

        onAdvanceToNextVolume(currentSnapshot, previousSession, nil)
    }

    private func handleReaderProgress(_ progress: ReadingProgress, began: TimeInterval?) {
        guard !hasHandedOff else { return }
        if liveEditionKey != progress.editionKey {
            liveEditionKey = progress.editionKey
        }
        latestReportedProgress = progress
        progressSession.readerMoved(to: progress, began: began)
    }

    private var serverPositionOffer: ServerPositionOffer? {
        progressSession.offer.map { position in
            var editions = hydratedEditions + session.volume.editions
            if !position.isCompleted,
               let currentEditionKey = currentActiveEditionKey,
               position.editionKey != currentEditionKey,
               !editions.contains(where: { $0.key == position.editionKey }),
               let catalogEditions = (try? environment.catalogStore.fetchVolume(
                   id: session.volume.id,
                   includeEPUB: true
               ))?.editions
            {
                editions += catalogEditions
            }
            let editionLabel = ReconciledOfferDestination.offerEditionLabel(
                for: position,
                currentEditionKey: currentActiveEditionKey,
                editions: editions,
                workDetail: workDetail
            )
            return ServerPositionOffer(
                position: position,
                editionLabel: editionLabel,
                onAccept: {
                    guard let server = progressSession.acceptOffer() else { return }
                    acceptOfferedPosition(server)
                },
                onDismiss: {
                    progressSession.dismissOffer()
                },
                onDrawn: {
                    progressSession.markOfferDrawn()
                }
            )
        }
    }

    private func acceptOfferedPosition(_ server: ReadingProgress) {
        let catalogEditions = (try? environment.catalogStore.fetchVolume(
            id: session.volume.id,
            includeEPUB: true
        ))?.editions ?? []
        var allEditions: [Edition] = []
        var seenKeys: Set<String> = []
        for edition in hydratedEditions + session.volume.editions + catalogEditions {
            if seenKeys.insert(edition.key).inserted {
                allEditions.append(edition)
            }
        }

        let liveAllEditions = allEditions.map { edition -> Edition in
            var copy = edition
            let state = environment.liveDownloadState(
                sourceID: session.volume.sourceID,
                volumeID: session.volume.id,
                editionKey: edition.key
            )
            if state != .remote || edition.downloadState != .remote {
                copy.downloadState = state
            }
            return copy
        }
        let liveHydratedEditions = hydratedEditions.map { edition -> Edition in
            liveAllEditions.first(where: { $0.key == edition.key }) ?? edition
        }

        let destination = ReconciledOfferDestination.resolve(
            accepted: server,
            currentEditionKey: currentActiveEditionKey,
            isBookSession: isBookSession,
            hydratedEditions: liveHydratedEditions,
            allVolumeEditions: liveAllEditions,
            bookDocument: loadedBookDocument,
            isOffline: bookIsOffline
        )

        switch destination {
        case .sameModeTarget(let target):
            if !isBookSession {
                if !hydratedEditions.contains(where: { $0.key == target.editionKey }),
                   let missingComic = allEditions.first(where: { $0.key == target.editionKey && $0.mediaKind == .comic })
                {
                    hydratedEditions.append(missingComic)
                }
                if target.editionKey != currentActiveEditionKey {
                    resolvedEditionKey = target.editionKey
                    liveEditionKey = target.editionKey
                }
            }
            reconciledTarget = target

        case .switchBookEdition(let edition, let target):
            if !hydratedEditions.contains(where: { $0.key == edition.key }) {
                hydratedEditions.append(edition)
            }
            editionSwitchTask?.cancel()
            let switchID = UUID()
            activeSwitchID = switchID
            editionSwitchTask = Task {
                await switchBookEdition(to: edition, switchID: switchID, reconciledTarget: target)
            }

        case .switchToBookMode(let edition, let target):
            editionSwitchTask?.cancel()
            bookRevalidationTask?.cancel()
            bookRevalidationTask = nil
            activeSwitchID = nil
            reconciledTarget = nil
            var bookEditions = allEditions.filter { $0.mediaKind == .epub }
            if !bookEditions.contains(where: { $0.key == edition.key }) {
                bookEditions.append(edition)
            }
            hydratedEditions = bookEditions
            resolvedEditionKey = edition.key
            liveEditionKey = edition.key
            loadedBookDocument = nil
            bookIsOffline = false
            pendingRequestedBookEditionKey = nil
            userChangedBookEditionDuringRevalidation = false
            bookModeUnavailableMessage = nil
            loadedEPUBEditionKey = nil
            loadedEPUBArchive = nil
            resolvedInitialLocator = target.landAtEnd
                ? BookLocator(chapterIndex: 0, chapterProgress: 1.0, bookProgress: 1.0)
                : (server.bookLocator ?? BookLocator(chapterIndex: 0, chapterProgress: 0.0, bookProgress: target.bookProgress ?? 0.0))
            editionSwitchTask = Task {
                _ = await openTaiyakuBookIfAvailable(landAtEndOverride: target.landAtEnd)
            }

        case .switchToComicMode(let edition, let target):
            editionSwitchTask?.cancel()
            bookRevalidationTask?.cancel()
            bookRevalidationTask = nil
            activeSwitchID = nil
            loadedBookDocument = nil
            bookIsOffline = false
            pendingRequestedBookEditionKey = nil
            userChangedBookEditionDuringRevalidation = false
            bookModeUnavailableMessage = nil
            loadedEPUBArchive = nil
            loadedEPUBEditionKey = nil
            var comicEditions = allEditions.filter { $0.mediaKind == .comic }
            if !comicEditions.contains(where: { $0.key == edition.key }) {
                comicEditions.append(edition)
            }
            hydratedEditions = comicEditions
            resolvedEditionKey = edition.key
            liveEditionKey = edition.key
            resolvedInitialPage = target.pageIndex
            reconciledTarget = target

        case .fallbackCurrentEditionEnd(let editionKey, let isBook):
            let fallbackPage = max(0, (activeEdition?.pageCount ?? 1) - 1)
            reconciledTarget = ReconciledReaderTarget(
                editionKey: editionKey,
                pageIndex: fallbackPage,
                landAtEnd: true,
                bookProgress: isBook ? 1.0 : nil
            )

        case .offlineEditionUnavailable(let edition):
            editionSwitchError = "Download “\(edition.label)” to open this position offline."
        }
    }

    /// Records the place a reader that has not been moved shows.
    private func showOpeningPlace() {
        guard let edition = activeEdition else { return }
        if isBookSession, let book = loadedBookDocument, let bookEdition = book.editions[edition.key] {
            let totalBlocks = bookEdition.blocks.count
            let blockIndex: Int
            if let explicitBlock = resolvedInitialLocator?.blockIndex {
                blockIndex = totalBlocks > 0 ? min(max(0, explicitBlock), totalBlocks - 1) : max(0, explicitBlock)
            } else if let bookProgress = resolvedInitialLocator?.bookProgress, bookProgress.isFinite {
                let starts = TaiyakuBookEngine.characterStarts(of: bookEdition.blocks)
                blockIndex = TaiyakuBookEngine.blockIndex(starts: starts, progress: bookProgress)
            } else {
                blockIndex = resolvedInitialPage
            }
            progressSession.show(
                ReadingProgress(
                    volumeID: session.volume.id,
                    editionKey: edition.key,
                    pageIndex: blockIndex,
                    totalPages: totalBlocks,
                    bookLocator: resolvedInitialLocator
                )
            )
            return
        }
        let totalPages = edition.pageCount
        let pageIndex: Int
        if isBookSession, let bookProgress = resolvedInitialLocator?.bookProgress, bookProgress.isFinite {
            pageIndex = Int((min(max(bookProgress, 0.0), 1.0) * Double(max(0, totalPages - 1))).rounded())
        } else {
            pageIndex = resolvedInitialPage
        }
        progressSession.show(
            ReadingProgress(
                volumeID: session.volume.id,
                editionKey: edition.key,
                pageIndex: pageIndex,
                totalPages: totalPages,
                bookLocator: isBookSession ? resolvedInitialLocator : nil
            )
        )
    }

    private func runHandoffComicPreflightIfNeeded() {
        guard isHandoffSession, !isBookSession, loadError == nil else { return }
        if let errorMessage = environment.handoffComicPreflightError(
            for: session.volume,
            edition: activeEdition,
            directProvider: session.directPageProvider
        ) {
            loadError = errorMessage
        }
    }

    private func hydrateIfNeeded() async {
        switch session.source?.kind {
        case .taiyaku:
            await hydrateTaiyakuDetailIfNeeded()
        case .opds:
            if isBookSession {
                await loadInitialBookArchive()
            } else {
                await hydrateOPDSManifestIfNeeded()
            }
        case .local, .none:
            if isBookSession {
                await loadInitialBookArchive()
            } else {
                runHandoffComicPreflightIfNeeded()
                isAwaitingHydration = false
            }
        }
    }

    private func hydrateTaiyakuDetailIfNeeded() async {
        guard session.source?.kind == .taiyaku,
              session.directPageProvider == nil
        else {
            progressSession.openedWithoutServer()
            showOpeningPlace()
            if isBookSession {
                await loadInitialBookArchive()
            } else {
                runHandoffComicPreflightIfNeeded()
                isAwaitingHydration = false
            }
            return
        }

        progressSession.open()

        if !isBookSession,
           let currentActive = activeEdition,
           environment.isEditionAvailableOffline(volume: session.volume, edition: currentActive)
        {
            runHandoffComicPreflightIfNeeded()
            isAwaitingHydration = false
            if loadError != nil {
                return
            }
        }

        let canOpenBookLocally = isBookSession && (activeEdition.map {
            environment.isEditionAvailableOffline(volume: session.volume, edition: $0)
                || environment.hasCachedEPUBFile(for: session.volume, edition: $0)
                || environment.hasCachedTaiyakuBook(for: session.volume)
        } ?? false)

        if canOpenBookLocally {
            let initialEditions = hydratedEditions
            await LocalBookOpeningRace.run(
                gracePeriod: environment.localBookPreparationGracePeriod,
                prepare: {
                    try await environment.prepareTaiyakuReader(
                        for: session.volume,
                        currentEditions: initialEditions,
                        explicitEditionKey: session.explicitEditionKey,
                        explicitPage: session.explicitPage,
                        preferredMediaKind: session.preferredMediaKind
                    )
                },
                onPrepared: { prep in
                    await applyTaiyakuPreparation(prep)
                },
                openLocal: {
                    await openTaiyakuBookIfAvailable()
                },
                onLatePrepared: { prep in
                    if let detail = prep.detail {
                        workDetail = detail
                    }
                    if !prep.bookEditions.isEmpty {
                        hydratedEditions = prep.bookEditions
                    }
                    // Book is already open at its stored place, so a late newer answer is offered rather than jumping.
                    progressSession.opened(with: prep, followsServer: false)
                },
                onOpenedWithoutAnswer: {
                    progressSession.openedWithoutAnswer()
                }
            )
            return
        }

        do {
            let prep = try await environment.prepareTaiyakuReader(
                for: session.volume,
                currentEditions: hydratedEditions,
                explicitEditionKey: session.explicitEditionKey,
                explicitPage: session.explicitPage,
                preferredMediaKind: session.preferredMediaKind
            )
            guard !Task.isCancelled else { return }
            await applyTaiyakuPreparation(prep)
        } catch {
            guard !Task.isCancelled else { return }
            let currentActive = activeEdition
            let canOpenOffline = currentActive.map {
                environment.isEditionAvailableOffline(volume: session.volume, edition: $0)
                    || (isBookSession && (
                        environment.hasCachedEPUBFile(for: session.volume, edition: $0)
                            || environment.hasCachedTaiyakuBook(for: session.volume)
                    ))
            } ?? false

            if canOpenOffline {
                if isBookSession {
                    if await openTaiyakuBookIfAvailable() {
                        progressSession.openedWithoutAnswer()
                    }
                } else {
                    showOpeningPlace()
                    runHandoffComicPreflightIfNeeded()
                    if loadError == nil {
                        progressSession.openedWithoutAnswer()
                    }
                    isAwaitingHydration = false
                }
            } else {
                loadError = "Could not connect to server. \(error.localizedDescription)"
                isAwaitingHydration = false
            }
        }
    }

    private func applyTaiyakuPreparation(_ prep: TaiyakuReaderPreparation) async {
        if let detail = prep.detail {
            workDetail = detail
        }

        let targetIsBook = prep.isBookTarget
        hydratedEditions = targetIsBook ? prep.bookEditions : prep.comicEditions

        if hydratedEditions.isEmpty {
            loadError = targetIsBook
                ? "This work has no readable EPUB editions."
                : "This work has no readable comic editions."
            isAwaitingHydration = false
            return
        }

        if !progressSession.hasMoved {
            if targetIsBook {
                resolvedEditionKey = prep.resolvedEditionKey
                liveEditionKey = prep.resolvedEditionKey ?? activeEdition?.key
                resolvedInitialPage = session.explicitPage ?? prep.resolvedPageIndex
                resolvedInitialLocator = session.landAtEnd
                    ? nil
                    : (session.explicitBookLocator ?? prep.resolvedBookLocator)
            } else {
                let hydratedPageCount = prep.comicEditions
                    .first(where: { $0.key == prep.resolvedEditionKey })?.pageCount ?? 0
                let editionChanged = prep.resolvedEditionKey != resolvedEditionKey
                let resolvedTargetPage: Int
                let needsJump: Bool
                if session.landAtEnd {
                    resolvedTargetPage = hydratedPageCount > 0 ? hydratedPageCount - 1 : resolvedInitialPage
                    needsJump = !isAwaitingHydration && editionChanged
                } else {
                    resolvedTargetPage = session.explicitPage ?? prep.resolvedPageIndex
                    needsJump = !isAwaitingHydration
                        && (prep.didAdoptRemoteProgress
                            || editionChanged
                            || resolvedTargetPage != resolvedInitialPage)
                }
                resolvedEditionKey = prep.resolvedEditionKey
                liveEditionKey = prep.resolvedEditionKey ?? activeEdition?.key
                resolvedInitialPage = resolvedTargetPage
                if needsJump, let targetEdition = prep.resolvedEditionKey {
                    reconciledTarget = ReconciledReaderTarget(
                        editionKey: targetEdition,
                        pageIndex: resolvedTargetPage,
                        landAtEnd: session.landAtEnd
                    )
                }
            }
        }

        // Settled only once the reader can be shown: an offer nobody saw must not replace the local place.
        if targetIsBook {
            if await openTaiyakuBookIfAvailable() {
                progressSession.opened(with: prep)
            }
        } else {
            showOpeningPlace()
            runHandoffComicPreflightIfNeeded()
            if loadError == nil {
                progressSession.opened(with: prep)
            }
            isAwaitingHydration = false
        }
    }

    /// Opens Taiyaku's `/book` reader when available, falling back transparently to `EPUBArchive`.
    @discardableResult
    private func openTaiyakuBookIfAvailable(landAtEndOverride: Bool = false) async -> Bool {
        guard session.source?.kind == .taiyaku,
              session.directPageProvider == nil
        else {
            bookModeUnavailableMessage = nil
            return await loadInitialBookArchive(landAtEndOverride: landAtEndOverride)
        }

        let outcome = await environment.loadTaiyakuBookForReader(
            volume: session.volume,
            source: session.source
        )
        guard !Task.isCancelled else { return false }

        let liveEditions = hydratedEditions.map { edition -> Edition in
            var copy = edition
            let state = environment.liveDownloadState(
                sourceID: session.volume.sourceID,
                volumeID: session.volume.id,
                editionKey: edition.key
            )
            if state != .remote || edition.downloadState != .remote {
                copy.downloadState = state
            }
            return copy
        }

        switch outcome {
        case .loaded(let book, let fromCache, let isOffline):
            let requestedKey = session.explicitEditionKey ?? resolvedEditionKey ?? activeEdition?.key
            let initialPlan = TaiyakuBookOpenPolicy.resolveInitialOpen(
                book: book,
                editions: liveEditions,
                requestedEditionKey: requestedKey,
                isOffline: isOffline
            )
            guard !initialPlan.shouldFallbackToArchive, let targetKey = initialPlan.targetEditionKey else {
                bookModeUnavailableMessage = nil
                return await loadInitialBookArchive(landAtEndOverride: landAtEndOverride)
            }

            if session.landAtEnd || landAtEndOverride {
                let blocks = book.editions[targetKey]?.blocks ?? []
                let lastBlock = max(0, blocks.count - 1)
                resolvedInitialLocator = BookLocator(
                    chapterIndex: 0,
                    chapterProgress: 0,
                    bookProgress: 1.0,
                    blockIndex: lastBlock,
                    charOffsetInBlock: 0
                )
            } else {
                resolvedInitialLocator = session.explicitBookLocator ?? resolvedInitialLocator ?? session.initialBookLocator
            }

            resolvedEditionKey = targetKey
            liveEditionKey = targetKey
            loadedEPUBEditionKey = nil
            loadedEPUBArchive = nil
            loadedBookDocument = book
            bookIsOffline = initialPlan.isOffline
            pendingRequestedBookEditionKey = initialPlan.requestedEditionKey
            userChangedBookEditionDuringRevalidation = false
            bookModeUnavailableMessage = nil
            isAwaitingHydration = false
            showOpeningPlace()

            if fromCache {
                bookRevalidationTask?.cancel()
                let volume = session.volume
                let source = session.source
                let env = environment
                bookRevalidationTask = Task {
                    let reval = await env.revalidateTaiyakuBookOutcome(volume: volume, source: source)
                    guard !Task.isCancelled else { return }
                    bookRevalidationTask = nil
                    let currentEditions = hydratedEditions.map { edition -> Edition in
                        var copy = edition
                        let state = env.liveDownloadState(
                            sourceID: volume.sourceID,
                            volumeID: volume.id,
                            editionKey: edition.key
                        )
                        if state != .remote || edition.downloadState != .remote {
                            copy.downloadState = state
                        }
                        return copy
                    }
                    let currentBook = loadedBookDocument ?? book
                    let plan = TaiyakuBookOpenPolicy.resolveAfterRevalidation(
                        outcome: reval,
                        currentBook: currentBook,
                        editions: currentEditions,
                        currentEditionKey: liveEditionKey ?? resolvedEditionKey,
                        currentIsOffline: bookIsOffline,
                        requestedEditionKey: pendingRequestedBookEditionKey,
                        userChangedEdition: userChangedBookEditionDuringRevalidation
                    )
                    if case .updated(let updatedBook) = reval {
                        loadedBookDocument = updatedBook
                    }
                    bookIsOffline = plan.isOffline
                    pendingRequestedBookEditionKey = plan.requestedEditionKey
                    userChangedBookEditionDuringRevalidation = false
                    if plan.shouldFallbackToArchive {
                        loadedBookDocument = nil
                        _ = await loadInitialBookArchive(landAtEndOverride: landAtEndOverride)
                    } else if let nextKey = plan.targetEditionKey {
                        if resolvedEditionKey != nextKey {
                            resolvedEditionKey = nextKey
                        }
                        if liveEditionKey != nextKey {
                            liveEditionKey = nextKey
                        }
                    }
                }
            }
            return true

        case .fallback(let reason, _):
            let eligible = TaiyakuBookPolicy.eligibleEditions(from: liveEditions, in: nil)
            let selectableOffline = TaiyakuBookPolicy.selectableEditions(
                from: liveEditions,
                in: nil,
                isOffline: true
            )
            // Only server-declared reasons surface a fallback notice here; generic errors may be transient 5xx responses.
            bookModeUnavailableMessage = TaiyakuBookPolicy.unavailableModeMessage(
                isOffline: false,
                eligibleCount: eligible.count,
                selectableCount: selectableOffline.count,
                fallbackReason: reason
            )
            return await loadInitialBookArchive(landAtEndOverride: landAtEndOverride)
        }
    }

    /// Returns `true` when the book can be shown.
    @discardableResult
    private func loadInitialBookArchive(landAtEndOverride: Bool = false) async -> Bool {
        guard let targetEdition = activeEdition else {
            loadError = "This work has no readable EPUB editions."
            isAwaitingHydration = false
            return false
        }

        do {
            let localURL = try await environment.resolveLocalEPUBFile(
                for: session.volume,
                edition: targetEdition,
                source: session.source
            )
            let archive = try await Task.detached(priority: .userInitiated) {
                try EPUBArchive(fileURL: localURL)
            }.value
            guard !Task.isCancelled else { return false }

            if session.landAtEnd || landAtEndOverride {
                let lastChapter = max(0, archive.spine.count - 1)
                resolvedInitialLocator = BookLocator(
                    chapterIndex: lastChapter,
                    chapterProgress: 1.0,
                    bookProgress: 1.0
                )
            } else {
                let rawLocator = session.explicitBookLocator ?? resolvedInitialLocator ?? session.initialBookLocator
                resolvedInitialLocator = resolvedLocator(for: archive, from: rawLocator)
            }
            resolvedEditionKey = targetEdition.key
            liveEditionKey = targetEdition.key
            loadedEPUBEditionKey = targetEdition.key
            loadedEPUBArchive = archive
            isAwaitingHydration = false
            showOpeningPlace()
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            loadError = "Could not open EPUB. \(error.localizedDescription)"
            isAwaitingHydration = false
            return false
        }
    }

    private func switchBookEdition(
        to edition: Edition,
        switchID: UUID,
        reconciledTarget target: ReconciledReaderTarget? = nil
    ) async {
        defer {
            if activeSwitchID == switchID {
                activeSwitchID = nil
            }
        }
        if let book = loadedBookDocument, book.editions[edition.key] != nil {
            let liveState = environment.liveDownloadState(
                sourceID: session.volume.sourceID,
                volumeID: session.volume.id,
                editionKey: edition.key
            )
            let effectiveState = (liveState != .remote || edition.downloadState != .remote)
                ? liveState
                : edition.downloadState
            if bookIsOffline && !effectiveState.isCompleted {
                editionSwitchError = "Download “\(edition.label)” to open it offline."
                return
            }
            resolvedEditionKey = edition.key
            liveEditionKey = edition.key
            latestReportedProgress = nil
            if let target {
                reconciledTarget = target
            }
            return
        }

        guard edition.key != loadedEPUBEditionKey else {
            if let target {
                reconciledTarget = target
            }
            return
        }

        do {
            let localURL = try await environment.resolveLocalEPUBFile(
                for: session.volume,
                edition: edition,
                source: session.source
            )
            let archive = try await Task.detached(priority: .userInitiated) {
                try EPUBArchive(fileURL: localURL)
            }.value
            guard !Task.isCancelled, activeSwitchID == switchID else { return }

            resolvedEditionKey = edition.key
            liveEditionKey = edition.key
            latestReportedProgress = nil
            if let target {
                reconciledTarget = target
            }
            loadedEPUBEditionKey = edition.key
            loadedEPUBArchive = archive
        } catch {
            guard !Task.isCancelled, activeSwitchID == switchID else { return }
            editionSwitchError = "Could not switch to “\(edition.label)”. \(error.localizedDescription)"
        }
    }

    private func resolvedLocator(for archive: EPUBArchive, from rawLocator: BookLocator?) -> BookLocator? {
        guard let rawLocator else { return nil }
        if rawLocator.chapterIndex == 0 && rawLocator.chapterProgress == 0 && rawLocator.bookProgress > 0 {
            let mapped = archive.location(forBookProgress: rawLocator.bookProgress)
            return BookLocator(
                chapterIndex: mapped.chapterIndex,
                chapterProgress: mapped.chapterProgress,
                bookProgress: rawLocator.bookProgress
            )
        }
        return rawLocator
    }

    private func hydrateOPDSManifestIfNeeded() async {
        guard session.source?.kind == .opds,
              session.directPageProvider == nil,
              let activeEdition,
              !environment.isEditionAvailableOffline(volume: session.volume, edition: activeEdition),
              activeEdition.streamMetadata?.needsManifestFetch == true
        else {
            runHandoffComicPreflightIfNeeded()
            isAwaitingHydration = false
            return
        }

        do {
            let updatedEdition = try await environment.hydrateOPDSManifest(
                for: session.volume,
                edition: activeEdition
            )
            guard !Task.isCancelled else { return }
            hydratedEditions = hydratedEditions.map { existing in
                existing.id == updatedEdition.id ? updatedEdition : existing
            }
            if session.landAtEnd, updatedEdition.pageCount > 0 {
                resolvedInitialPage = updatedEdition.pageCount - 1
            }
            runHandoffComicPreflightIfNeeded()
            isAwaitingHydration = false
        } catch {
            guard !Task.isCancelled else { return }
            loadError = "Could not load OPDS stream. \(error.localizedDescription)"
            isAwaitingHydration = false
        }
    }
}

extension View {
    /// Coordinates a child `.sheet(item:)` with `AppEnvironment` so incoming deep links and root alerts
    /// dismiss the child modal and wait for its UIKit dismissal before presenting root UI. `onDismiss` runs after that.
    @MainActor
    func coordinatedChildSheet<Item: Identifiable, SheetContent: View>(
        item: Binding<Item?>,
        activeModalID: Binding<UUID?>,
        environment: AppEnvironment,
        onDismiss: @escaping () -> Void = {},
        @ViewBuilder content: @escaping (Item) -> SheetContent
    ) -> some View {
        sheet(
            item: item,
            onDismiss: {
                environment.unregisterChildModal(from: &activeModalID.wrappedValue)
                onDismiss()
            },
            content: content
        )
        .onChange(of: item.wrappedValue != nil) { _, isPresented in
            if isPresented {
                environment.registerChildModal(into: &activeModalID.wrappedValue)
            }
        }
        .onChange(of: environment.modalDismissGeneration) { _, _ in
            item.wrappedValue = nil
        }
        .onDisappear {
            item.wrappedValue = nil
            environment.unregisterChildModal(from: &activeModalID.wrappedValue)
        }
    }
}
#endif

extension View {
    /// Coordinates a child modal lacking an `onDismiss` callback (such as `.fileImporter` or `.alert`)
    /// with `AppEnvironment` so incoming deep links dismiss it and wait one UIKit transition beat
    /// before switching tabs or presenting root UI.
    @MainActor
    func coordinatedChildModal(
        isPresented: Binding<Bool>,
        activeModalID: Binding<UUID?>,
        environment: AppEnvironment?,
        dismissDelay: Duration = .milliseconds(350)
    ) -> some View {
        modifier(
            CoordinatedChildModalModifier(
                isPresented: isPresented,
                activeModalID: activeModalID,
                environment: environment,
                dismissDelay: dismissDelay
            )
        )
    }
}

@MainActor
private struct CoordinatedChildModalModifier: ViewModifier {
    @Binding var isPresented: Bool
    @Binding var activeModalID: UUID?
    let environment: AppEnvironment?
    let dismissDelay: Duration

    @State private var unregisterTask: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .onChange(of: isPresented, initial: true) { _, presented in
                guard let environment else { return }
                unregisterTask?.cancel()
                unregisterTask = nil
                if presented {
                    environment.registerChildModal(into: &activeModalID)
                } else if activeModalID != nil {
                    let delay = dismissDelay
                    unregisterTask = Task { @MainActor in
                        try? await Task.sleep(for: delay)
                        guard !Task.isCancelled else { return }
                        environment.unregisterChildModal(from: &activeModalID)
                        unregisterTask = nil
                    }
                }
            }
            .onChange(of: environment?.modalDismissGeneration ?? 0) { _, _ in
                if isPresented {
                    isPresented = false
                }
            }
            .onDisappear {
                unregisterTask?.cancel()
                unregisterTask = nil
                isPresented = false
                environment?.unregisterChildModal(from: &activeModalID)
            }
    }
}
