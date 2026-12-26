import Foundation
import Testing
@testable import AppUI
import CoreModels
import GRDB
import Storage
import TaiyakuAPI

#if canImport(UIKit)
import SwiftUI
import TestSupport
import UIKit
#endif

// The library ids of docs/contracts/library-arrangement.json.
private let volumes = 11
private let raw = 12
private let literature = 13
private let lightNovels = 14
private let comics = 15
private let poetry = 16

private func group(_ id: Int?, _ name: String, _ libraries: [Int]) -> LibraryArrangementItem {
    .group(LibraryArrangementGroup(id: id, name: name, libraries: libraries))
}

private func library(_ id: Int) -> LibraryArrangementItem {
    .library(id)
}

private let manga = group(7, "Manga", [volumes, raw])
private let ebooks = group(8, "Ebooks", [literature])

/// A server that keeps one account's arrangement by the rules of
/// crates/taiyaku-library/src/arrangement.rs. Each library holds one series, under the library's id.
private final class ArrangementServer: Sendable {
    enum Kind: CaseIterable, Sendable {
        case save, read, status, grid
    }

    /// What becomes of a save that is not simply answered.
    enum Fate: Sendable {
        case refused(String)
        case lost(stored: Bool)
        case failed(stored: Bool)
    }

    struct Save: Decodable, Equatable, Sendable {
        let base: Int
        let items: [LibraryArrangementItem]
    }

    struct State: Sendable {
        var arrangement: LibraryArrangement
        var lastGroupID = 8
        /// The libraries the account sees.
        var visible: Set<Int> = [volumes, raw, literature, lightNovels, comics]
        /// Names in place of the contract's.
        var renamed: [Int: String] = [:]
        /// Requests of these kinds are worked out as they come, and answered at the next release.
        var held: Set<Kind> = []
        var releases: [Kind: Int] = [:]
        /// The fates of the next saves, in order.
        var fates: [Fate?] = []
        /// Answers every read of the arrangement, or no answer at all for 0.
        var readFailure: Int?
        var gridsFail = false
        var saves: [Save] = []
        var reads = 0
        var statuses = 0
        var groupGrids: [Int] = []
        /// Requests of each kind that have been answered.
        var answered: [Kind: Int] = [:]
        /// The unread volumes of a library's series, out of three.
        var unread: [Int: Int] = [:]
        /// A book outside a series, in Volumes.
        var book: String?
        /// The only sign-in answered, when set.
        var authorization: String?
    }

    let host = "arranging-\(UUID().uuidString.lowercased()).local"
    let state: AppUITestBox<State>

    var url: URL { URL(string: "https://\(host)")! }
    var saves: [Save] { state.get().saves }
    var items: [LibraryArrangementItem] { state.get().arrangement.items }

    init(_ contract: ArrangementContract) {
        let names = Dictionary(uniqueKeysWithValues: contract.libraries.map { ($0.id, $0.name) })
        let groupCount = contract.saves.groupCount
        let state = AppUITestBox(State(arrangement: contract.saves.current))
        self.state = state
        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let kind: Kind
            var answer: (code: Int, body: Data)?
            let releases = state.get().releases
            if let required = state.get().authorization,
               request.value(forHTTPHeaderField: "Authorization") != required {
                return (Self.response(url, 401), Data())
            }
            switch (url.path, request.httpMethod) {
            case ("/api/me/library-arrangement", "PUT"):
                kind = .save
                let body = try #require(AppUITestURLProtocol.readBody(from: request))
                let save = try JSONDecoder().decode(Save.self, from: body)
                state.modify { answer = Self.answer(to: save, groupCount: groupCount, in: &$0) }
            case ("/api/me/library-arrangement", _):
                kind = .read
                state.modify {
                    $0.reads += 1
                    answer = switch $0.readFailure {
                    case 0?: nil
                    case let code?: (code, Data())
                    case nil: (200, Self.encoded($0.arrangement))
                    }
                }
            case ("/api/library/status", _):
                kind = .status
                state.modify {
                    $0.statuses += 1
                    answer = (200, Self.status($0, names: names.merging($0.renamed) { $1 }))
                }
            case ("/api/library/series", _):
                kind = .grid
                state.modify {
                    let group = url.query.flatMap { $0.hasPrefix("group=") ? Int($0.dropFirst(6)) : nil }
                    if let group { $0.groupGrids.append(group) }
                    answer = $0.gridsFail
                        ? (500, Data())
                        : (200, Self.grid(query: url.query, $0, names: names))
                }
            default:
                return (Self.response(url, 404), Data())
            }
            if state.get().held.contains(kind) {
                while state.get().releases[kind] == releases[kind] {
                    Thread.sleep(forTimeInterval: 0.005)
                }
            }
            defer { state.modify { $0.answered[kind, default: 0] += 1 } }
            guard let answer else { throw URLError(.networkConnectionLost) }
            return (Self.response(url, answer.code), answer.body)
        }
    }

    deinit {
        for kind in Kind.allCases { release(kind) }
        AppUITestURLProtocol.unregister(host: host)
    }

    func hold(_ kind: Kind) {
        state.modify { $0.held.insert(kind) }
    }

    /// Lets later requests pass the held ones.
    func stopHolding(_ kind: Kind) {
        state.modify { $0.held.remove(kind) }
    }

    func release(_ kind: Kind) {
        state.modify {
            $0.held.remove(kind)
            $0.releases[kind, default: 0] += 1
        }
    }

    /// Stores what another device saved.
    func storeFromElsewhere(_ items: [LibraryArrangementItem]) {
        state.modify {
            $0.arrangement = LibraryArrangement(revision: $0.arrangement.revision + 1, items: items)
        }
    }

    private static func answer(
        to save: Save,
        groupCount: ArrangementContract.Saves.GroupCount,
        in state: inout State
    ) -> (code: Int, body: Data)? {
        state.saves.append(save)
        let fate = state.fates.isEmpty ? nil : state.fates.removeFirst()
        switch fate {
        case .refused(let words)?: return (400, Data(words.utf8))
        case .lost(stored: false)?: return nil
        case .failed(stored: false)?: return (500, Data())
        default: break
        }
        guard save.items.filter(\.isGroup).count <= groupCount.limit else {
            return (400, Data(groupCount.answer.utf8))
        }
        guard save.base == state.arrangement.revision,
              state.visible.isSuperset(of: save.items.flatMap(\.libraries))
        else {
            return (409, encoded(state.arrangement))
        }
        var items: [LibraryArrangementItem] = []
        for item in save.items {
            guard case .group(var group) = item, group.id == nil else {
                items.append(item)
                continue
            }
            state.lastGroupID += 1
            group.id = state.lastGroupID
            items.append(.group(group))
        }
        let unplaced = state.visible.subtracting(items.flatMap(\.libraries))
        items += unplaced.sorted().map(LibraryArrangementItem.library)
        state.arrangement = LibraryArrangement(revision: save.base + 1, items: items)
        return switch fate {
        case .lost?: nil
        case .failed?: (500, Data())
        default: (200, encoded(state.arrangement))
        }
    }

    private static func encoded(_ arrangement: LibraryArrangement) -> Data {
        (try? JSONEncoder().encode(arrangement)) ?? Data()
    }

    private static func status(_ state: State, names: [Int: String]) -> Data {
        let libraries = state.arrangement.items.flatMap(\.libraries).map {
            #"{ "id": \#($0), "name": "\#(names[$0] ?? "")", "scanned": true }"#
        }.joined(separator: ", ")
        let arrangement = (try? JSONEncoder().encode(state.arrangement.items)) ?? Data()
        return Data(
            #"{ "libraries": [\#(libraries)], "restricted": false, "arrangement": \#(String(decoding: arrangement, as: UTF8.self)) }"#
                .utf8
        )
    }

    private static func grid(query: String?, _ state: State, names: [Int: String]) -> Data {
        let id = query?.split(separator: "=").last.flatMap { Int($0) }
        let libraries: [Int]
        if query?.hasPrefix("group=") == true {
            libraries = state.arrangement.items.first { $0.groupID == id }?.libraries ?? []
        } else {
            libraries = id.map { [$0] } ?? state.visible.sorted()
        }
        let series: String = libraries.map { library -> String in
            let unread = state.unread[library] ?? 3
            return """
            {
              "id": \(library), "title": "\(names[library] ?? "") Series", "works": 3, "editions": 1, "aligned": 0,
              "added": \(library), "unread": \(unread), "finished": \(3 - unread)
            }
            """
        }.joined(separator: ", ")
        let book: String? = state.book.flatMap { slug in
            libraries.contains(volumes) ? """
            {
              "id": 50, "slug": "\(slug)", "title": "Book", "aligned": false, "pages": 12, "opens": "raw", "unread": true,
              "editions": [{ "key": "raw", "label": "Raw", "members": 1, "pages": 12, "missing": 0 }]
            }
            """ : nil
        }
        return Data(#"{ "series": [\#(series)], "unfiled": [\#(book ?? "")] }"#.utf8)
    }

    private static func response(_ url: URL, _ code: Int) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
    }
}

private extension LibraryArrangementItem {
    var isGroup: Bool {
        if case .group = self { return true }
        return false
    }

    var groupID: Int? {
        if case .group(let group) = self { return group.id }
        return nil
    }

    var libraries: [Int] {
        switch self {
        case .library(let id): [id]
        case .group(let group): group.libraries
        }
    }
}

private extension LibraryArrangementDraft {
    /// The key of the group called `name`.
    func key(_ name: String) throws -> Int {
        let keys = rows.compactMap { row -> Int? in
            guard case .group(let key, _, let groupName) = row, groupName == name else { return nil }
            return key
        }
        return try #require(keys.first, "no group \(name)")
    }
}

/// A keychain whose reads can fail, as a locked one's do.
private final class LockableKeychain: CredentialProvider {
    let isLocked = AppUITestBox(false)
    private let stored = InMemoryCredentialProvider()

    func credentials(for authRef: String) throws -> SourceCredentials? {
        if isLocked.get() { throw CocoaError(.fileReadNoPermission) }
        return try stored.credentials(for: authRef)
    }

    func saveCredentials(_ credentials: SourceCredentials, for authRef: String) throws {
        try stored.saveCredentials(credentials, for: authRef)
    }

    func deleteCredentials(for authRef: String) throws {
        try stored.deleteCredentials(for: authRef)
    }
}

/// Long enough for an answer that has left the server to have had its effect, where the test is that
/// it has none.
private func quiet() async throws {
    try await Task.sleep(for: .milliseconds(150))
}

private func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AppUITestURLProtocol.self]
    return URLSession(configuration: config)
}

@Suite("Library arrangement editor", .timeLimit(.minutes(5)))
@MainActor
struct LibraryArrangementEditorTests {
    /// An editor on its own, whose app has stored what the server has.
    @MainActor
    private final class Bench {
        let server: ArrangementServer
        let contract: ArrangementContract
        let editor: LibraryArrangementEditor
        /// The app's copy, and each arrangement the editor gave it since.
        let cached: AppUITestBox<[LibraryArrangementItem]>
        let kept = AppUITestBox<[[LibraryArrangementItem]]>([])

        init() throws {
            contract = try ArrangementContract.load()
            server = ArrangementServer(contract)
            cached = AppUITestBox(contract.saves.current.items)
            editor = LibraryArrangementEditor(
                makeClient: { [server] in TaiyakuClient(baseURL: server.url, session: session()) },
                cached: { [cached] in cached.get() },
                store: { [cached, kept] items in
                    cached.set(items)
                    kept.modify { $0.append(items) }
                }
            )
        }

        /// Makes an edit of the rows drawn now.
        func edit(_ change: (LibraryArrangementDraft) throws -> LibraryArrangementDraft?) rethrows {
            editor.apply(try change(editor.draft), madeFrom: editor.version)
        }

        func settled() async throws {
            try await eventually("the queue never ended") { editor.status != .saving }
        }

        func arrived(saves: Int) async throws {
            try await eventually("save \(saves) was never sent") { server.saves.count >= saves }
        }
    }

    /// The app with one server, refreshed once.
    @MainActor
    fileprivate final class App {
        let env: AppEnvironment
        let server: ArrangementServer
        let contract: ArrangementContract
        private(set) var source: Source!
        private let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.arranging")

        init(
            credentials: SourceCredentials = .apiKey("key-a"),
            keychain: any CredentialProvider = InMemoryCredentialProvider()
        ) async throws {
            contract = try ArrangementContract.load()
            server = ArrangementServer(contract)
            env = AppEnvironment(
                database: try DatabaseManager.inMemory(),
                credentials: keychain,
                userDefaults: defaults.defaults,
                urlSession: session()
            )
            await env.storedPathRewrite?.value
            source = try await env.saveSource(
                existingID: nil,
                kind: .taiyaku,
                name: "Home",
                baseURL: server.url,
                sourceCredentials: credentials,
                replaceCredentials: true
            )
            try await env.refreshSource(source)
            server.state.modify {
                $0.groupGrids = []
                $0.answered = [:]
            }
        }

        func replace(url: URL, credentials: SourceCredentials) async throws {
            source = try await env.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: source.name,
                baseURL: url,
                sourceCredentials: credentials,
                replaceCredentials: true
            )
        }

        /// The source's editor, once it has read the arrangement.
        func editor() async -> LibraryArrangementEditor {
            let editor = env.libraryArrangementEditor(for: source)
            await editor.load()
            return editor
        }

        /// The editor of another server, added to the app, once it has read its arrangement.
        @discardableResult
        func add(_ server: ArrangementServer, named name: String) async throws -> LibraryArrangementEditor {
            let source = try await env.saveSource(
                existingID: nil,
                kind: .taiyaku,
                name: name,
                baseURL: server.url,
                sourceCredentials: .apiKey("key-o"),
                replaceCredentials: true
            )
            try await env.refreshSource(source)
            let editor = env.libraryArrangementEditor(for: source)
            await editor.load()
            return editor
        }

        var snapshot: ArrangeLibrariesSnapshot { ArrangeLibrariesSnapshot.build(environment: env) }

        var screen: [ArrangeLibrariesSnapshot.Server] { snapshot.servers }

        var sidebar: [[LibraryArrangementItem]] {
            env.sidebarLayout.taiyakuSections.map { items(of: $0.entries) }
        }

        func groupID(_ remoteID: Int) -> String {
            TaiyakuLibraryGroup.id(sourceID: source.id, remoteID: remoteID)
        }

        func seriesID(_ library: Int) -> String {
            TaiyakuClient.seriesID(sourceID: source.id, remoteID: library)
        }

        /// The titles the group lists here, in no order.
        func titles(inGroup remoteID: Int) throws -> Set<String> {
            Set(try env.catalogStore.fetchSeries(taiyakuGroupID: groupID(remoteID)).map(\.title))
        }

        func settled(_ editor: LibraryArrangementEditor) async throws {
            try await eventually("the queue never ended") { editor.status != .saving }
        }

        /// Holds the next write of groups' series in its transaction for as long as `isHeld` says, ten seconds at
        /// most. The answer is whether that write has begun.
        func holdGroupSeries(while isHeld: @escaping @Sendable () -> Bool) async throws -> AppUITestBox<Bool> {
            let hasBegun = AppUITestBox(false)
            try await env.database.dbQueue.write { db in
                db.add(function: DatabaseFunction("hold_write", argumentCount: 0) { _ in
                    guard !hasBegun.get() else { return nil }
                    hasBegun.set(true)
                    let deadline = Date() + 10
                    while isHeld(), Date() < deadline {
                        Thread.sleep(forTimeInterval: 0.005)
                    }
                    return nil
                })
                try db.execute(sql: """
                CREATE TRIGGER hold_series BEFORE INSERT ON taiyaku_group_series BEGIN SELECT hold_write(); END
                """)
            }
            return hasBegun
        }
    }

    // MARK: - The queue

    @Test func aSecondEditWaitsForTheFirstAnswer() async throws {
        let bench = try Bench()
        await bench.editor.load()
        #expect(bench.editor.access == .editable)
        let version = bench.editor.version
        bench.server.hold(.save)

        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        #expect(bench.editor.status == .saving)
        let later = try bench.editor.draft.key("Later")
        bench.edit { $0.moving(library: comics, toGroup: later) }
        // Both are drawn at once.
        #expect(bench.editor.draft.items == [
            manga, ebooks, library(lightNovels), group(nil, "Later", [comics]),
        ])
        try await quiet()
        #expect(bench.server.saves.count == 1)

        bench.server.release(.save)
        try await bench.settled()

        #expect(bench.server.saves == [
            .init(base: 4, items: [
                manga, library(comics), ebooks, library(lightNovels), group(nil, "Later", []),
            ]),
            .init(base: 5, items: [manga, ebooks, library(lightNovels), group(9, "Later", [comics])]),
        ])
        #expect(bench.editor.status == .saved)
        #expect(bench.editor.draft.items == bench.server.items)
        #expect(try bench.editor.draft.key("Later") == later)
        #expect(bench.editor.version == version)
        #expect(bench.kept.get().count == 2)
    }

    @Test func onlyTheLatestWaitingEditIsSent() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.hold(.save)

        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        bench.edit { $0.addingGroup(named: "Poems") }
        try bench.edit { $0.moving(library: comics, toGroup: try $0.key("Poems")) }
        let last = bench.editor.draft
        bench.server.release(.save)
        try await bench.settled()

        #expect(bench.server.saves.count == 2)
        #expect(bench.server.items == [
            manga, ebooks, library(lightNovels), group(9, "Later", []), group(10, "Poems", [comics]),
        ])
        #expect(bench.editor.draft.items == bench.server.items)
        #expect(bench.editor.draft.rows.map(\.id) == last.rows.map(\.id))
        #expect(bench.editor.status == .saved)
    }

    @Test func aConflictDrawsWhatIsCurrent() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let mangaKey = try bench.editor.draft.key("Manga")
        let theirs = [ebooks, library(comics), manga, library(lightNovels)]
        bench.server.storeFromElsewhere(theirs)
        bench.server.hold(.save)

        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        bench.edit { $0.addingGroup(named: "Poems") }
        bench.server.release(.save)
        try await bench.settled()

        #expect(bench.editor.status == .changedElsewhere)
        #expect(bench.editor.draft.items == theirs)
        #expect(try bench.editor.draft.key("Manga") == mangaKey)
        #expect(bench.editor.version > version)
        #expect(bench.kept.get() == [theirs])
        try await quiet()
        #expect(bench.server.saves.count == 1)
        #expect(bench.server.items == theirs)

        // The next edit is made from the arrangement drawn, and is no conflict.
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.settled()
        #expect(bench.editor.status == .saved)
        #expect(bench.server.saves.last?.base == 5)
    }

    @Test func aRefusalKeepsTheLastStored() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let before = bench.editor.draft
        bench.server.state.modify { $0.fates = [.refused("a group is already called `Manga`")] }
        bench.server.hold(.save)

        bench.edit { $0.addingGroup(named: "manga") }
        try await bench.arrived(saves: 1)
        try bench.edit { $0.moving(library: comics, toGroup: try $0.key("Ebooks")) }
        bench.server.release(.save)
        try await bench.settled()

        #expect(bench.editor.status == .notSaved("a group is already called `Manga`"))
        #expect(bench.editor.draft.rows == before.rows)
        #expect(bench.editor.version > version)
        try await quiet()
        #expect(bench.server.saves.count == 1)
        #expect(bench.server.state.get().reads == 1)
        #expect(bench.kept.get().isEmpty)
    }

    @Test(arguments: [
        ArrangementServer.Fate.lost(stored: true), .lost(stored: false),
        .failed(stored: true), .failed(stored: false),
    ])
    private func aLostAnswerThatWasStoredSaysSaved(_ fate: ArrangementServer.Fate) async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify { $0.fates = [fate] }

        bench.edit { $0.addingGroup(named: "Later") }
        try await eventually("the arrangement was not read again") {
            bench.server.state.get().answered[.read] == 2
        }
        try await quiet()

        let isStored = bench.server.state.get().arrangement.revision == 5
        if isStored {
            try await eventually("the stored save was not found") { bench.editor.status == .saved }
        }
        #expect(bench.editor.status == (isStored ? .saved : .notSaved(nil)))
        #expect(bench.editor.draft.items == bench.server.items)
        #expect(bench.editor.access == .editable)
        #expect(bench.server.saves.count == 1)
        #expect(bench.kept.get() == (isStored ? [bench.server.items] : []))
    }

    @Test func aLostAnswerWithAnEditWaitingIsNotCalledSaved() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify { $0.fates = [.lost(stored: true)] }
        bench.server.hold(.save)

        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        bench.edit { $0.addingGroup(named: "Poems") }
        bench.server.release(.save)
        try await eventually("the arrangement was not read again") {
            bench.editor.draft.items == bench.server.items && bench.server.state.get().reads == 2
        }

        #expect(bench.server.items.contains(group(9, "Later", [])))
        #expect(bench.editor.status == .notSaved(nil))
        try await quiet()
        #expect(bench.server.saves.count == 1)
    }

    @Test func aLostSaveThatIsFoundDoesNotHideADroppedEdit() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let edited = bench.editor.draft.addingGroup(named: "Poems")
        bench.server.state.modify { $0.fates = [.lost(stored: true)] }
        bench.server.hold(.read)
        bench.edit { $0.addingGroup(named: "Later") }
        try await eventually("the arrangement was not read again") { bench.server.state.get().reads == 2 }

        // The rows it was made from went back when the answer was lost.
        bench.editor.apply(edited, madeFrom: version)
        #expect(bench.editor.status == .notSaved(nil))
        bench.server.release(.read)
        try await eventually("the read had no effect") { bench.editor.draft.items == bench.server.items }

        #expect(bench.editor.status == .notSaved(nil))
        #expect(bench.server.saves.count == 1)
    }

    @Test func aReadThatFailsAfterALostAnswerEndsTheEditing() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify {
            $0.fates = [.lost(stored: true)]
            $0.readFailure = 0
        }

        bench.edit { $0.addingGroup(named: "Later") }
        try await eventually("the server was not found gone") { bench.editor.access == .offline }
        #expect(bench.editor.status == .notSaved(nil))
        #expect(bench.editor.draft.items == bench.contract.saves.current.items)

        bench.server.state.modify { $0.readFailure = nil }
        await bench.editor.load()
        #expect(bench.editor.access == .editable)
        #expect(bench.editor.status == .saved)
        #expect(bench.editor.draft.items == bench.server.items)
    }

    @Test func anEditFromReplacedRowsIsDropped() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let edited = bench.editor.draft.addingGroup(named: "Later")
        let theirs = [manga, library(comics)]
        bench.server.state.modify { $0.visible = [volumes, raw, comics] }
        bench.server.storeFromElsewhere(theirs)
        await bench.editor.load()
        #expect(bench.editor.draft.items == theirs)

        bench.editor.apply(edited, madeFrom: version)

        #expect(bench.editor.status == .changedElsewhere)
        #expect(bench.editor.draft.items == theirs)
        try await quiet()
        #expect(bench.server.saves.isEmpty)
    }

    @Test(arguments: [
        (
            ArrangementServer.Fate.refused("a group is already called `Manga`"),
            LibraryArrangementEditor.Status.notSaved("a group is already called `Manga`")
        ),
        (.failed(stored: false), .notSaved(nil)),
        (.lost(stored: true), .saved),
    ])
    private func anEditMadeBeforeTheAccountsOwnFailedSaveSaysNotSaved(
        fate: ArrangementServer.Fate,
        end: LibraryArrangementEditor.Status
    ) async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        bench.server.state.modify { $0.fates = [fate] }
        bench.edit { $0.addingGroup(named: "Later") }
        try await eventually("the save never ended") { bench.editor.status == end }
        let drawn = bench.editor.draft
        #expect(bench.editor.version > version)

        bench.editor.apply(drawn.addingGroup(named: "Poems"), madeFrom: version)

        // Nobody else changed anything.
        #expect(bench.editor.status == .notSaved(nil))
        #expect(bench.editor.draft == drawn)
        try await quiet()
        #expect(bench.server.saves.count == 1)
    }

    @Test func aFailedSaveDoesNotHideAChangeFromElsewhere() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let first = bench.editor.version
        bench.server.storeFromElsewhere([ebooks, library(comics), manga, library(lightNovels)])
        await bench.editor.load()
        let second = bench.editor.version
        bench.server.state.modify { $0.fates = [.refused("a group is already called `Manga`")] }
        bench.edit { $0.addingGroup(named: "manga") }
        try await bench.settled()
        #expect(first < second && second < bench.editor.version)

        bench.editor.apply(bench.editor.draft.addingGroup(named: "Later"), madeFrom: first)
        #expect(bench.editor.status == .changedElsewhere)
        bench.editor.apply(bench.editor.draft.addingGroup(named: "Later"), madeFrom: second)
        #expect(bench.editor.status == .notSaved(nil))
        try await quiet()
        #expect(bench.server.saves.count == 1)
    }

    @Test func aNewVisitForgetsOnlyThatAnEditWasSaved() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.settled()
        #expect(bench.editor.status == .saved)
        bench.editor.beginVisit()
        #expect(bench.editor.status == .none)

        let words = "a group is already called `Manga`"
        bench.server.state.modify { $0.fates = [.refused(words)] }
        bench.server.hold(.save)
        bench.edit { $0.addingGroup(named: "manga") }
        try await bench.arrived(saves: 2)
        bench.editor.beginVisit()
        #expect(bench.editor.status == .saving)
        bench.server.release(.save)
        try await bench.settled()
        bench.editor.beginVisit()
        #expect(bench.editor.status == .notSaved(words))

        bench.server.storeFromElsewhere([manga, library(comics)])
        bench.edit { $0.addingGroup(named: "Poems") }
        try await bench.settled()
        bench.editor.beginVisit()
        #expect(bench.editor.status == .changedElsewhere)
    }

    @Test func anAnswerThatOnlyGivesIDsKeepsAnEdit() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        bench.edit { $0.addingGroup(named: "Later") }
        let drawn = bench.editor.draft
        try await bench.settled()
        #expect(bench.editor.version == version)

        // Made from the rows as they were before the answer.
        let later = try drawn.key("Later")
        bench.editor.apply(drawn.moving(library: comics, toGroup: later), madeFrom: version)
        try await bench.settled()

        #expect(bench.editor.status == .saved)
        #expect(bench.server.saves.last?.items == [
            manga, ebooks, library(lightNovels), group(9, "Later", [comics]),
        ])
    }

    @Test func anEditThatChangesNothingIsNotSaved() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.edit { $0.moving(from: 0, to: 0) }
        #expect(bench.editor.status == .none)
        try await quiet()
        #expect(bench.server.saves.isEmpty)
    }

    @Test func aLibraryAddedOnTheServerJoinsTheRowsASaveLeaves() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let keys = bench.editor.draft.rows.map(\.id)
        bench.server.state.modify { $0.visible.insert(poetry) }

        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.settled()

        #expect(bench.editor.status == .saved)
        #expect(bench.editor.draft.items == bench.server.items)
        #expect(bench.editor.draft.items.last == library(poetry))
        #expect(bench.editor.draft.rows.map(\.id).starts(with: keys))
        #expect(bench.editor.version > version)
    }

    @Test func theGroupLimitIsTheContracts() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let count = bench.contract.saves.groupCount
        func names(_ draft: LibraryArrangementDraft) -> [String] {
            draft.rows.compactMap { row in
                if case .group(_, _, let name) = row { return name }
                return nil
            }
        }
        var draft = bench.editor.draft
        for number in names(draft).count..<count.limit - 1 {
            draft = draft.addingGroup(named: "\(number)")
        }
        #expect(LibraryGroupName.refusal("Later", among: names(draft)) == nil)
        draft = draft.addingGroup(named: "Later")
        #expect(LibraryGroupName.refusal("Poems", among: names(draft)) == count.answer)

        bench.editor.apply(draft, madeFrom: bench.editor.version)
        try await bench.settled()
        #expect(bench.editor.status == .saved)
        #expect(bench.editor.draft.items == bench.server.items)

        bench.edit { $0.addingGroup(named: "Poems") }
        try await bench.settled()
        #expect(bench.editor.status == .notSaved(count.answer))
    }

    // MARK: - Reads

    @Test func whatTheAppHasStoredIsNotStoredAgain() async throws {
        let bench = try Bench()
        let version = bench.editor.version
        await bench.editor.load()
        #expect(bench.editor.access == .editable)
        #expect(bench.editor.version == version)
        #expect(bench.kept.get().isEmpty)

        // The account loses a library, which makes no new revision.
        bench.server.state.modify {
            $0.visible.remove(raw)
            $0.arrangement.items = [group(7, "Manga", [volumes]), library(comics), ebooks, library(lightNovels)]
        }
        await bench.editor.load()
        #expect(bench.editor.draft.items == bench.server.items)
        #expect(bench.editor.version > version)
        #expect(bench.kept.get() == [bench.server.items])
    }

    @Test func aReadIsIgnoredWhileASaveIsOut() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.hold(.save)
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        bench.edit { $0.addingGroup(named: "Poems") }
        let drawn = bench.editor.draft

        await bench.editor.load()
        #expect(bench.editor.draft == drawn)
        #expect(bench.editor.status == .saving)
        bench.server.state.modify { $0.readFailure = 0 }
        await bench.editor.load()
        #expect(bench.editor.access == .editable)

        bench.server.release(.save)
        try await bench.settled()
        #expect(bench.editor.status == .saved)
        #expect(bench.server.items.suffix(2) == [group(9, "Later", []), group(10, "Poems", [])])
    }

    @Test func aReadOlderThanTheLastSaveIsIgnored() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.hold(.read)
        let read = Task { await bench.editor.load() }
        try await eventually("the read was never sent") { bench.server.state.get().reads == 2 }
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.settled()
        let version = bench.editor.version

        bench.server.release(.read)
        await read.value

        #expect(bench.editor.draft.items == bench.server.items)
        #expect(bench.editor.version == version)
        #expect(bench.editor.status == .saved)

        // Nor does a read made since, from a server that has gone back.
        let saved = bench.editor.draft
        bench.server.state.modify { $0.arrangement = bench.contract.saves.current }
        await bench.editor.load()
        #expect(bench.editor.draft == saved)
        #expect(bench.editor.version == version)
    }

    @Test func aReadBegunBeforeASaveDoesNotCloseTheEditorWhenItFails() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify { $0.readFailure = 0 }
        bench.server.hold(.read)
        let read = Task { await bench.editor.load() }
        try await eventually("the read was never sent") { bench.server.state.get().reads == 2 }
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.settled()

        bench.server.release(.read)
        await read.value

        #expect(bench.editor.access == .editable)
        #expect(bench.editor.status == .saved)
        #expect(bench.editor.draft.items == bench.server.items)
    }

    @Test func aSlowReadDoesNotOverruleALaterOne() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify { $0.readFailure = 500 }
        bench.server.hold(.read)
        let slow = Task { await bench.editor.load() }
        try await eventually("the read was never sent") { bench.server.state.get().reads == 2 }
        bench.server.state.modify { $0.readFailure = nil }
        bench.server.stopHolding(.read)
        await bench.editor.load()

        bench.server.release(.read)
        await slow.value

        #expect(bench.editor.access == .editable)
    }

    @Test(arguments: [
        (0, LibraryArrangementEditor.Access.offline),
        (404, .unsupported),
        (500, .failed("Taiyaku server returned HTTP 500.")),
        (401, .failed("Authentication failed. Please check your API key or credentials.")),
    ])
    func anEditorThatCannotReadShowsTheCacheAndLoadsAgain(
        failure: Int,
        access: LibraryArrangementEditor.Access
    ) async throws {
        let bench = try Bench()
        let withEmptyGroup = [manga, library(comics), group(9, "Later", [])]
        #expect(bench.editor.access == .loading)
        bench.server.state.modify { $0.readFailure = failure }
        // A refresh has stored another arrangement since the editor was made.
        bench.cached.set(withEmptyGroup)

        await bench.editor.load()
        #expect(bench.editor.access == access)
        #expect(bench.editor.draft.items == withEmptyGroup)
        bench.edit { $0.addingGroup(named: "Poems") }
        #expect(bench.editor.draft.items == withEmptyGroup)
        try await quiet()
        #expect(bench.server.saves.isEmpty)

        bench.server.state.modify { $0.readFailure = nil }
        await bench.editor.load()
        #expect(bench.editor.access == .editable)
        #expect(bench.editor.draft.items == bench.server.items)
    }

    @Test func aReadOutlivesTheScreenThatAskedForIt() async throws {
        let bench = try Bench()
        bench.server.hold(.read)
        let screen = Task { await bench.editor.load() }
        try await eventually("the read was never sent") { bench.server.state.get().reads == 1 }
        screen.cancel()
        bench.server.release(.read)
        await screen.value
        #expect(bench.editor.access == .editable)
    }

    // MARK: - The app's editor

    @Test func leavingTheEditorKeepsItsQueue() async throws {
        let app = try await App()
        app.server.hold(.save)
        do {
            let editor = await app.editor()
            editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
            editor.apply(
                editor.draft.moving(library: comics, toGroup: try editor.draft.key("Later")),
                madeFrom: editor.version
            )
        }
        app.server.release(.save)

        let editor = app.env.libraryArrangementEditor(for: app.source)
        try await eventually("the waiting edit was never saved") { editor.status == .saved }
        #expect(app.server.saves.count == 2)
        #expect(editor.draft.items == [manga, ebooks, library(lightNovels), group(9, "Later", [comics])])
        #expect(app.sidebar == [editor.draft.items])
    }

    enum AccountChange: CaseIterable, Sendable {
        case key, password, address, deletion

        var first: SourceCredentials {
            self == .password ? .basic(username: "reader", password: "old") : .apiKey("key-a")
        }
    }

    @Test(arguments: AccountChange.allCases)
    func aChangedAccountDiscardsTheEditor(_ change: AccountChange) async throws {
        let app = try await App(credentials: change.first)
        let old = await app.editor()
        app.server.hold(.save)
        old.apply(old.draft.addingGroup(named: "Later"), madeFrom: old.version)
        try await eventually("the save was never sent") { app.server.saves.count == 1 }
        old.apply(old.draft.addingGroup(named: "Poems"), madeFrom: old.version)

        let elsewhere = ArrangementServer(app.contract)
        switch change {
        case .key:
            try await app.replace(url: app.server.url, credentials: .apiKey("key-b"))
        case .password:
            try await app.replace(url: app.server.url, credentials: .basic(username: "reader", password: "new"))
        case .address:
            try await app.replace(url: elsewhere.url, credentials: change.first)
        case .deletion:
            try app.env.deleteSource(app.source)
        }
        let kept = app.sidebar
        #expect(old.draft.rows.isEmpty)
        #expect(old.access == .loading)
        #expect(app.env.libraryArrangementEditor(for: app.source) !== old)

        app.server.release(.save)
        try await eventually("the late answer never came") { app.server.state.get().answered[.save] == 1 }
        try await quiet()

        #expect(app.server.saves.count == 1)
        #expect(app.sidebar == kept)
        #expect(!app.env.taiyakuLibraryGroups.contains { $0.name == "Later" })
        #expect(old.draft.rows.isEmpty)
        #expect(old.status == .none)
        #expect(app.env.lastErrorMessage == nil)
        // It would ask with the credentials that were replaced.
        await old.load()
        #expect(app.server.state.get().reads == 1)
    }

    @Test func aDiscardedEditorIgnoresALateReadAndALostAnswer() async throws {
        let bench = try Bench()
        await bench.editor.load()
        bench.server.state.modify { $0.fates = [.lost(stored: true)] }
        bench.server.hold(.save)
        bench.edit { $0.addingGroup(named: "Later") }
        try await bench.arrived(saves: 1)
        bench.editor.discard()
        bench.server.release(.save)
        try await eventually("the answer was never lost") { bench.server.state.get().answered[.save] == 1 }
        try await quiet()
        #expect(bench.editor.status == .none)
        #expect(bench.server.state.get().reads == 1)

        let reading = try Bench()
        reading.server.hold(.read)
        let read = Task { await reading.editor.load() }
        try await eventually("the read was never sent") { reading.server.state.get().reads == 1 }
        reading.editor.discard()
        reading.server.release(.read)
        await read.value
        #expect(reading.editor.access == .loading)
        #expect(reading.editor.draft.rows.isEmpty)
    }

    @Test func anEditDiscardedInItsOwnTurnIsNotSent() async throws {
        let bench = try Bench()
        await bench.editor.load()

        bench.edit { $0.addingGroup(named: "Later") }
        bench.editor.discard()
        try await quiet()

        #expect(bench.server.saves.isEmpty)
        #expect(bench.editor.status == .none)
    }

    @Test func aSignInThatCouldNotBeReadIsReadAgainAtTheNextLoad() async throws {
        let keychain = LockableKeychain()
        let app = try await App(keychain: keychain)
        let signIn = SourceCredentials.apiKey("key-a").authorizationHeaderValue
        app.server.state.modify { $0.authorization = signIn }
        // The app forgets the sign-in it had read.
        keychain.isLocked.set(true)
        app.env.reloadFromStore()

        let editor = await app.editor()
        #expect(editor.access != .editable)
        keychain.isLocked.set(false)
        await editor.load()
        #expect(editor.access == .editable)

        // A load that is ignored must not leave the queue without the sign-in.
        app.server.hold(.save)
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        try await eventually("the save was never sent") { app.server.saves.count == 1 }
        editor.apply(editor.draft.addingGroup(named: "Poems"), madeFrom: editor.version)
        keychain.isLocked.set(true)
        app.env.reloadFromStore()
        await editor.load()
        app.server.release(.save)
        try await app.settled(editor)

        #expect(editor.status == .saved)
        #expect(app.server.saves.count == 2)
    }

    @Test func aSourceThatIsNotSavedKeepsItsEditor() async throws {
        let app = try await App()
        let editor = await app.editor()
        try await app.env.database.dbQueue.write { db in
            try db.execute(sql: """
            CREATE TRIGGER refuse_group_delete BEFORE DELETE ON taiyaku_library_groups
            BEGIN SELECT RAISE(ABORT, 'refused'); END
            """)
        }
        await #expect(throws: (any Error).self) {
            try await app.replace(url: app.server.url, credentials: .apiKey("key-b"))
        }
        #expect(app.env.libraryArrangementEditor(for: app.source) === editor)
        #expect(editor.access == .editable)
    }

    @Test func aRenamedSourceKeepsItsEditor() async throws {
        let app = try await App()
        let editor = await app.editor()
        let mayStoreSeries = app.env.libraryArrangements.currentSeriesCheck(forSourceID: app.source.id)
        _ = try await app.env.saveSource(
            existingID: app.source.id,
            kind: .taiyaku,
            name: "Upstairs",
            baseURL: app.server.url,
            sourceCredentials: nil,
            replaceCredentials: false
        )
        #expect(app.env.libraryArrangementEditor(for: app.source) === editor)
        #expect(mayStoreSeries())
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        try await app.settled(editor)
        #expect(editor.status == .saved)
    }

    @Test func aSaveRedrawsTheSidebar() async throws {
        let app = try await App()
        #expect(app.sidebar == [app.contract.saves.current.items])
        let editor = await app.editor()
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Later")),
            madeFrom: editor.version
        )
        try await app.settled(editor)

        #expect(app.sidebar == [[manga, ebooks, library(lightNovels), group(9, "Later", [comics])]])
        // A second launch reads the same.
        #expect(try app.env.catalogStore.fetchTaiyakuLibraryGroups().map(\.name) == ["Manga", "Ebooks", "Later"])
        try await eventually("the new group never got its series") {
            try app.titles(inGroup: 9) == ["comics Series"]
        }
    }

    @Test func aConflictAndANewerReadRedrawTheSidebar() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.storeFromElsewhere([ebooks, manga, library(comics), library(lightNovels)])
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        try await app.settled(editor)
        #expect(editor.status == .changedElsewhere)
        #expect(app.sidebar == [app.server.items])

        app.server.storeFromElsewhere([library(comics), manga, ebooks, library(lightNovels)])
        await editor.load()
        #expect(app.sidebar == [app.server.items])
    }

    @Test func onlyChangedGroupsAreFetchedAgain() async throws {
        let app = try await App()
        let editor = await app.editor()
        // Neither a name nor an order changes what a group lists.
        editor.apply(
            editor.draft.renamingGroup(try editor.draft.key("Manga"), to: "Comics"), madeFrom: editor.version
        )
        editor.apply(
            editor.draft.stepping(.group(try editor.draft.key("Ebooks")), by: -1), madeFrom: editor.version
        )
        editor.apply(
            editor.draft.moving(library: volumes, toGroup: try editor.draft.key("Comics")), madeFrom: editor.version
        )
        try await app.settled(editor)
        #expect(app.sidebar == [[group(7, "Comics", [raw, volumes]), ebooks, library(comics), library(lightNovels)]])

        editor.apply(
            editor.draft.moving(library: lightNovels, toGroup: try editor.draft.key("Ebooks")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        try await eventually("the changed group never got its series") {
            try app.titles(inGroup: 8) == ["Literature Series", "Light Novels Series"]
        }
        #expect(app.server.state.get().groupGrids == [8])
    }

    @Test func aGroupLeftWithoutLibrariesIsStoredEmptyWithoutAsking() async throws {
        let app = try await App()
        #expect(try app.titles(inGroup: 8) == ["Literature Series"])
        let editor = await app.editor()
        editor.apply(editor.draft.moving(library: literature, toGroup: nil), madeFrom: editor.version)
        try await app.settled(editor)
        try await eventually("the group kept its series") { try app.titles(inGroup: 8).isEmpty }
        #expect(app.server.state.get().groupGrids.isEmpty)
    }

    @Test func anOlderRefreshKeepsTheSavedArrangement() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.hold(.status)
        let refresh = Task { try await app.env.refreshSource(app.source) }
        try await eventually("the refresh never began") { app.server.state.get().statuses == 2 }
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Later")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        try await eventually("the new group never got its series") {
            try app.titles(inGroup: 9) == ["comics Series"]
        }

        app.server.release(.status)
        try await refresh.value

        #expect(app.sidebar == [app.server.items])
        #expect(try app.titles(inGroup: 9) == ["comics Series"])

        // One that asks after the save stores what it gets.
        app.server.storeFromElsewhere([library(comics), manga, ebooks, library(lightNovels)])
        try await app.env.refreshSource(app.source)
        #expect(app.sidebar == [app.server.items])
    }

    @Test func aFailedGridLeavesTheSaveAndIsFetchedWithTheNext() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.state.modify { $0.gridsFail = true }
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        try await quiet()
        #expect(editor.status == .saved)
        #expect(app.sidebar == [app.server.items])
        #expect(app.env.lastErrorMessage == nil)
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series"])

        app.server.state.modify { $0.gridsFail = false }
        editor.apply(
            editor.draft.moving(library: lightNovels, toGroup: try editor.draft.key("Ebooks")),
            madeFrom: editor.version
        )
        try await eventually("the first group was forgotten") {
            try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series", "comics Series"]
        }
        #expect(try app.titles(inGroup: 8) == ["Literature Series", "Light Novels Series"])
    }

    @Test func aRefreshBringsWhatAFailedGridLeft() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.state.modify { $0.gridsFail = true }
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        app.server.state.modify { $0.gridsFail = false }
        try await app.env.refreshSource(app.source)
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series", "comics Series"])
        app.server.state.modify { $0.groupGrids = [] }

        editor.apply(
            editor.draft.moving(library: lightNovels, toGroup: try editor.draft.key("Ebooks")),
            madeFrom: editor.version
        )
        try await eventually("the changed group never got its series") {
            try app.titles(inGroup: 8) == ["Literature Series", "Light Novels Series"]
        }
        #expect(app.server.state.get().groupGrids == [8])
    }

    /// A refresh from before the save leaves the groups alone, so to wait for it would bring them nothing.
    @Test func aPullAfterASaveDoesNotWaitForAnOlderRefresh() async throws {
        let app = try await App()
        app.env.longestPull = .seconds(60)
        app.env.selectedLibraryScope = .taiyakuGroup(sourceID: app.source.id, groupID: app.groupID(7))
        let editor = await app.editor()
        app.server.hold(.status)
        let first = RefreshUnderWay { await app.env.refreshCurrentScopeForPull() }
        try await eventually("the refresh never began") {
            app.server.state.get().statuses == 2 && app.server.state.get().answered[.grid] == 1
        }
        app.server.stopHolding(.status)
        app.server.state.modify { $0.gridsFail = true }
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        app.server.state.modify { $0.gridsFail = false }

        let second = RefreshUnderWay { await app.env.refreshCurrentScopeForPull() }
        try await second.end().get()

        #expect(first.result == nil)
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series", "comics Series"])
        app.server.release(.status)
        try await first.end().get()
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series", "comics Series"])
    }

    @Test func aFetchThatALaterSaveOvertookIsNotStored() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        // The next answers fail, so that only the overtaken one could store anything.
        app.server.state.modify { $0.gridsFail = true }
        editor.apply(editor.draft.moving(library: comics, toGroup: nil), madeFrom: editor.version)
        try await app.settled(editor)
        try await eventually("the later grid was never asked for") { app.server.state.get().groupGrids.count == 2 }

        app.server.release(.grid)
        try await eventually("the grids were never answered") {
            app.server.state.get().held.isEmpty && app.server.state.get().answered[.grid, default: 0] >= 2
        }
        try await quiet()
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series"])
    }

    @Test(arguments: [false, true])
    func aFetchThatARefreshOvertookIsNotStored(underANewAccount: Bool) async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        app.server.stopHolding(.grid)
        app.server.storeFromElsewhere([
            group(7, "Manga", [volumes]), ebooks, library(raw), library(comics), library(lightNovels),
        ])
        if underANewAccount {
            try await app.replace(url: app.server.url, credentials: .apiKey("key-b"))
        }
        try await app.env.refreshSource(app.source)
        #expect(try app.titles(inGroup: 7) == ["Volumes Series"])
        let answered = app.server.state.get().answered[.grid, default: 0]

        app.server.release(.grid)
        try await eventually("the late grid never came") {
            app.server.state.get().answered[.grid, default: 0] == answered + 1
        }
        try await quiet()
        #expect(try app.titles(inGroup: 7) == ["Volumes Series"])
    }

    /// The same user keeps the groups, and no refresh has stored their series yet.
    @Test func aFetchFromBeforeAChangedPasswordIsNotStored() async throws {
        let app = try await App(credentials: .basic(username: "reader", password: "old"))
        let editor = await app.editor()
        app.server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        try await app.replace(url: app.server.url, credentials: .basic(username: "reader", password: "new"))
        #expect(app.sidebar == [app.server.items])

        app.server.release(.grid)
        try await eventually("the late grid never came") { app.server.state.get().answered[.grid] == 1 }
        try await quiet()
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series"])
    }

    /// The app stores the changed source only after such a write has ended, and the write asks once more before that.
    @Test(arguments: [AccountChange.key, .password])
    func aFetchBeingStoredWhileTheAccountChangesIsNotKept(_ change: AccountChange) async throws {
        let app = try await App(credentials: change.first)
        let editor = await app.editor()
        app.server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        // Only the grid can bring it back.
        try await app.env.database.dbQueue.write { db in
            try db.execute(sql: "DELETE FROM series WHERE title = 'comics Series'")
        }
        let hasBegun = try await app.holdGroupSeries(
            while: app.env.libraryArrangements.currentSeriesCheck(forSourceID: app.source.id)
        )

        app.server.release(.grid)
        try await eventually("the grid was never stored") { hasBegun.get() }
        switch change {
        case .password:
            try await app.replace(url: app.server.url, credentials: .basic(username: "reader", password: "new"))
        default:
            try await app.replace(url: app.server.url, credentials: .apiKey("key-b"))
        }

        #expect(try !app.env.catalogStore.fetchSeries().contains { $0.title == "comics Series" })
    }

    @Test func aFetchLeavesWhatARefreshHasCommitted() async throws {
        let app = try await App()
        let server = app.server
        let editor = await app.editor()
        server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { server.state.get().groupGrids == [7] }
        server.stopHolding(.grid)
        server.storeFromElsewhere([
            group(7, "Manga", [volumes]), ebooks, library(raw), library(comics), library(lightNovels),
        ])
        // Holds the refresh in its transaction, so that the grid comes before the app hears of the commit.
        let isHeld = AppUITestBox(true)
        let hasBegun = try await app.holdGroupSeries { isHeld.get() }
        let refresh = Task { try await app.env.refreshSource(app.source) }
        try await eventually("the refresh never stored a group") { hasBegun.get() }
        let answered = server.state.get().answered[.grid, default: 0]
        // Not on the main actor, which the app can hold while it waits for the store.
        let letGo = Task.detached {
            while server.state.get().answered[.grid, default: 0] == answered {
                try await Task.sleep(for: .milliseconds(5))
            }
            try await quiet()
            isHeld.set(false)
        }

        server.release(.grid)
        try await letGo.value
        try await refresh.value
        try await quiet()

        #expect(try app.titles(inGroup: 7) == ["Volumes Series"])
    }

    @Test func aRefreshFromBeforeASaveDoesNotStopItsFetch() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.hold(.status)
        let refresh = Task { try await app.env.refreshSource(app.source) }
        // Its grid of all libraries is answered too, or the hold below would keep it.
        try await eventually("the refresh never began") {
            app.server.state.get().statuses == 2 && app.server.state.get().answered[.grid] == 1
        }
        app.server.hold(.grid)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the grid was never asked for") { app.server.state.get().groupGrids == [7] }
        app.server.stopHolding(.grid)

        app.server.release(.status)
        try await refresh.value
        #expect(try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series"])

        app.server.release(.grid)
        try await eventually("the group never got its series") {
            try app.titles(inGroup: 7) == ["Volumes Series", "Raw Series", "comics Series"]
        }
    }

    @Test func aFetchedGroupsTileCountsUnsentReadingAndNoOtherTileDoes() async throws {
        let app = try await App()
        let env = app.env
        let series = app.seriesID(comics)
        // Stored before the server counted two volumes as read elsewhere.
        try env.catalogStore.upsertSeriesDetail(
            sourceID: app.source.id,
            series: try #require(env.series.first { $0.id == series }),
            volumes: (1...3).map { number in
                Volume(
                    id: TaiyakuClient.volumeID(sourceID: app.source.id, slug: "comics-\(number)"),
                    sourceID: app.source.id,
                    seriesID: series,
                    title: "comics \(number)",
                    serverReadState: .unread
                )
            },
            taiyakuLibraryID: TaiyakuClient.libraryID(sourceID: app.source.id, remoteID: comics)
        )
        app.server.state.modify { $0.unread[comics] = 1 }
        try await env.refreshSource(app.source)
        try env.progressStore.saveProgress(
            ReadingProgress(
                volumeID: TaiyakuClient.volumeID(sourceID: app.source.id, slug: "comics-1"),
                editionKey: "raw", pageIndex: 11, totalPages: 12, isCompleted: true, updatedAt: Date()
            ),
            needsSync: true
        )
        func unread(_ scope: LibraryScope) -> Int? {
            env.scopedSeries(for: scope).first { $0.id == series }?.unreadCount
        }

        let editor = await app.editor()
        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        editor.apply(
            editor.draft.moving(library: comics, toGroup: try editor.draft.key("Later")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        let later = LibraryScope.taiyakuGroup(sourceID: app.source.id, groupID: app.groupID(9))
        try await eventually("the tile never counted the reading here") { unread(later) == 2 }
        #expect(unread(.all) == 1)
    }

    @Test func aBookOnlyTheGroupListsWaitsForARefresh() async throws {
        let app = try await App()
        app.server.state.modify { $0.book = "book" }
        let editor = await app.editor()
        editor.apply(
            editor.draft.moving(library: volumes, toGroup: try editor.draft.key("Ebooks")),
            madeFrom: editor.version
        )
        try await app.settled(editor)
        try await eventually("the group never got its series") {
            try app.titles(inGroup: 8).contains("Volumes Series")
        }
        #expect(try app.titles(inGroup: 8) == ["Literature Series", "Volumes Series"])
        #expect(!app.env.series.contains { $0.title == "Book" })

        try await app.env.refreshSource(app.source)
        #expect(try app.titles(inGroup: 8) == ["Literature Series", "Volumes Series", "Book"])

        // The store has its volume now, so the next fetch may list it.
        editor.apply(
            editor.draft.moving(library: volumes, toGroup: try editor.draft.key("Manga")),
            madeFrom: editor.version
        )
        try await eventually("the book did not follow its library") {
            try app.titles(inGroup: 7) == ["Raw Series", "Volumes Series", "Book"]
        }
    }

    @Test func aLibraryTheAppLacksAsksForOneRefresh() async throws {
        let app = try await App()
        let editor = await app.editor()
        app.server.state.modify { $0.visible.insert(poetry) }
        let statuses = app.server.state.get().statuses

        editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        try await app.settled(editor)
        #expect(editor.draft.items.last == library(poetry))
        try await eventually("the library never got its name") {
            app.env.taiyakuLibraries(for: app.source.id).contains { $0.name == "Poetry" }
        }
        #expect(app.env.taiyakuLibraries(for: app.source.id).max { $0.sortOrder < $1.sortOrder }?.name == "Poetry")

        // Nothing is missing now.
        editor.apply(editor.draft.moving(library: poetry, toGroup: try editor.draft.key("Later")), madeFrom: editor.version)
        try await app.settled(editor)
        try await quiet()
        #expect(app.server.state.get().statuses == statuses + 1)
    }

    // MARK: - What the screen draws

    @Test func theRowIsShownOnlyWithATaiyakuServer() async throws {
        let defaults = EphemeralUserDefaults(prefix: "taiyaku.test.arranging")
        let env = AppEnvironment(
            database: try DatabaseManager.inMemory(),
            credentials: InMemoryCredentialProvider(),
            userDefaults: defaults.defaults,
            urlSession: session()
        )
        #expect(!ArrangeLibrariesSnapshot.isOffered(in: env))

        let opds = Source(id: "opds", kind: .opds, name: "Shelf", baseURL: URL(string: "https://opds.example/")!)
        try env.catalogStore.upsertSources([opds])
        env.reloadFromStore()
        #expect(env.sources.contains(opds))
        #expect(!ArrangeLibrariesSnapshot.isOffered(in: env))
        #expect(ArrangeLibrariesSnapshot.build(environment: env).servers.isEmpty)

        let home = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://home.example/")!)
        try env.catalogStore.upsertSources([home])
        env.reloadFromStore()
        #expect(ArrangeLibrariesSnapshot.isOffered(in: env))
        #expect(ArrangeLibrariesSnapshot.build(environment: env).servers.map(\.source) == [home])
    }

    @Test func eachServerHasItsSection() async throws {
        let app = try await App()
        let home = await app.editor()
        let alone = try #require(app.screen.first)
        #expect(app.screen.count == 1)
        #expect(alone.heading == nil)

        let office = ArrangementServer(app.contract)
        office.storeFromElsewhere([library(comics), group(7, "Shelf", [raw])])
        office.state.modify { $0.visible = [comics, raw] }
        try await app.add(office, named: "Office")

        let servers = Dictionary(app.screen.map { ($0.heading, $0) }, uniquingKeysWith: { first, _ in first })
        #expect(servers.count == 2)
        let first = try #require(servers["Home"])
        let second = try #require(servers["Office"])
        #expect(first.editor === home)
        #expect(first.draft.items == app.server.items)
        #expect(second.draft.items == office.items)
        #expect(first.libraryNames[volumes] == "Volumes")
        #expect(second.libraryNames == [comics: "comics", raw: "Raw"])

        // An edit of one leaves the other alone, though their groups share an id.
        second.editor.apply(second.draft.addingGroup(named: "Later"), madeFrom: second.version)
        #expect(app.screen.first { $0.heading == "Office" }?.draft.groups(besides: nil).map(\.name) == ["Shelf", "Later"])
        #expect(app.screen.first { $0.heading == "Home" }?.draft == first.draft)
        try await app.settled(second.editor)
    }

    @Test func anOfflineServerIsReadOnly() async throws {
        let app = try await App()
        let waiting = try #require(app.screen.first)
        #expect(!waiting.isEditable)
        #expect(waiting.offersNewGroup)
        #expect(waiting.access.sentence == "The order and groups of this account's libraries, here and on the web.")

        app.server.state.modify { $0.readFailure = 0 }
        let editor = await app.editor()
        let offline = try #require(app.screen.first)
        #expect(!offline.isEditable)
        #expect(!offline.offersNewGroup)
        #expect(offline.access.sentence == "This server can't be reached, so its libraries can't be arranged now.")
        #expect(offline.draft.items == app.contract.saves.current.items)

        app.server.state.modify { $0.readFailure = nil }
        await editor.load()
        let back = try #require(app.screen.first)
        #expect(back.isEditable)
        #expect(back.offersNewGroup)
        #expect(back.access.sentence == waiting.access.sentence)
    }

    @Test(arguments: [
        (404, "This server is too old to arrange libraries. Update it first."),
        (500, "The arrangement was not loaded: Taiyaku server returned HTTP 500."),
    ])
    func anOldServerSaysSo(failure: Int, sentence: String) async throws {
        let app = try await App()
        app.server.state.modify { $0.readFailure = failure }
        _ = await app.editor()
        let server = try #require(app.screen.first)
        #expect(!server.isEditable)
        #expect(!server.offersNewGroup)
        #expect(server.access.sentence == sentence)
        #expect(server.draft.items == app.contract.saves.current.items)
    }

    @Test func everySaveSaysHowItWent() {
        let sentences: [(LibraryArrangementEditor.Status, String?)] = [
            (.none, nil),
            (.saving, "Saving…"),
            (.saved, "Saved."),
            (.changedElsewhere, "These libraries were changed elsewhere, so this shows them as they are now."),
            (.notSaved(nil), "This change was not saved."),
            (.notSaved("an arrangement holds at most 1000 groups"),
             "This change was not saved: an arrangement holds at most 1000 groups."),
        ]
        for (status, sentence) in sentences {
            #expect(status.sentence == sentence)
        }
        #expect(Set(LibraryArrangementEditor.Status.fixedSentences) == Set(sentences.dropLast().compactMap(\.1)))
    }

    @Test func theFixedSentencesAreThoseOfEachAccess() {
        let fixed: [LibraryArrangementEditor.Access] = [.loading, .editable, .offline, .unsupported]
        #expect(Set(LibraryArrangementEditor.Access.fixedSentences) == Set(fixed.map(\.sentence)))
    }

    @Test func theScreenShowsTheStatusThatChangedLast() async throws {
        let app = try await App()
        let home = await app.editor()
        let fixed = LibraryArrangementEditor.Status.fixedSentences
        #expect(app.snapshot.statusSentence == nil)
        home.apply(home.draft.addingGroup(named: "Later"), madeFrom: home.version)
        // The only server is not named.
        #expect(app.snapshot.statusSentence == "Saving…")
        try await app.settled(home)
        #expect(app.snapshot.statusSentence == "Saved.")
        #expect(app.snapshot.announcements(since: []) == ["Saved."])
        #expect(app.snapshot.fixedStatusSentences == fixed)

        let server = ArrangementServer(app.contract)
        let office = try await app.add(server, named: "Office")
        #expect(app.snapshot.statusSentence == "Home: Saved.")
        #expect(Set(app.snapshot.fixedStatusSentences) == Set(fixed.flatMap { ["Home: \($0)", "Office: \($0)"] }))
        for (editor, name) in [(office, "Office"), (home, "Home")] {
            editor.apply(editor.draft.addingGroup(named: "Poems"), madeFrom: editor.version)
            #expect(app.snapshot.statusSentence == "\(name): Saving…")
            try await app.settled(editor)
            #expect(app.snapshot.statusSentence == "\(name): Saved.")
        }
        // Nothing to say is no status to show.
        home.beginVisit()
        #expect(app.snapshot.statusSentence == "Office: Saved.")

        // The last time each has the status it had, for another edit.
        for (editor, name) in [(office, "Office"), (home, "Home"), (office, "Office"), (home, "Home")] {
            // An edit of rows from before those drawn.
            editor.apply(nil, madeFrom: -1)
            #expect(app.snapshot.statusSentence == "\(name): \(Self.changedElsewhere)")
        }
        #expect(server.saves.count == 1)
    }

    private static let changedElsewhere =
        "These libraries were changed elsewhere, so this shows them as they are now."

    /// The screen lists the two servers in one order, so each is once the one whose edits are lost.
    @Test(arguments: [("Home", "Office"), ("Office", "Home")])
    func aLostEditIsToldUntilTheNextOnItsServer(name: String, otherName: String) async throws {
        let app = try await App()
        let second = ArrangementServer(app.contract)
        let servers = ["Home": app.server, "Office": second]
        let editors = ["Home": await app.editor(), "Office": try await app.add(second, named: "Office")]
        let (server, editor) = (try #require(servers[name]), try #require(editors[name]))
        let (otherServer, other) = (try #require(servers[otherName]), try #require(editors[otherName]))
        func addGroup(_ group: String, to editor: LibraryArrangementEditor) {
            editor.apply(editor.draft.addingGroup(named: group), madeFrom: editor.version)
        }

        let limit = "an arrangement holds at most 1000 groups"
        for (fate, sentence) in [
            (nil, Self.changedElsewhere),
            (.failed(stored: false), "This change was not saved."),
            (.refused(limit), "This change was not saved: \(limit)."),
        ] as [(ArrangementServer.Fate?, String)] {
            let told = "\(name): \(sentence)"
            // The other server's save is out when the edit is lost, and lands after it.
            otherServer.hold(.save)
            addGroup("During \(sentence)", to: other)
            if let fate {
                server.state.modify { $0.fates = [fate] }
            } else {
                server.storeFromElsewhere(server.items)
            }
            addGroup("Lost", to: editor)
            try await app.settled(editor)
            #expect(app.snapshot.statusSentence == told)
            otherServer.release(.save)
            try await app.settled(other)
            #expect(other.status == .saved)
            #expect(app.snapshot.statusSentence == told)

            addGroup("After \(sentence)", to: other)
            #expect(other.status == .saving)
            #expect(app.snapshot.statusSentence == told)
            try await app.settled(other)
            #expect(other.status == .saved)
            #expect(app.snapshot.statusSentence == told)

            addGroup("Next \(sentence)", to: editor)
            #expect(app.snapshot.statusSentence == "\(name): Saving…")
            try await app.settled(editor)
            #expect(app.snapshot.statusSentence == "\(name): Saved.")
        }
    }

    @Test func everyServersStatusIsAnnounced() async throws {
        let app = try await App()
        let home = await app.editor()
        let server = ArrangementServer(app.contract)
        let office = try await app.add(server, named: "Office")
        let limit = "an arrangement holds at most 1000 groups"
        server.state.modify { $0.fates = [.refused(limit)] }
        for held in [app.server, server] { held.hold(.save) }
        var earlier = app.screen.map(\.statusSetAt)

        for editor in [home, office] {
            editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
        }
        #expect(app.screen.map(\.status) == [.saving, .saving])
        #expect(app.snapshot.announcements(since: earlier).isEmpty)

        earlier = app.screen.map(\.statusSetAt)
        for held in [app.server, server] { held.release(.save) }
        for editor in [home, office] { try await app.settled(editor) }
        #expect(Set(app.snapshot.announcements(since: earlier)) == [
            "Home: Saved.", "Office: This change was not saved: \(limit).",
        ])

        earlier = app.screen.map(\.statusSetAt)
        #expect(app.snapshot.announcements(since: earlier).isEmpty)
        office.beginVisit()
        home.beginVisit()
        #expect(app.snapshot.announcements(since: earlier).isEmpty)
    }

    @Test func aNameCannotBeSavedWhileItsServerIsAway() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let new = GroupNaming(editor: bench.editor, version: bench.editor.version, group: nil)
        let manga = try #require(bench.editor.draft.groups(besides: nil).first)
        let rename = GroupNaming(editor: bench.editor, version: bench.editor.version, group: manga)
        #expect(new.canSave("Later"))
        #expect(!new.canSave("manga"))
        #expect(new.refusal(of: "manga") == "a group is already called `Manga`")
        #expect(rename.canSave("manga"))

        bench.server.state.modify { $0.readFailure = 0 }
        await bench.editor.load()
        #expect(!new.canSave("Later"))
        #expect(!rename.canSave("manga"))
        // The name is not at fault.
        #expect(new.refusal(of: "Later") == nil)

        bench.server.state.modify { $0.readFailure = nil }
        await bench.editor.load()
        #expect(new.canSave("Later"))
    }

    @Test func aNameIsRefusedOnlyAfterItsFieldChanges() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let new = GroupNaming(editor: bench.editor, version: bench.editor.version, group: nil)
        var field = GroupNameField(text: "")
        #expect(new.refusalShown(under: field) == nil)
        #expect(!new.canSave(field.text))
        field.text = ""
        #expect(new.refusalShown(under: field) == nil)
        field.text = "manga"
        #expect(new.refusalShown(under: field) == "a group is already called `Manga`")
        field.text = "Later"
        #expect(new.refusalShown(under: field) == nil)
        field.text = ""
        #expect(new.refusalShown(under: field) == "a group needs a name")

        let old = try #require(bench.editor.draft.groups(besides: nil).first)
        let rename = GroupNaming(editor: bench.editor, version: bench.editor.version, group: old)
        // Another device gives the name to a new group.
        bench.server.storeFromElsewhere([
            group(9, "Manga", [volumes]), group(7, "Comics", [raw]), ebooks, library(comics),
        ])
        await bench.editor.load()
        field = GroupNameField(text: old.name)
        #expect(rename.refusalShown(under: field) == nil)
        #expect(!rename.canSave(field.text))
        field.text = "Mang"
        #expect(rename.refusalShown(under: field) == nil)
        field.text = "Manga"
        #expect(rename.refusalShown(under: field) == "a group is already called `Manga`")
    }

    @Test func aLibraryTheAppHasNotStoredKeepsItsRow() async throws {
        let app = try await App()
        app.server.state.modify { $0.visible.insert(poetry) }
        app.server.storeFromElsewhere(app.server.items + [library(poetry)])
        app.server.hold(.status)
        _ = await app.editor()

        let server = try #require(app.screen.first)
        #expect(server.draft.rows.last == .library(id: poetry, groupKey: nil))
        #expect(server.libraryNames[poetry] == nil)
        app.server.release(.status)
        try await eventually("its name never came") { app.screen.first?.libraryNames[poetry] == "Poetry" }
    }

    @Test func aRenameOfAGroupSinceDeletedSaysSo() async throws {
        let bench = try Bench()
        await bench.editor.load()
        let version = bench.editor.version
        let key = try bench.editor.draft.key("Manga")
        bench.server.storeFromElsewhere([
            library(volumes), library(raw), ebooks, library(lightNovels), library(comics),
        ])
        await bench.editor.load()

        bench.editor.apply(bench.editor.draft.renamingGroup(key, to: "Comics"), madeFrom: version)

        #expect(bench.editor.status == .changedElsewhere)
        try await quiet()
        #expect(bench.server.saves.isEmpty)
    }
}

#if canImport(UIKit)
/// Within what a row's place is rounded by.
private func isNear(_ one: CGFloat, _ other: CGFloat) -> Bool {
    abs(one - other) < 1.1
}

/// The screen's list, which only UIKit builds.
@MainActor
struct ArrangeLibrariesListTests {
    @Test func aDropMovesItsRowInTheDraft() async throws {
        let screen = try await Screen()
        defer { screen.close() }

        try screen.lift("comics")
        try await screen.hold(over: "Raw")
        try await screen.drop()

        let moved = [group(7, "Manga", [volumes, comics, raw]), ebooks, library(lightNovels)]
        #expect(screen.editor.draft.items == moved)
        #expect(screen.names == ["Manga", "Volumes", "comics", "Raw", "Ebooks", "Literature", "Light Novels"])
        try await screen.app.settled(screen.editor)
        #expect(screen.app.server.items == moved)
    }

    /// Another device's rows are a new version, and both that and the rows noted at the touch stop the drop.
    @Test(arguments: ["Volumes", "Manga"])
    func aDropTheCancelDidNotEndChangesNothingAmongRowsFromElsewhere(of row: String) async throws {
        try await expectNothingOfADrop(of: row, leaving: .changedElsewhere) { app, editor in
            app.server.storeFromElsewhere(app.server.items + [group(9, "Later", [])])
            await editor.load()
        }
    }

    /// An edit made here keeps the version, so that only the rows noted at the touch stop the drop.
    @Test(arguments: ["Volumes", "Manga"])
    func aDropTheCancelDidNotEndChangesNothingAfterAnEditMadeHere(of row: String) async throws {
        try await expectNothingOfADrop(of: row, leaving: .saved) { app, editor in
            editor.apply(editor.draft.addingGroup(named: "Later"), madeFrom: editor.version)
            try await app.settled(editor)
        }
    }

    @Test func aHeldGroupTakesItsLibrariesAlong() async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let place = try screen.frame("Manga")
        let top = place.minY
        let height = try screen.frame("comics").minY - top

        try screen.lift("Manga")
        // Past the middle of comics and not of Ebooks.
        try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + screen.frame("comics").height))

        #expect(isNear(try screen.frame("Volumes").minY, try screen.frame("Manga").maxY))
        #expect(isNear(try screen.frame("Raw").minY, try screen.frame("Volumes").maxY))
        #expect(isNear(try screen.frame("comics").minY, top), "the rows after the group have not closed up")
        let gap = try screen.frame("Ebooks").minY - screen.frame("comics").maxY
        #expect(isNear(gap, height), "the gap is not as tall as the group")
        let line = try screen.frame("Manga").maxY
        #expect(screen.lines.contains { isNear($0, line) }, "no line under the group's name")
        try await screen.drop()
    }

    @Test(arguments: [UIUserInterfaceStyle.light, .dark])
    func aHeldGroupHasTheGroundOfTheOtherRows(in style: UIUserInterfaceStyle) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let traits = UITraitCollection(userInterfaceStyle: style)
        try await screen.setStyle(style)

        try screen.lift("Manga")
        try await Screen.settle()

        let expected = UIColor.secondarySystemGroupedBackground.resolvedColor(with: traits)
        #expect(try #require(screen.card).shape.fillColor == expected.cgColor)
        screen.list.cancelInteractiveMovement()
    }

    /// UIKit gives a held row the corners of the place its gap is at, and they jump as it leaves the first one.
    @Test(arguments: ["Manga", "comics"])
    func aHeldRowsCornersAreRoundWhereverItsGapIs(of row: String) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let other = row == "Manga" ? "comics" : "Manga"
        let isGroup = row == "Manga"
        let first = try screen.frame("Manga")

        try screen.lift(row)
        let card = try #require(screen.card)
        #expect(card.shape.animation(forKey: "path") != nil, "the corners change in one frame at the lift")
        #expect(card.shape.shadowOpacity == 0.2, "the held row has no shadow")
        for name in [other, "Ebooks", "Manga", "comics"] where name != row {
            try await screen.hold(over: name)
            #expect(screen.card === card)
            #expect(card.corners == .allCorners)
            #expect(isNear(card.frame.minY, try screen.frame(row).minY))
            #expect(try screen.ground(of: row) == .clear, "the row has a ground of its own, with UIKit's corners")
            if isGroup { #expect(try screen.ground(of: "Volumes") == .clear) }
        }
        try await screen.hold(at: CGPoint(x: first.midX, y: first.minY - 10))
        screen.list.endInteractiveMovement()

        let corners = card.corners
        #expect(corners == [.topLeft, .topRight], "the corners \(corners.rawValue) are not those of the first place")
        #expect(card.shape.animation(forKey: "path") != nil, "the corners change in one frame at the drop")
        #expect(card.shape.shadowOpacity == 0, "the shadow does not go on the way down")
        #expect(card.shape.animation(forKey: "shadowOpacity") != nil, "the shadow goes in one frame")
        let held = try screen.cell(row)
        #expect(held.layer.zPosition > card.layer.zPosition, "the card covers the row on its way")
        try await eventually("The card is still there") { screen.card == nil }
        #expect(screen.names.first == row)
        #expect(try screen.ground(of: row) != .clear, "the row has no ground")
        #expect(try screen.ground(of: "Volumes") != .clear, "a carried row has no ground")
    }

    @Test(arguments: ["Manga", "comics"])
    func aRowThatCountsAsHeldOnlyAfterTheLiftHasItsCardFromThenOn(of row: String) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let list = screen.list
        let place = try screen.frame(row)

        let own: AnyClass = try #require(object_setClass(list, ListWithoutHeldRow.self))
        try screen.lift(row)
        try await Screen.settle()
        #expect(screen.card == nil)
        #expect(try screen.ground(of: row) != .clear, "the row has neither a card nor a ground")
        object_setClass(list, own)
        for step in 1...3 {
            try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + CGFloat(step) * 10))
            #expect(list.subviews.count { $0 is HeldCard } == 1)
        }

        let card = try #require(screen.card)
        #expect(card.corners == .allCorners)
        #expect(isNear(card.frame.minY, try screen.frame(row).minY))
        #expect(try screen.ground(of: row) == .clear, "the row has a ground of its own, with UIKit's corners")
        list.endInteractiveMovement()
        #expect(screen.card === card, "the card does not go along")
        try await eventually("The card is still there") { screen.card == nil }
        #expect(try screen.ground(of: row) != .clear, "the row has no ground")
    }

    /// UIKit may count a row as held for a moment after it was let go, too.
    @Test(arguments: [false, true])
    func aRowThatWasLetGoGetsNoCard(afterOneInHand hadCard: Bool) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let list = screen.list
        let place = try screen.frame("comics")

        let own: AnyClass = try #require(object_getClass(list))
        if !hadCard { object_setClass(list, ListWithoutHeldRow.self) }
        try screen.lift("comics")
        try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + 20))
        #expect((screen.card != nil) == hadCard)
        list.endInteractiveMovement()
        try await eventually("The card is still there") { screen.card == nil }
        object_setClass(list, ListWithHeldRow.self)
        list.setNeedsLayout()
        list.layoutIfNeeded()
        #expect(screen.card == nil)
        object_setClass(list, own)
        try await Screen.settle()

        #expect(try screen.ground(of: "comics") != .clear, "the row has no ground")
        #expect(screen.isClosed)
    }

    /// A drag that is called off ends at the row's old place, with that one's corners. comics has rows on both sides.
    @Test func aLibraryThatIsCalledOffTakesItsCardToItsOldPlace() async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let place = try screen.shown("comics")

        try screen.lift("comics")
        let card = try #require(screen.card)
        try await screen.hold(over: "Manga")
        #expect(try screen.shown("comics").minY < place.minY - 50, "the library was not dragged")
        screen.list.cancelInteractiveMovement()

        #expect(card.corners == [], "the corners \(card.corners.rawValue) are not those of the old place")
        var tops: Set<Int> = []
        let deadline = ContinuousClock.now + .seconds(10)
        while screen.card === card {
            try #require(ContinuousClock.now < deadline, "The card is still there")
            let (row, ground) = (try screen.shown("comics"), screen.shown(card))
            #expect(abs(ground.minY - row.minY) < 2, "the card is \(ground.minY - row.minY) from the library")
            tops.insert(Int(row.minY))
            try await Task.sleep(for: .milliseconds(8))
        }
        #expect(tops.count > 3, "the card does not go along")
        let left = try screen.shown("comics").minY - place.minY
        #expect(isNear(left, 0), "the card leaves the library \(left) from its place")
    }

    /// UIKit slides the other rows as the gap moves, and draws the held one at once where the finger is. The
    /// surrounding animation is the worst that the list can be laid out in.
    @Test(arguments: ["Manga", "comics"])
    func theCardDoesNotTrailItsRowAsTheGapMoves(of row: String) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let list = screen.list
        let (top, bottom) = (try screen.frame("Manga").midY, try screen.frame("Light Novels").midY)

        try screen.lift(row)
        let card = try #require(screen.card)
        try await Screen.settle()
        // The lift's own, which are over by now.
        card.layer.removeAllAnimations()
        for step in [0, 1, 2, 3, 4, 5, 0, 5, 1] as [CGFloat] {
            let place = top + (bottom - top) * step / 5
            UIView.animate(withDuration: 0.3) {
                list.updateInteractiveMovementTargetPosition(CGPoint(x: list.bounds.midX, y: place))
                list.layoutIfNeeded()
            }
            #expect(card.layer.animationKeys() ?? [] == [], "the card is animated at \(place)")
            try await Task.sleep(for: .milliseconds(50))
            let (ground, held) = (screen.shown(card).minY, try screen.shown(row).minY)
            #expect(isNear(ground, held), "the card is \(ground - held) from its row at \(place)")
        }
        list.cancelInteractiveMovement()
    }

    /// Such a row has no way to go, and its corners and its shadow still have to change.
    @Test(arguments: ["Manga", "comics"])
    func aRowLetGoWhereItWasLiftedKeepsItsCardWhileItsCornersChange(of row: String) async throws {
        let screen = try await Screen()
        defer { screen.close() }

        try screen.lift(row)
        try await Screen.settle()
        #expect(screen.card != nil)
        let start = CACurrentMediaTime()
        screen.list.endInteractiveMovement()
        try await eventually("The card is still there") { screen.card == nil }

        let time = CACurrentMediaTime() - start
        #expect(time > 0.2, "the card was there for \(time) s")
    }

    /// The card still goes along with its row, which UIKit moves with Reduce Motion too.
    @Test func withReduceMotionTheCornersChangeAtOnce() async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let list = try #require(screen.list as? ArrangeLibrariesCollectionView)
        list.reducesMotion = { true }
        let place = try screen.frame("Manga")
        let travel = try screen.frame("comics").height + 10

        try screen.lift("Manga")
        let card = try #require(screen.card)
        #expect(card.corners == .allCorners)
        #expect(card.shape.shadowOpacity == 0.2)
        #expect(card.shape.animationKeys() ?? [] == [], "the lift is animated")
        try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + travel))
        list.endInteractiveMovement()

        #expect(card.corners != .allCorners)
        #expect(card.shape.shadowOpacity == 0)
        // What takes the card along with its row.
        #expect(card.shape.animationKeys() == ["transform"])
        try await eventually("The card is still there") { screen.card == nil }
        let end = try screen.shown("Manga").minY
        try await Screen.settle()
        let left = try end - screen.shown("Manga").minY
        #expect(isNear(left, 0), "the card leaves the group \(left) from its place")
    }

    /// Nothing is animated then, so nothing says later that the card can go.
    @Test(arguments: ["Manga", "comics"])
    func withReduceMotionARowLetGoWhereItWasLiftedHasItsGroundBack(of row: String) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let list = try #require(screen.list as? ArrangeLibrariesCollectionView)
        list.reducesMotion = { true }
        let names = screen.names

        try screen.lift(row)
        try await Screen.settle()
        #expect(try screen.ground(of: row) == .clear)
        list.endInteractiveMovement()

        try await eventually("The card is still there") { screen.card == nil }
        for name in names {
            #expect(try screen.ground(of: name) != .clear, "\(name) has no ground")
        }
        try await eventually("The row is still drawn over the others") { screen.levels.count == 1 }
        #expect(screen.names == names)
        #expect(screen.isClosed)
    }

    enum FarPlace: CaseIterable {
        case above, below, groupsNameAbove, inView, ofALibrary
    }

    enum LettingGo: CaseIterable {
        case drop, dropWithReduceMotion, cancel, serverGone
    }

    private nonisolated static let landings: [(FarPlace, LettingGo)] = FarPlace.allCases.flatMap { far in
        // The list scrolls as such a drag is called off, and its old place is not in view then.
        LettingGo.allCases.filter { far != .inView || $0 == .drop || $0 == .dropWithReduceMotion }.map { (far, $0) }
    }

    /// UIKit takes the rows whose place is out of view away as soon as they are let go. A drop ends at the gap, and a
    /// drag that is called off at the old place.
    @Test(arguments: landings)
    func theCardKeepsItsRowsOnTheWayToAPlaceOutOfView(_ far: FarPlace, after ending: LettingGo) async throws {
        let (short, long) = ([manga, library(comics)], (901...930).map(library))
        let isBelow = far == .below
        let screen = try await Screen(showing: isBelow ? long : short, and: isBelow ? short : long)
        defer { screen.close() }
        let list = try #require(screen.list as? ArrangeLibrariesCollectionView)
        list.reducesMotion = { ending == .dropWithReduceMotion }
        if isBelow {
            for _ in 0..<2 {
                list.scrollToItem(at: [1, 0], at: .centeredVertically, animated: false)
                try await Screen.settle()
            }
        }
        let names = far == .ofALibrary ? ["comics"] : ["Manga", "Volumes", "Raw"]

        try screen.lift(names[0])
        let card = try #require(screen.card)
        list.contentOffset.y = switch far {
        case .below: 0
        case .groupsNameAbove: 150
        case .inView: 80
        case .above, .ofALibrary: 900
        }
        try await screen.hold(at: CGPoint(x: list.bounds.midX, y: list.bounds.minY + 400))
        let start = screen.shown(card).minY
        // As tall as every row but a group's end.
        let held = try screen.shown(names[0])
        // Where the rows are on the card.
        let rows = try names.map { try screen.shown($0).minY - start }
        switch ending {
        case .drop, .dropWithReduceMotion:
            list.endInteractiveMovement()
        case .cancel:
            list.cancelInteractiveMovement()
        case .serverGone:
            let server = try #require(isBelow ? screen.otherServer : screen.app.server)
            let editor = try #require(isBelow ? screen.other : screen.editor)
            server.state.modify { $0.readFailure = 0 }
            // The way is watched meanwhile.
            Task { await editor.load() }
        }

        // The list can scroll by about a row under the card at first, in an animation of UIKit's: what is out of view is
        // measured anew, and New Group goes with its server.
        let slack = 1.2 * held.height
        var steps: [CGFloat] = []
        let deadline = ContinuousClock.now + .seconds(10)
        while screen.card === card {
            try #require(ContinuousClock.now < deadline, "The card is still there")
            // First, as nothing of the way is drawn yet.
            try await Task.sleep(for: .milliseconds(16))
            guard screen.card === card else { break }
            let top = screen.shown(card).minY
            steps.append(top)
            #expect(!card.isHidden, "the card is not drawn at \(top)")
            // UIKit can use such a view for another row, which would be drawn over the card.
            #expect(card.raised.allSatisfy { !$0.isHidden }, "a row that was taken away is raised")
            for (name, place) in zip(names, rows) {
                let row = screen.visibleCell(name).map { screen.shown($0).minY - top }
                let isOnCard = row.map { abs($0 - place) < (ending == .serverGone ? 4 : 2) } ?? false
                    || card.subviews.contains { isNear($0.frame.minY, place) && $0.frame.height > 40 }
                #expect(isOnCard, "\(name) is at \(String(describing: row)) on the card, not \(place), with that at \(top)")
            }
        }
        #expect(Set(steps.map { Int($0) }).count > 3, "the card was not seen on its way: \(steps)")
        #expect(zip(steps, steps.dropFirst()).allSatisfy { isBelow ? $0 <= $1 + 1 : $0 >= $1 - 1 }, "\(steps)")
        #expect(steps.allSatisfy { isBelow ? $0 >= start - 1 : $0 <= start + slack }, "\(steps), from \(start)")
        // By their places alone, as the window of a package's tests cannot be drawn into an image.
        let taken = zip(names, rows).filter { screen.visibleCell($0.0) == nil }.map(\.1)
        let pictures = card.subviews.map(\.frame).filter { $0.height > 40 }.map(\.minY).sorted()
        #expect(taken.isEmpty == (far == .inView))
        #expect(pictures.count == taken.count, "\(pictures) for \(taken)")
        #expect(zip(pictures, taken).allSatisfy(isNear), "\(pictures) for \(taken)")
        // Its lower part would be empty where rows had no picture.
        if far != .inView, far != .groupsNameAbove {
            #expect(isNear(card.bounds.height, card.subviews.map(\.frame.maxY).max() ?? 0))
        }

        try await Screen.settle()
        for _ in 0..<2 {
            list.scrollToItem(at: [isBelow ? 1 : 0, 0], at: .centeredVertically, animated: false)
            try await Screen.settle()
        }
        for name in ["Manga", "Volumes", "Raw", "comics"] {
            #expect(try screen.ground(of: name) != .clear, "\(name) has no ground")
        }
        #expect(screen.levels.count == 1)
    }

    /// The header is out of view, and its height is an estimate again once the layout is redrawn. At the largest
    /// text size those of the rows out of view are too.
    @Test(arguments: [UIContentSizeCategory.large, .accessibilityExtraExtraExtraLarge])
    func noRowJumpsAsAGroupIsTakenInAScrolledList(at size: UIContentSizeCategory) async throws {
        let screen = try await Screen(showing: (901...920).map(library) + [manga, library(comics)])
        defer { screen.close() }
        try await screen.setTextSize(size)
        for _ in 0..<2 {
            screen.list.scrollToItem(at: IndexPath(item: 20, section: 0), at: .centeredVertically, animated: false)
            try await Screen.settle()
        }
        let before = screen.placesInView
        #expect(before.count > 4)

        try screen.lift("Manga")
        let after = screen.placesInView

        let moved = before.filter { path, top in !(after[path].map { isNear($0, top) } ?? false) }
        #expect(moved.isEmpty, "the rows were at \(before) and are at \(after)")
        screen.list.cancelInteractiveMovement()
    }

    /// The heights of rows out of view are estimates, and the group is lifted before its last ones are measured.
    @Test func aHeldGroupsCardFitsOnceItsRowsAreMeasured() async throws {
        let tall = group(7, "Manga", [volumes, raw] + Array(921...923))
        let screen = try await Screen(showing: (901...920).map(library) + [tall, library(comics)])
        defer { screen.close() }
        let list = screen.list
        try await screen.setTextSize(.accessibilityExtraExtraExtraLarge)
        for _ in 0..<2 {
            list.scrollToItem(at: IndexPath(item: 20, section: 0), at: .bottom, animated: false)
            try await Screen.settle()
        }
        let end = IndexPath(item: 26, section: 0)
        #expect(list.cellForItem(at: end) == nil, "the whole group is in view")

        try screen.lift("Manga")
        try await screen.hold(at: CGPoint(x: list.bounds.midX, y: list.bounds.minY + 200))

        let held = try screen.cell("Manga")
        let card = try #require(screen.card?.shape.path).boundingBox
        let height = try #require(list.cellForItem(at: end)).frame.maxY - held.frame.minY
        #expect(isNear(card.height, height), "the card is \(card.height) tall, not \(height)")
        list.cancelInteractiveMovement()
    }

    enum Edge: CaseIterable {
        case top, bottom
    }

    /// UIKit scrolls the list while the finger rests at an edge, and at its bottom the held row's position goes on
    /// without it. At the top both stop.
    @Test(arguments: Edge.allCases, [false, true])
    func aHeldGroupRestsWholeAtAnEdge(_ edge: Edge, overAnotherServer: Bool) async throws {
        let long = (901...930).map(library)
        let (items, others): ([LibraryArrangementItem], [LibraryArrangementItem]?) = switch (edge, overAnotherServer) {
        case (.top, false): (long + [manga], nil)
        case (.top, true): (long, [library(comics), manga])
        case (.bottom, false): ([manga] + long, nil)
        case (.bottom, true): ([manga, library(comics)], long)
        }
        let screen = try await Screen(showing: items, and: others)
        defer { screen.close() }
        let list = screen.list
        if edge == .top {
            for _ in 0..<2 {
                list.scrollToItem(
                    at: IndexPath(item: overAnotherServer ? 1 : 30, section: overAnotherServer ? 1 : 0),
                    at: .centeredVertically, animated: false
                )
                try await Screen.settle()
            }
        }
        func end() -> CGFloat {
            edge == .top ? -list.adjustedContentInset.top
                : list.contentSize.height + list.adjustedContentInset.bottom - list.bounds.height
        }

        try screen.lift("Manga")
        let place = edge == .top ? list.adjustedContentInset.top + 20 : list.bounds.height - 90
        try await screen.hold(at: CGPoint(x: list.bounds.midX, y: list.bounds.minY + place))
        for _ in 0..<120 {
            // UIKit stops at the top by itself.
            let left = list.contentOffset.y - end()
            if edge == .top, left <= 0 { break }
            try screen.scrollUnderFinger(by: edge == .top ? -min(20, left) : 20)
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Screen.settle()

        #expect(isNear(list.contentOffset.y, end()))
        let group = try screen.shown("Manga")
        #expect(isNear(group.midY, place), "the group is at \(group.midY), not \(place)")
        #expect(isNear(try screen.shown("Volumes").minY, group.maxY), "the group comes apart")
        list.cancelInteractiveMovement()
    }

    /// A layout can draw another server's header over the held row, and it is none of the group's rows.
    @Test func aDropMovesNoHeader() async throws {
        // Named, for rows taller than the list first takes them to be.
        let shelves = (21...30).map { (id: Int) in group(id, "Shelf \(id)", []) }
        let screen = try await Screen(showing: [manga] + shelves, and: (921...940).map(library))
        defer { screen.close() }
        try await screen.setTextSize(.accessibilityExtraExtraExtraLarge)
        let list = screen.list

        try screen.lift("Manga")
        while !list.indexPathsForVisibleItems.contains(IndexPath(item: 2, section: 1)) {
            try #require(list.contentOffset.y < list.contentSize.height, "the other server is not in view")
            list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y + 100), animated: false)
            try await Task.sleep(for: .milliseconds(16))
        }
        for _ in 0..<3 {
            let header = try #require(list.layoutAttributesForSupplementaryElement(
                ofKind: UICollectionView.elementKindSectionHeader, at: [1, 0]
            ))
            list.contentOffset.y = header.frame.maxY - 50
            try await Screen.settle()
        }
        try await screen.hold(at: CGPoint(x: list.bounds.midX, y: list.bounds.midY))
        func header() throws -> CGFloat {
            let header = try #require(
                list.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: [1, 0])
            )
            return screen.shown(header).minY
        }
        let place = try header()
        list.endInteractiveMovement()

        for _ in 0..<30 {
            try await Task.sleep(for: .milliseconds(16))
            #expect(isNear(try header(), place), "the header slides")
        }
    }

    @Test(arguments: [true, false])
    func aGroupHeldOverAnotherServerLandsOnItsOwn(fromAbove: Bool) async throws {
        let above = [group(7, "Manga", [volumes]), library(comics)]
        let below = [library(literature), group(9, "Later", [lightNovels]), library(raw)]
        let screen = try await Screen(showing: above, and: below)
        defer { screen.close() }
        let other = try #require(screen.other)
        let names = ["Manga", "comics", "Literature", "Later", "Raw"]
        let before = try names.map { try screen.frame($0).minY }
        let expected = if fromAbove {
            // comics closes up under the first header, and the other server's rows stay.
            [nil, before[0], before[2], before[3], before[4]]
        } else {
            [before[0], before[1], before[2] + (before[4] - before[3]), nil, before[4]]
        }

        let (held, library) = fromAbove ? ("Manga", "Volumes") : ("Later", "Light Novels")
        try screen.lift(held)
        try await screen.hold(at: CGPoint(x: 200, y: screen.frame(fromAbove ? "Raw" : "Manga").midY))

        for (name, top) in zip(names, expected) {
            guard let top else { continue }
            #expect(isNear(try screen.frame(name).minY, top), "\(name) is not at \(top)")
        }
        #expect(isNear(try screen.frame(library).minY, try screen.frame(held).maxY))
        try await screen.drop()
        #expect(screen.editor.draft.items == (fromAbove ? [above[1], above[0]] : above))
        #expect(other.draft.items == (fromAbove ? below : [below[1], below[0], below[2]]))
    }

    /// UIKit lays the libraries out a movement late over another server's rows, unless the layout names the held row
    /// too.
    @Test func aHeldGroupKeepsItsLibrariesAScreenAwayFromTheGap() async throws {
        let screen = try await Screen(showing: [manga, library(comics)], and: (901...930).map(library))
        defer { screen.close() }

        try screen.lift("Manga")
        screen.list.contentOffset.y = 900
        for place in [300, 310, 290, 325] as [CGFloat] {
            try await screen.hold(at: CGPoint(x: screen.list.bounds.midX, y: screen.list.bounds.minY + place))
            let group = try screen.shown("Manga")
            #expect(isNear(group.midY, place), "the group is at \(group.midY), not \(place)")
            #expect(isNear(try screen.shown("Volumes").minY, group.maxY))
            #expect(isNear(try screen.shown("Raw").minY, try screen.shown("Volumes").maxY))
        }
        screen.list.cancelInteractiveMovement()
    }

    /// UIKit finds the row under the finger for an empty group, and that can be one in another group.
    @Test func aHeldEmptyGroupOpensTheGapWhereItLands() async throws {
        let later = group(9, "Later", [])
        let screen = try await Screen(showing: [later, library(comics), ebooks, library(lightNovels), manga])
        defer { screen.close() }
        let height = try screen.frame("comics").minY - screen.frame("Later").minY
        let below = try screen.frame("Light Novels").minY - screen.frame("Literature").maxY

        try screen.lift("Later")
        try await screen.hold(over: "Ebooks")

        #expect(isNear(try screen.frame("Literature").minY, try screen.frame("Ebooks").maxY), "the gap is in a group")
        #expect(isNear(try screen.frame("Light Novels").minY - screen.frame("Literature").maxY, below + height))
        try await screen.drop()
        #expect(screen.editor.draft.items == [library(comics), ebooks, later, library(lightNovels), manga])
        #expect(screen.isClosed)
    }

    /// A group of eight would hang far over the rows below it before a finger on its first row reached them.
    @Test func aHeldGroupsGapFollowsItsEdges() async throws {
        let tall = group(7, "Manga", [volumes, raw] + Array(901...906))
        let screen = try await Screen(showing: [library(comics), tall, library(lightNovels), ebooks])
        defer { screen.close() }
        let place = try screen.frame("Manga")
        let tops = try ["comics", "Light Novels", "Ebooks"].map { try screen.frame($0).minY }
        let (above, below) = try (screen.frame("comics").height, screen.frame("Light Novels").height)
        let group = try screen.frame("Literature").maxY - tops[2]
        let height = tops[1] - place.minY
        let middle = 0.5 * below

        try screen.lift("Manga")
        for (travel, up, down) in [
            (middle - 2, 0, 0), (middle + 2, 0, 1),
            // Back over the middle, a finger that trembles opens no other gap.
            (middle - 2, 0, 1), (middle - 5, 0, 0), (middle + 2, 0, 0), (middle + 5, 0, 1), (middle - 5, 0, 0),
            (below + 0.4 * group, 0, 1), (below + 0.7 * group, 0, 2), (below + 0.4 * group, 0, 1),
            (-0.4 * above, 0, 0), (-0.6 * above, 1, 0), (-0.4 * above, 0, 0), (0.6 * below, 0, 1),
        ] {
            try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + travel))
            let drawn = try ["comics", "Light Novels", "Ebooks"].map { try screen.frame($0).minY }
            let expected = [
                tops[0] + (up == 1 ? height : 0),
                tops[1] - (down >= 1 ? height : 0),
                tops[2] - (down == 2 ? height : 0),
            ]
            #expect(zip(drawn, expected).allSatisfy(isNear), "held \(travel) from its place: \(drawn), not \(expected)")
        }
        try await screen.drop()

        #expect(screen.editor.draft.items == [library(comics), library(lightNovels), tall, ebooks])
        #expect(screen.isClosed)
    }

    enum Ending: CaseIterable {
        case touch, drop, dropInPlace, cancel, cancelOutOfView, newRows, reload, serverGone
    }

    @Test(arguments: Ending.allCases)
    func aHeldGroupsRowsComeBack(after ending: Ending) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let (server, editor) = (screen.app.server, screen.editor)
        let place = try screen.frame("Manga")
        var names = screen.names

        try screen.lift("Manga")
        if ending != .touch {
            try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + screen.frame("comics").height))
            #expect(!screen.isClosed, "the group is still at its place")
        }
        switch ending {
        case .touch:
            try await screen.drop()
        case .drop:
            try await screen.drop()
            names = ["comics", "Manga", "Volumes", "Raw", "Ebooks", "Literature", "Light Novels"]
        case .dropInPlace:
            try await screen.hold(at: CGPoint(x: place.midX, y: place.midY))
            try await screen.drop()
        case .cancel:
            screen.list.cancelInteractiveMovement()
            #expect(screen.isClosed, "the libraries do not settle with the group")
        case .cancelOutOfView:
            // As when the app leaves the screen.
            try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + 5000))
            screen.list.cancelInteractiveMovement()
        case .newRows:
            let moved = [group(7, "Manga", [raw]), library(volumes), library(comics), ebooks, library(lightNovels)]
            server.storeFromElsewhere(moved)
            await editor.load()
            names = ["Manga", "Raw", "Volumes", "comics", "Ebooks", "Literature", "Light Novels"]
        case .reload:
            // The rows are replaced under a drag that the cancel does not end.
            try #require(object_setClass(screen.list, ListWithoutCancel.self) != nil)
            server.storeFromElsewhere(server.items + [group(9, "Later", [])])
            await editor.load()
            names.append("Later")
        case .serverGone:
            server.state.modify { $0.readFailure = 0 }
            await editor.load()
            #expect(editor.access == .offline)
        }
        try await Screen.settle()

        #expect(screen.names == names)
        #expect(screen.isClosed)
        try await eventually("The group is still drawn over the others") { screen.levels.count == 1 }
        #expect(screen.card == nil, "the card is still there")
        for cell in screen.list.visibleCells {
            #expect(cell.backgroundConfiguration?.resolvedBackgroundColor(for: cell.tintColor) != .clear)
        }
    }

    /// The card would go to the group's old place, and the group be drawn without a ground.
    @Test func aHeldGroupLeavesItsCardForItsPlaceAmongNewRows() async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let place = try screen.frame("Manga")

        try screen.lift("Manga")
        try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + screen.frame("comics").height))
        screen.app.server.storeFromElsewhere([library(comics), ebooks, library(lightNovels), manga])
        await screen.editor.load()

        try await eventually("The new rows are not drawn") { screen.names.last == "Raw" }
        #expect(screen.card == nil)
    }

    /// A drop ends at the gap, and a drag that is called off at the group's old place.
    @Test(arguments: [Ending.drop, .dropInPlace, .cancel, .serverGone])
    func aGroupThatWasLetGoStaysWholeOnItsWay(after ending: Ending) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let place = try screen.frame("Manga")
        let travel = try ending == .dropInPlace ? 20 : screen.frame("comics").height + 10

        try screen.lift("Manga")
        try await screen.hold(at: CGPoint(x: place.midX, y: place.midY + travel))
        let held = try screen.shown("Manga").minY
        switch ending {
        case .drop, .dropInPlace:
            screen.list.endInteractiveMovement()
        case .serverGone:
            screen.app.server.state.modify { $0.readFailure = 0 }
            await screen.editor.load()
        default:
            screen.list.cancelInteractiveMovement()
        }

        var steps: Set<Int> = []
        var stepsOnCard = 0
        for _ in 0..<40 {
            let group = try screen.shown("Manga")
            steps.insert(Int(group.minY - held))
            let gap = try screen.shown("Volumes").minY - group.maxY
            #expect(abs(gap) < 2, "the libraries are \(gap) from the group, \(group.minY - held) on its way")
            if let card = screen.card {
                let gap = screen.shown(card).minY - group.minY
                #expect(abs(gap) < 2, "the card is \(gap) from the group, \(group.minY - held) on its way")
                stepsOnCard += 1
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        #expect(steps.count > 3, "the group was not seen on its way")
        #expect(stepsOnCard > 3, "the card does not go along")
    }

    /// Only the indent says to the eye which group a library is in.
    @Test func aLibraryIsSpokenWithItsGroupWhereverItMoves() async throws {
        let automation = try AccessibilityAutomation()
        defer { automation.end() }
        let screen = try await Screen()
        defer { screen.close() }
        let editor = screen.editor
        func expect(_ names: [String], after change: String) async throws {
            try await Screen.settle()
            let spoken = names.flatMap { [$0, "Actions for \($0)"] } + ["New Group"]
            #expect(screen.elements.compactMap(\.accessibilityLabel) == spoken, "after \(change)")
            #expect(screen.handles == names, "the handles after \(change)")
        }
        func edit(_ change: String, _ next: (LibraryArrangementDraft) throws -> LibraryArrangementDraft?) throws {
            let draft = try #require(try next(editor.draft), "\(change) changes nothing")
            editor.apply(draft, madeFrom: editor.version)
        }

        try await expect([
            "Manga", "Volumes, in Manga", "Raw, in Manga", "comics", "Ebooks", "Literature, in Ebooks", "Light Novels",
        ], after: "opening")
        #expect(screen.elements.filter { $0.accessibilityTraits.contains(.header) }.compactMap(\.accessibilityLabel)
            == ["Manga", "Ebooks"])
        for name in ["Volumes, in Manga", "comics"] {
            let row = try #require(screen.elements.first { $0.accessibilityLabel == name })
            #expect(row.accessibilityTraits == .staticText, "\(name)")
        }
        // Voice Control is told what is seen.
        for (spoken, drawn) in [("Volumes, in Manga", "Volumes"), ("comics", "comics"), ("Manga", "Manga")] {
            for (label, input) in [(spoken, drawn), ("Actions for \(spoken)", "Actions for \(drawn)")] {
                let element = try #require(screen.elements.first { $0.accessibilityLabel == label })
                #expect(element.accessibilityUserInputLabels == [input], "\(label)")
            }
        }

        try screen.lift("comics")
        try await screen.hold(over: "Raw")
        try await screen.drop()
        try await expect([
            "Manga", "Volumes, in Manga", "comics, in Manga", "Raw, in Manga", "Ebooks", "Literature, in Ebooks",
            "Light Novels",
        ], after: "a drag into a group")

        try screen.lift("Volumes")
        try await screen.hold(over: "Light Novels")
        try await screen.drop()
        try await expect([
            "Manga", "comics, in Manga", "Raw, in Manga", "Ebooks", "Literature, in Ebooks", "Light Novels", "Volumes",
        ], after: "a drag out of a group")

        // What the menus and the sheet do.
        try edit("a move between groups") { $0.moving(library: comics, toGroup: try $0.key("Ebooks")) }
        try await expect([
            "Manga", "Raw, in Manga", "Ebooks", "Literature, in Ebooks", "comics, in Ebooks", "Light Novels", "Volumes",
        ], after: "a move between groups")
        try edit("a move out of a group") { $0.moving(library: raw, toGroup: nil) }
        try await expect([
            "Manga", "Raw", "Ebooks", "Literature, in Ebooks", "comics, in Ebooks", "Light Novels", "Volumes",
        ], after: "a move out of a group")
        try edit("a rename") { $0.renamingGroup(try $0.key("Ebooks"), to: "Books") }
        try await expect([
            "Manga", "Raw", "Books", "Literature, in Books", "comics, in Books", "Light Novels", "Volumes",
        ], after: "a rename")
        try edit("a deletion") { $0.deletingGroup(try $0.key("Books")) }
        try await expect([
            "Manga", "Raw", "Literature", "comics", "Light Novels", "Volumes",
        ], after: "a deletion")
    }

    @Test func aLibrarysOwnNameCanReadLikeOneInAGroup() async throws {
        let screen = try await Screen()
        defer { screen.close() }
        screen.app.server.state.modify { $0.renamed = [volumes: "Volumes, in Colour", comics: "comics, in Colour"] }
        try await screen.app.env.refreshSource(screen.app.source)

        let names = ["Manga", "Volumes, in Colour", "Raw", "comics, in Colour", "Ebooks", "Literature", "Light Novels"]
        try await eventually("The rows are \(screen.names)") { screen.names == names }
        #expect(screen.handles == [
            "Manga", "Volumes, in Colour, in Manga", "Raw, in Manga", "comics, in Colour", "Ebooks",
            "Literature, in Ebooks", "Light Novels",
        ])
    }

    /// The thin end of a group with libraries would cut the round corners of the card it ends.
    @Test func withoutNewGroupTheLastGroupWithLibrariesHasNoEndRow() async throws {
        let rows = ["Ebooks", "Literature", "", "Light Novels", "comics", "Manga", "Volumes", "Raw"]
        try await expectRows(
            of: [ebooks, library(lightNovels), library(comics), manga],
            whileEditable: rows + ["", ""],
            withoutTheServer: rows
        )
    }

    /// The end of an empty group is as tall as a library's row, and shows the group to be empty.
    @Test func withoutNewGroupTheLastGroupKeepsItsEndRowWhenEmpty() async throws {
        let rows = ["Manga", "Volumes", "Raw", "", "Ebooks", "Literature", "", "Light Novels", "comics", "Later", ""]
        try await expectRows(
            of: [manga, ebooks, library(lightNovels), library(comics), group(9, "Later", [])],
            whileEditable: rows + [""],
            withoutTheServer: rows
        )
    }

    /// Cuts the server off and brings it back, and looks at the rows each time.
    private func expectRows(
        of items: [LibraryArrangementItem],
        whileEditable editable: [String],
        withoutTheServer offline: [String]
    ) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let (server, editor) = (screen.app.server, screen.editor)
        server.storeFromElsewhere(items)

        for (failure, access, rows) in [
            (nil, .editable, editable), (0, .offline, offline), (nil, .editable, editable),
        ] as [(Int?, LibraryArrangementEditor.Access, [String])] {
            server.state.modify { $0.readFailure = failure }
            await editor.load()
            #expect(editor.access == access)
            try await Screen.settle()
            #expect(screen.rows == rows)
        }
    }

    /// Drops `row`, in hand, after `addLater` has replaced the rows under it with those and a group "Later".
    private func expectNothingOfADrop(
        of row: String,
        leaving status: LibraryArrangementEditor.Status,
        addLater: (LibraryArrangementEditorTests.App, LibraryArrangementEditor) async throws -> Void
    ) async throws {
        let screen = try await Screen()
        defer { screen.close() }
        let (app, editor) = (screen.app, screen.editor)
        try #require(object_setClass(screen.list, ListWithoutCancel.self) != nil)

        try screen.lift(row)
        try await addLater(app, editor)
        try await eventually("The new rows are not drawn") { screen.names.last == "Later" }
        try await screen.hold(over: "comics")
        let (draft, saves) = (editor.draft, app.server.saves.count)
        #expect(screen.list.hasUncommittedUpdates, "no row is in hand, so nothing is dropped")
        try await screen.drop()

        #expect(editor.draft == draft)
        #expect(app.server.saves.count == saves)
        #expect(screen.names == ["Manga", "Volumes", "Raw", "comics", "Ebooks", "Literature", "Light Novels", "Later"])
        #expect(editor.status == status)
    }

    /// A list whose cancel leaves the row in hand. The real one ends the drag as the rows are replaced, and then
    /// nothing is dropped.
    private final class ListWithoutCancel: ArrangeLibrariesCollectionView {
        override func cancelInteractiveMovement() {}
    }

    /// A list that counts no row as held, as UIKit may not yet when one is taken.
    private final class ListWithoutHeldRow: ArrangeLibrariesCollectionView {
        override var heldCell: UICollectionViewCell? { nil }
    }

    /// A list that counts a row as held though none is.
    private final class ListWithHeldRow: ArrangeLibrariesCollectionView {
        override var heldCell: UICollectionViewCell? { visibleCells.first }
    }

    /// Arrange Libraries in a window, for an account that has read its arrangement.
    @MainActor
    private final class Screen {
        let app: LibraryArrangementEditorTests.App
        let editor: LibraryArrangementEditor
        let list: UICollectionView
        /// The editor of the second server, when there is one.
        let other: LibraryArrangementEditor?
        /// Answers only as long as it is kept.
        let otherServer: ArrangementServer?
        /// Where UIKit has the held row.
        private var position = CGPoint.zero
        private let window: UIWindow

        init(
            showing items: [LibraryArrangementItem]? = nil,
            and others: [LibraryArrangementItem]? = nil
        ) async throws {
            let app = try await LibraryArrangementEditorTests.App()
            if let items {
                app.server.state.modify { $0.visible = Set(items.flatMap(\.libraries)) }
                app.server.storeFromElsewhere(items)
                // The app shows what it has stored once the server is gone.
                try await app.env.refreshSource(app.source)
            }
            editor = await app.editor()
            let second = others.map { items in
                let server = ArrangementServer(app.contract)
                server.state.modify { $0.visible = Set(items.flatMap(\.libraries)) }
                server.storeFromElsewhere(items)
                return server
            }
            otherServer = second
            other = if let second { try await app.add(second, named: "Office") } else { nil }
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
            window.rootViewController = UIHostingController(
                rootView: NavigationStack { ArrangeLibrariesView() }.environment(app.env)
            )
            window.makeKeyAndVisible()
            var list: UICollectionView?
            try await eventually("The list is not drawn") {
                window.layoutIfNeeded()
                list = Self.collectionView(in: window)
                return list?.visibleCells.contains { $0.accessibilityLabel != nil } ?? false
            }
            self.app = app
            self.list = try #require(list)
            self.window = window
            try await Self.settle()
        }

        func close() {
            window.isHidden = true
        }

        func setTextSize(_ size: UIContentSizeCategory) async throws {
            window.traitOverrides.preferredContentSizeCategory = size
            try await Self.settle()
        }

        func setStyle(_ style: UIUserInterfaceStyle) async throws {
            window.overrideUserInterfaceStyle = style
            try await Self.settle()
        }

        /// The libraries and groups in the order they are drawn.
        var names: [String] {
            window.layoutIfNeeded()
            return drawnNames.compactMap(\.self)
        }

        /// Every row in that order, a group's end and New Group as "".
        var rows: [String] {
            window.layoutIfNeeded()
            return drawnNames.map { $0 ?? "" }
        }

        private var drawnNames: [String?] {
            Self.places(in: list).map { list.cellForItem(at: $0).flatMap(name(of:)) }
        }

        /// Where a row is drawn.
        func frame(_ name: String) throws -> CGRect {
            window.layoutIfNeeded()
            return try cell(name).frame
        }

        /// Where a row is seen in the list's bounds at this moment, without a layout that could mend it.
        func shown(_ name: String) throws -> CGRect {
            shown(try cell(name))
        }

        func shown(_ view: UIView) -> CGRect {
            let bounds = list.layer.presentation()?.bounds ?? list.bounds
            return (view.layer.presentation()?.frame ?? view.frame).offsetBy(dx: 0, dy: -bounds.minY)
        }

        /// The ground a row draws itself, which is clear on a card.
        func ground(of name: String) throws -> UIColor? {
            let cell = try cell(name)
            return cell.backgroundConfiguration?.resolvedBackgroundColor(for: cell.tintColor)
        }

        /// The ground of the rows in hand, or let go and not yet at rest.
        var card: HeldCard? { list.subviews.lazy.compactMap { $0 as? HeldCard }.first }

        /// The tops of the rows in view, in the list's bounds.
        var placesInView: [IndexPath: CGFloat] {
            window.layoutIfNeeded()
            return Dictionary(uniqueKeysWithValues: list.indexPathsForVisibleItems.compactMap { path in
                list.cellForItem(at: path).map { (path, $0.frame.minY - list.bounds.minY) }
            })
        }

        /// Where the lines between rows are seen.
        var lines: [CGFloat] {
            window.layoutIfNeeded()
            return list.subviews
                .filter { $0 is UICollectionReusableView && !$0.isHidden && $0.alpha == 1 && $0.frame.height <= 1 }
                .map(\.frame.maxY)
        }

        /// Whether every row is drawn, right under the one before it.
        var isClosed: Bool {
            window.layoutIfNeeded()
            let frames = Self.places(in: list).map { list.cellForItem(at: $0)?.frame }
            return zip(frames, frames.dropFirst()).allSatisfy { above, below in
                guard let above, let below else { return false }
                return isNear(above.maxY, below.minY)
            }
        }

        /// How far to the front the rows are drawn.
        var levels: Set<Int> {
            Set(Self.places(in: list).compactMap { list.layoutAttributesForItem(at: $0)?.zIndex })
        }

        func lift(_ name: String) throws {
            try #require(list.beginInteractiveMovementForItem(at: try place(of: name)), "\(name) cannot be moved")
        }

        /// Moves the row in hand to where `name` is.
        func hold(over name: String) async throws {
            try await hold(at: #require(list.layoutAttributesForItem(at: try place(of: name))).center)
        }

        func hold(at position: CGPoint) async throws {
            self.position = position
            list.updateInteractiveMovementTargetPosition(position)
            try await Self.settle()
        }

        /// As UIKit does while the finger rests at an edge: the list scrolls, and the held row's position moves by as
        /// much, past the end of the list too.
        func scrollUnderFinger(by distance: CGFloat) throws {
            position.y += distance
            list.setContentOffset(CGPoint(x: 0, y: list.contentOffset.y + distance), animated: false)
            // UIKit's own method, as the list takes a call to its own for a movement of the finger.
            let update = #selector(UICollectionView.updateInteractiveMovementTargetPosition(_:))
            let method = try #require(class_getMethodImplementation(UICollectionView.self, update))
            typealias Update = @convention(c) (UICollectionView, Selector, CGPoint) -> Void
            unsafeBitCast(method, to: Update.self)(list, update, position)
            list.layoutIfNeeded()
        }

        func drop() async throws {
            list.endInteractiveMovement()
            try await Self.settle()
        }

        private func place(of name: String) throws -> IndexPath {
            window.layoutIfNeeded()
            let index = try #require(drawnNames.firstIndex(of: name), "no row \(name)")
            return Self.places(in: list)[index]
        }

        /// Long enough for the rows to have moved, and for a drop to have had its effect.
        static func settle() async throws {
            try await Task.sleep(for: .milliseconds(600))
        }

        private static func places(in list: UICollectionView) -> [IndexPath] {
            (0..<list.numberOfSections).flatMap { section in
                (0..<list.numberOfItems(inSection: section)).map { IndexPath(item: $0, section: section) }
            }
        }

        /// The name its handle is spoken with, without the group. A group's end and New Group have none.
        ///
        /// Looked up among the libraries, as a name can hold ", in " itself.
        private func name(of cell: UICollectionViewCell) -> String? {
            guard let spoken = cell.accessibilityLabel else { return nil }
            for server in app.screen {
                for case .library(let id, let key?) in server.draft.rows {
                    let group = server.draft.groups(besides: nil).first { $0.key == key }
                    if let name = server.libraryNames[id], let group, spoken == "\(name), in \(group.name)" { return name }
                }
            }
            return spoken
        }

        func cell(_ name: String) throws -> UICollectionViewCell {
            try #require(visibleCell(name), "no row \(name)")
        }

        func visibleCell(_ name: String) -> UICollectionViewCell? {
            list.visibleCells.first { self.name(of: $0) == name }
        }

        /// What the handles are spoken with, in the order of the rows.
        var handles: [String] {
            window.layoutIfNeeded()
            return Self.places(in: list).compactMap { list.cellForItem(at: $0)?.accessibilityLabel }
        }

        /// What VoiceOver can reach in the rows and has a name, in their order.
        var elements: [NSObject] {
            window.layoutIfNeeded()
            return Self.places(in: list).compactMap { list.cellForItem(at: $0) }
                .flatMap(AccessibilityAutomation.elements).filter { $0.accessibilityLabel != nil }
        }

        private static func collectionView(in view: UIView) -> UICollectionView? {
            (view as? UICollectionView) ?? view.subviews.lazy.compactMap(collectionView).first
        }
    }
}
#endif
