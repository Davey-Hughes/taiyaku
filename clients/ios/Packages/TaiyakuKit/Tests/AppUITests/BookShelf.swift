import CoreModels
import DownloadEngine
import Foundation
import Storage
import TaiyakuAPI
import Testing
import ZIPFoundation
@testable import AppUI

/// One book of a Taiyaku server, in Japanese and in English. The English edition has a picture, its fifth.
@MainActor
final class BookShelf {
    let server = WorkServer()
    let newServer = WorkServer()
    let transport = StubTransport()
    let env: AppEnvironment
    let source: Source
    let volume: Volume
    let book: TaiyakuBookDocument
    private let defaults = EphemeralUserDefaults()
    private let directory: URL

    init(roomForFiles: Int64 = 1_000_000) throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-shelf-\(UUID().uuidString)", isDirectory: true)
        let database = try DatabaseManager.inMemory()
        let manager = DownloadManager(
            downloadStore: DownloadStore(database: database), transport: transport,
            downloadsDirectory: directory.appendingPathComponent("Downloads", isDirectory: true)
        )
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AppUITestURLProtocol.self]
        env = AppEnvironment(
            database: database, downloadManager: manager, credentials: InMemoryCredentialProvider(),
            localStorageDirectory: directory.appendingPathComponent("LocalLibrary", isDirectory: true),
            epubCacheDirectory: directory.appendingPathComponent("EPUBCache", isDirectory: true),
            epubCacheLimitBytes: roomForFiles, userDefaults: defaults.defaults,
            urlSession: URLSession(configuration: configuration)
        )
        let source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)"))
        let volumeID = TaiyakuClient.volumeID(sourceID: source.id, slug: WorkServer.slug)
        let editions = ["ja", "en"].map { key in
            Edition(
                id: TaiyakuClient.editionID(sourceID: source.id, slug: WorkServer.slug, key: key), key: key, label: key,
                pageCount: 100, isDefault: key == "ja", mediaKind: .epub, volumeID: volumeID
            )
        }
        let volume = Volume(
            id: volumeID, sourceID: source.id, seriesID: "home:series:moon", title: "Moon Harbour", mediaKind: .epub,
            editions: editions
        )
        try env.catalogStore.upsertSources([source])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: volume.seriesID, sourceID: source.id, title: "Moon Harbour", volumeCount: 1)],
            volumes: [volume], editions: editions, pruneMissing: false
        )
        env.reloadFromStore()
        let text = [TaiyakuBookBlock(text: "The harbour was quiet.", heading: false)]
        book = TaiyakuBookDocument(
            title: "Moon Harbour", hub: nil,
            editions: [
                "ja": TaiyakuBookEdition(label: "JA", blocks: text, documentStarts: [0]),
                "en": TaiyakuBookEdition(
                    label: "EN", blocks: text, documentStarts: [0],
                    figures: [TaiyakuBookFigure(before: 0, image: 4, alt: "The harbour")]
                ),
            ],
            alignments: []
        )
        self.source = source
        self.volume = volume
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    var bookAnswer: WorkServer.Answer {
        get throws { .data(try JSONEncoder().encode(book), type: "application/json", ["ETag": "\"1\""]) }
    }

    func edition(_ key: String) -> Edition {
        volume.editions.first { $0.key == key }!
    }

    func load() async -> TaiyakuBookLoadOutcome {
        await env.loadTaiyakuBookForReader(volume: volume, source: nil)
    }

    func file(_ key: String) async throws -> URL {
        try await env.resolveLocalEPUBFile(for: volume, edition: edition(key))
    }

    /// Does what follows the download of an edition's file.
    func pin(_ key: String) async -> DownloadPostVerificationOutcome {
        await env.pinTaiyakuBookForDownload(
            record: DownloadRecord(sourceID: source.id, volumeID: volume.id, editionKey: key, state: .queued),
            mediaKind: .epub
        )
    }

    func moveSource() async throws {
        try await env.saveSource(
            existingID: source.id, kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(newServer.host)"),
            sourceCredentials: nil
        )
    }

    func resolution(
        after outcome: TaiyakuBookRevalidationOutcome, current: String, requested: String?, isPicked: Bool = false
    ) -> TaiyakuBookOpenResolution {
        TaiyakuBookOpenPolicy.resolveAfterRevalidation(
            outcome: outcome, currentBook: book, editions: volume.editions, currentEditionKey: current,
            currentIsOffline: false, requestedEditionKey: requested, userChangedEdition: isPicked
        )
    }

    static func makeEPUB() throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).epub")
        defer { try? FileManager.default.removeItem(at: url) }
        let archive = try Archive(url: url, accessMode: .create)
        let entries = [
            ("META-INF/container.xml", """
            <?xml version="1.0"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
            <rootfile full-path="content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """),
            ("content.opf", """
            <?xml version="1.0"?>
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0"><metadata/>
            <manifest><item id="c" href="c.xhtml" media-type="application/xhtml+xml"/></manifest>
            <spine><itemref idref="c"/></spine></package>
            """),
            ("c.xhtml", "<html><body><p>The harbour was quiet.</p></body></html>"),
        ]
        for (path, text) in entries {
            let data = Data(text.utf8)
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try Data(contentsOf: url)
    }
}

/// A Taiyaku server with one work, whose answers a test sets by the path below that work.
final class WorkServer: @unchecked Sendable {
    enum Answer {
        case data(Data, type: String, [String: String] = [:])
        case status(Int)
        case failure(URLError.Code)
    }

    /// Lets the requests that wait for it go on once it is open.
    final class Gate: @unchecked Sendable {
        private let exit = DispatchSemaphore(value: 0)

        func open() { exit.signal() }

        fileprivate func pass() {
            _ = exit.wait(timeout: .now() + 20)
            exit.signal()
        }
    }

    static let slug = "moon-harbour"
    let host = "work-\(UUID().uuidString.lowercased()).local"
    private let lock = NSLock()
    private var answers: [String: Answer] = [:]
    private var gates: [String: Gate] = [:]
    private var pathsToFail: Set<String> = []
    private var received: [URLRequest] = []

    init() {
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.answer(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }

    subscript(path: String) -> Answer? {
        get { lock.withLock { answers[path] } }
        set { lock.withLock { answers[path] = newValue } }
    }

    var requests: [URLRequest] { lock.withLock { received } }
    var paths: [String] { requests.compactMap(Self.path) }

    /// Answers the next request for this path as a server does that has too much to do.
    func failOnce(_ path: String) {
        lock.withLock { _ = pathsToFail.insert(path) }
    }

    func hold(_ path: String) -> Gate {
        let gate = Gate()
        lock.withLock { gates[path] = gate }
        return gate
    }

    private static func path(_ request: URLRequest) -> String? {
        request.url.map { $0.path.replacingOccurrences(of: "/api/works/\(slug)", with: "") }
    }

    private func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        let path = try #require(Self.path(request))
        let (answer, gate) = lock.withLock {
            received.append(request)
            return (pathsToFail.remove(path) == nil ? answers[path] ?? .status(404) : .status(503), gates[path])
        }
        gate?.pass()
        func respond(_ status: Int, _ fields: [String: String] = [:]) -> HTTPURLResponse {
            HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: fields)!
        }
        switch answer {
        case .data(let data, let type, let fields):
            return (respond(200, fields.merging(["Content-Type": type]) { first, _ in first }), data)
        case .status(let status): return (respond(status), Data())
        case .failure(let code): throw URLError(code)
        }
    }
}
