import CoreModels
import Foundation
import os
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// A Taiyaku server that knows accounts and reading directions, or only one of them, or neither as older ones do.
private final class DirectionServer: Sendable {
    struct State {
        var knowsAccounts = true
        var hasDirections = true
        /// The account of each sign-in.
        var accounts = [
            SourceCredentials.apiKey("first").authorizationHeaderValue: 7,
            SourceCredentials.apiKey("second").authorizationHeaderValue: 8,
        ]
        var entries: [DirectionTarget: ReadingDirection] = [.global: .rtl]
        /// The writes that were taken.
        var writes: [DirectionTarget] = []
        /// Every write that arrived, also one that was refused.
        var writeRequests = 0
        var directionReads = 0
        /// Runs before an answer to `GET` at this path.
        var beforeAnswer: [String: @Sendable () -> Void] = [:]
    }

    let host = "direction-edge-\(UUID().uuidString.lowercased()).example"
    let state = OSAllocatedUnfairLock(uncheckedState: State())
    let session: URLSession

    var source: Source {
        Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(host)")!)
    }

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AppUITestURLProtocol.self]
        session = URLSession(configuration: configuration)
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try answer(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
        session.invalidateAndCancel()
    }

    func set<Value>(_ part: WritableKeyPath<State, Value>, to value: Value) {
        state.withLockUnchecked { $0[keyPath: part] = value }
    }

    private func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = request.url!
        if request.httpMethod == "PUT" {
            state.withLockUnchecked { $0.writeRequests += 1 }
        } else {
            state.withLockUnchecked { $0.beforeAnswer[url.path] }?()
        }
        let (status, body) = try state.withLockUnchecked { state -> (Int, Data) in
            guard let user = state.accounts[request.value(forHTTPHeaderField: "Authorization") ?? ""] else {
                return (401, Data())
            }
            switch url.path {
            case "/api/me" where state.knowsAccounts:
                return (200, Data(#"{"user_id":\#(user)}"#.utf8))
            case "/api/me/reading-direction" where state.hasDirections:
                if request.httpMethod == "PUT" {
                    let body = AppUITestURLProtocol.readBody(from: request) ?? Data()
                    let write = try JSONDecoder().decode(DirectionWrite.self, from: body)
                    state.writes.append(write.target)
                    state.entries[write.target] = write.direction
                    return (204, Data())
                }
                state.directionReads += 1
                let entries = state.entries.map { DirectionEntry(target: $0.key, direction: $0.value, revision: 1) }
                return (200, try JSONEncoder().encode(DirectionSnapshot(userID: user, entries: entries)))
            default:
                return (404, Data())
            }
        }
        return (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, body)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1)))
struct DirectionCoordinatorEdgeTests {
    private let server = DirectionServer()
    private let store: DirectionStore
    private let settings = InMemoryUserDefaults(suiteName: "direction-edge")
    /// The key that the source is signed in with.
    private let key = OSAllocatedUnfairLock(initialState: "first")

    init() throws {
        store = DirectionStore(database: try DatabaseManager.inMemory())
    }

    /// The app as it starts, with what was saved before.
    private func start(lookup: (@MainActor (String) -> Source?)? = nil) -> DirectionCoordinator {
        let coordinator = DirectionCoordinator(
            store: store, userDefaults: settings, urlSession: server.session,
            credentialsProvider: { [key] _ in .apiKey(key.withLock { $0 }) }, sourceLookup: lookup
        )
        coordinator.autoSyncOnEdit = false
        return coordinator
    }

    private func chosen(_ target: DirectionTarget, _ coordinator: DirectionCoordinator, of source: Source? = nil) -> ReadingDirection? {
        coordinator.choice(for: DirectionContext(target: target), source: source ?? server.source).override
    }

    // MARK: - Choices that cannot be made

    @Test(arguments: [
        (SourceKind.opds, DirectionTarget.series(5), DirectionStoreError.invalidTarget(.series(5))),
        (.local, .work(slug: "moon"), .invalidTarget(.work(slug: "moon"))),
        (.taiyaku, .localSeries("moon"), .localTargetInRemoteScope(.localSeries("moon"))),
        (.taiyaku, .series(0), .invalidTarget(.series(0))),
    ])
    func aChoiceForAnotherKindOfSourceIsRefused(kind: SourceKind, target: DirectionTarget, error: DirectionStoreError) {
        let coordinator = start()
        let source = Source(id: "home", kind: kind, name: "Home", baseURL: server.source.baseURL)
        #expect(throws: error) { try coordinator.set(.ltr, for: target, source: source) }
        #expect(chosen(target, coordinator, of: source) == nil)
    }

    @Test func theDirectionOfAWholeServerCanBeChangedAndNotCleared() throws {
        let coordinator = start()
        func inherited() -> ReadingDirection {
            coordinator.choice(for: DirectionContext(target: .series(5)), source: server.source).inherited
        }
        #expect(inherited() == .rtl)
        try coordinator.set(.ltr, for: .global, source: server.source)
        #expect(throws: DirectionStoreError.invalidNullDirection(target: .global, seed: false)) {
            try coordinator.set(nil, for: .global, source: server.source)
        }
        #expect(inherited() == .ltr)
    }

    // MARK: - Older servers

    @Test func aChoiceMadeBeforeTheFirstSyncStaysOnTheDeviceOfAnOlderServer() async throws {
        server.set(\.knowsAccounts, to: false)
        server.set(\.hasDirections, to: false)
        let coordinator = start()
        try coordinator.set(.ltr, for: .series(5), source: server.source)
        await coordinator.sync(source: server.source)

        #expect(coordinator.isLocalOnly(server.source))
        #expect(chosen(.series(5), coordinator) == .ltr)
        // The next start knows both before it has asked the server.
        let restarted = start()
        #expect(restarted.isLocalOnly(server.source))
        #expect(chosen(.series(5), restarted) == .ltr)
    }

    @Test func noChoiceOfTheAccountBeforeIsShownWhenTheServerNoLongerNamesAccounts() async throws {
        server.set(\.hasDirections, to: false)
        let coordinator = start()
        await coordinator.sync(source: server.source)
        try coordinator.set(.ltr, for: .series(5), source: server.source)
        #expect(chosen(.series(5), coordinator) == .ltr)

        // Nothing says any more whether the next sign-in is of the same account.
        key.withLock { $0 = "second" }
        coordinator.invalidateSource(sourceID: "home")
        server.set(\.knowsAccounts, to: false)
        await coordinator.sync(source: server.source)
        #expect(coordinator.isLocalOnly(server.source))
        #expect(chosen(.series(5), coordinator) == nil)
    }

    @Test(arguments: [("first", ReadingDirection.ltr), ("second", nil)] as [(String, ReadingDirection?)])
    func aServerThatNoLongerKeepsDirectionsLeavesThemToTheDevice(nextKey: String, expected: ReadingDirection?) async throws {
        server.set(\.entries, to: [.global: .rtl, .series(4): .ltr])
        let coordinator = start()
        await coordinator.sync(source: server.source)
        #expect(!coordinator.isLocalOnly(server.source))

        server.set(\.hasDirections, to: false)
        await coordinator.sync(source: server.source)
        #expect(coordinator.isLocalOnly(server.source))
        #expect(chosen(.series(4), coordinator) == .ltr)

        // What is chosen from then on belongs to the account, also after it has signed in again.
        try coordinator.set(nil, for: .series(4), source: server.source)
        try coordinator.set(.ltr, for: .series(5), source: server.source)
        #expect(chosen(.series(4), coordinator) == nil)
        #expect(chosen(.series(5), coordinator) == .ltr)
        key.withLock { $0 = nextKey }
        coordinator.invalidateSource(sourceID: "home")
        await coordinator.sync(source: server.source)
        #expect(chosen(.series(5), coordinator) == expected)
        #expect(server.state.withLockUnchecked { $0.writeRequests } == 0)
    }

    // MARK: - Changes during a sync

    @Test func aChoiceMadeWhileTheServersChoicesAreReadIsSentInTheSameSync() async throws {
        let coordinator = start()
        await coordinator.sync(source: server.source)
        #expect(server.state.withLockUnchecked { $0.writes }.isEmpty)

        let scope = DirectionScope.remote(sourceID: "home", serverURL: server.source.baseURL!, userID: 7)
        let (store, isMade) = (store, OSAllocatedUnfairLock(initialState: false))
        server.set(\.beforeAnswer, to: ["/api/me/reading-direction": {
            guard !isMade.withLock({ made in defer { made = true }; return made }) else { return }
            try? store.edit(.series(5), direction: .ltr, scope: scope)
        }])
        await coordinator.sync(source: server.source)
        #expect(server.state.withLockUnchecked { $0.writes } == [.series(5)])
        #expect(chosen(.series(5), coordinator) == .ltr)
    }

    @Test(arguments: [true, false])
    func anAnswerThatComesAfterTheSourceHasMovedOrGoneIsNotUsed(isGone: Bool) async throws {
        let current = OSAllocatedUnfairLock<Source?>(initialState: server.source)
        let coordinator = start { _ in current.withLock { $0 } }
        var moved = server.source
        moved.baseURL = URL(string: "https://elsewhere.example")!
        let next = isGone ? nil : moved
        server.set(\.beforeAnswer, to: ["/api/me": { current.withLock { $0 = next } }])

        await coordinator.sync(source: server.source)
        #expect(coordinator.verifiedUserID(forSourceID: "home") == nil)
        #expect(server.state.withLockUnchecked { $0.directionReads } == 0)
    }
}
