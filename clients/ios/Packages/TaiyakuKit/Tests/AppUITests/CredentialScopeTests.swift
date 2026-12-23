import Foundation
import Testing
import ZIPFoundation
@testable import AppUI
import ArchiveReader
import CoreModels
@testable import DownloadEngine
import OPDSClient
import Storage
import TaiyakuAPI
import TestSupport

/// Sends real requests to two servers on this machine and checks what each one received.
///
/// A `URLProtocol` stub cannot stand in here: it does not remove `Authorization` on a redirect, and it
/// never sees the cookies that `URLSession` adds.
@Suite(.needsLoopback)
struct CredentialScopeTests {
    private static let secret = TaiyakuCredentials.basic(username: "reader", password: "hunter2")
    private static let header = secret.authorizationHeaderValue
    private static let feedType = ["Content-Type": "application/opds+json"]

    private func authorization(for url: URL) -> SourceAuthorization? {
        SourceAuthorization(headerValue: Self.header, sourceURL: url)
    }

    /// The source's server: it refuses a request without the credential, sets a session cookie, and
    /// redirects `/to/<status>/<address>`.
    private func makeSourceServer(
        _ body: @escaping RecordingHTTPServer.Handler = { _ in (200, ["Content-Type": "image/png"], Data("png".utf8)) }
    ) throws -> RecordingHTTPServer {
        try RecordingHTTPServer { request in
            if let redirect = RecordingHTTPServer.redirect(for: request) {
                return redirect
            }
            guard request.headers["authorization"] == Self.header else {
                return (401, [:], Data())
            }
            var (status, headers, data) = body(request)
            headers["Set-Cookie"] = "SESSION=source; Path=/"
            return (status, headers, data)
        }
    }

    private func makeOpenServer(
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "image/png"]
    ) throws -> RecordingHTTPServer {
        try RecordingHTTPServer { request in
            RecordingHTTPServer.redirect(for: request) ?? (status, headers, Data("png".utf8))
        }
    }

    @MainActor
    private func makeEnvironment(
        source: URL,
        kind: SourceKind = .opds,
        database: DatabaseManager? = nil
    ) async throws -> (environment: AppEnvironment, source: Source, directory: URL, defaults: EphemeralUserDefaults) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-credential-scope-\(UUID().uuidString)", isDirectory: true)
        let database = try database ?? DatabaseManager.inMemory()
        let defaults = EphemeralUserDefaults()
        let environment = AppEnvironment(
            database: database,
            downloadManager: DownloadManager(
                downloadStore: DownloadStore(database: database),
                transport: BackgroundURLSessionTransport(
                    sessionIdentifier: "unused",
                    stagingDirectory: directory,
                    configurationOverride: .ephemeral
                ),
                downloadsDirectory: directory.appendingPathComponent("Downloads", isDirectory: true)
            ),
            localStorageDirectory: directory.appendingPathComponent("Local", isDirectory: true),
            epubCacheDirectory: directory.appendingPathComponent("EPUB", isDirectory: true),
            userDefaults: defaults.defaults
        )
        environment.opdsCrawlPatience = .withoutPauses
        let saved = try await environment.saveSource(
            kind: kind,
            name: "Source",
            baseURL: source,
            sourceCredentials: .basic(username: "reader", password: "hunter2")
        )
        return (environment, saved, directory, defaults)
    }

    private func makeBook(sourceID: String, remoteURL: URL) -> (Volume, Edition) {
        let edition = Edition(
            id: "v1:default",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "v1",
            remoteURL: remoteURL
        )
        let volume = Volume(
            id: "v1",
            sourceID: sourceID,
            seriesID: "s1",
            title: "Book",
            mediaKind: .epub,
            editions: [edition]
        )
        return (volume, edition)
    }

    private func makeArchive() throws -> Data {
        let archive = try Archive(accessMode: .create)
        let page = Data("page".utf8)
        try archive.addEntry(with: "001.png", type: .file, uncompressedSize: Int64(page.count)) { position, size in
            page.subdata(in: Int(position)..<Int(position) + size)
        }
        return try #require(archive.data)
    }

    @MainActor
    private func finishedState(_ manager: DownloadManager) async throws -> DownloadState {
        for _ in 0..<500 {
            if let state = manager.downloads.values.first?.state {
                switch state {
                case .completed, .failed:
                    return state
                default:
                    break
                }
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("The download did not end")
        return .remote
    }

    // MARK: - Links

    @Test("Feeds, manifests, pages and covers on another port get no credential and no cookie")
    func linksToAnotherServer() async throws {
        let other = try makeOpenServer(headers: Self.feedType)
        let source = try makeSourceServer { _ in
            (200, Self.feedType, Data("""
            {"metadata":{"title":"Root"},"navigation":[
              {"href":"\(other.url("/partner"))","title":"Partner","type":"application/opds+json"},
              {"href":"/series","title":"Series","type":"application/opds+json"}]}
            """.utf8))
        }
        let auth = authorization(for: source.url("/opds"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }

        let adapter = OPDSAdapter()
        _ = try await adapter.buildLibraryIndex(rootURL: source.url("/opds"), sourceID: "s", authHeader: auth)
        _ = try? await adapter.fetchPublicationManifest(url: other.url("/manifest"), authHeader: auth)
        let pages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: other.url("/page"))], authHeader: auth)
        _ = try await pages.pageData(at: 0)
        _ = try await AuthenticatedSessionPool.shared.data(
            for: CoverImageRequestBuilder.makeRequest(url: other.url("/cover"), authHeader: auth),
            authHeader: auth
        )

        #expect(source.requests.map(\.path) == ["/opds", "/series"])
        #expect(source.requests.allSatisfy { $0.headers["authorization"] == Self.header })
        #expect(source.requests.last?.headers["cookie"] == "SESSION=source")
        #expect(other.requests.map(\.path) == ["/partner", "/manifest", "/page", "/cover"])
        for request in other.requests {
            #expect(request.headers["authorization"] == nil, "\(request.path)")
            #expect(request.headers["cookie"] == nil, "\(request.path)")
        }
    }

    /// Names under `localhost` all lead to this Mac, so every spelling reaches the same listener and the
    /// `Host` header tells which one was asked for.
    @Test("A source whose host is not ASCII signs in, and its links and redirects stay signed in", arguments: [
        "bücher.localhost", "xn--bcher-kva.localhost", "b%C3%BCcher.localhost",
    ])
    @MainActor
    func internationalHost(host: String) async throws {
        let source = try RecordingHTTPServer { request in
            guard request.headers["authorization"] == Self.header else {
                return (401, [:], Data())
            }
            let port = request.headers["host"]?.split(separator: ":").last ?? ""
            switch request.path {
            case "/api/keys":
                return (200, ["Content-Type": "application/json"], Data(#"{"id":1,"name":"iPad","secret":"tyk_new"}"#.utf8))
            case "/unicode-redirect":
                return (302, ["Location": "http://bücher.localhost:\(port)/end"], Data())
            case "/relative-redirect":
                return (302, ["Location": "/end"], Data())
            case "/opds":
                return (200, Self.feedType, Data("""
                {"metadata":{"title":"Root"},"navigation":[
                  {"href":"/relative","title":"A","type":"application/opds+json"},
                  {"href":"http://bücher.localhost:\(port)/unicode","title":"B","type":"application/opds+json"},
                  {"href":"http://xn--bcher-kva.localhost:\(port)/punycode","title":"C","type":"application/opds+json"},
                  {"href":"http://b%C3%BCcher.localhost:\(port)/encoded","title":"D","type":"application/opds+json"}]}
                """.utf8))
            default:
                return (200, Self.feedType, Data(#"{"metadata":{"title":"Child"}}"#.utf8))
            }
        }
        let client = TaiyakuClient(baseURL: source.url("", host: host), credentials: Self.secret)
        _ = try await client.mintAPIKey(name: "iPad")

        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds", host: host))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let stored = try #require(try CatalogStore(database: environment.database).fetchSources().first { $0.id == saved.id })
        let auth = SourceAuthorization(headerValue: Self.header, sourceURL: stored.baseURL)
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        let root = try #require(stored.baseURL)
        _ = try await OPDSAdapter().buildLibraryIndex(rootURL: root, sourceID: "s", authHeader: auth)
        for path in ["/unicode-redirect", "/relative-redirect"] {
            let (_, response) = try await AuthenticatedSessionPool.shared.data(
                for: URLRequest(url: source.url(path, host: host), authorization: auth),
                authHeader: auth
            )
            #expect((response as? HTTPURLResponse)?.statusCode == 200)
        }

        #expect(Set(source.requests.map(\.path)) == [
            "/api/keys", "/opds", "/relative", "/unicode", "/punycode", "/encoded",
            "/unicode-redirect", "/relative-redirect", "/end",
        ])
        for request in source.requests {
            #expect(request.headers["authorization"] == Self.header, "\(request.path)")
        }
    }

    @Test("A host that only looks like the source's gets nothing")
    func lookalikeHost() async throws {
        let source = try makeOpenServer()
        let auth = authorization(for: source.url("/opds", host: "bücher.localhost"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        for host in ["bucher.localhost", "b\u{438}cher.localhost", "xn--bcher-kvb.localhost"] {
            let link = source.url("/cover", host: host)
            let redirect = source.redirecting(302, to: link.absoluteString, host: "bücher.localhost")
            for url in [link, redirect] {
                _ = try await AuthenticatedSessionPool.shared.data(
                    for: URLRequest(url: url, authorization: auth),
                    authHeader: auth
                )
            }
        }
        let covers = source.requests.filter { $0.path == "/cover" }
        #expect(covers.count == 6)
        #expect(covers.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
        #expect(source.requests.filter { $0.path.hasPrefix("/redirect") }.allSatisfy { $0.headers["authorization"] == Self.header })
    }

    @Test("A refusal by a linked server names that server, not the password", arguments: [401, 403])
    @MainActor
    func refusalByLinkedServer(status: Int) async throws {
        let other = try makeOpenServer(status: status)
        let (environment, source, directory, defaults) = try await makeEnvironment(source: URL(string: "http://127.0.0.1:9/opds")!)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let (volume, edition) = makeBook(sourceID: source.id, remoteURL: other.url("/book.epub"))

        do {
            _ = try await environment.resolveLocalEPUBFile(for: volume, edition: edition)
            Issue.record("The book opened")
        } catch {
            #expect(error.localizedDescription.contains("leads to another server, 127.0.0.1:\(other.port)"))
        }

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("The download did not fail")
            return
        }
        #expect(reason.contains("leads to another server, 127.0.0.1:\(other.port)"))

        #expect(other.requests.count == 2)
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
    }

    private static let bookFeed = Data("""
    {"metadata":{"title":"Books"},"publications":[
      {"metadata":{"title":"A Book","identifier":"book"},"links":[
        {"rel":"http://opds-spec.org/acquisition","href":"/book.cbz","type":"application/vnd.comicbook+zip"}]}]}
    """.utf8)

    enum WayToLinkedCatalog: CaseIterable, Sendable { case navigation, group, nextPage, nextPageOfAList, redirect }

    @Test("Books of a linked catalog stay when its server refuses, the rest is read, and the notice names that server",
          arguments: WayToLinkedCatalog.allCases, [401, 403])
    @MainActor
    func refusedLinkedCatalog(way: WayToLinkedCatalog, status: Int) async throws {
        let isRefusing = AppUITestBox(false)
        let other = try RecordingHTTPServer { _ in
            isRefusing.get() ? (status, [:], Data()) : (200, Self.feedType, Self.bookFeed)
        }
        let partner = other.url("/partner").absoluteString
        let source = try makeSourceServer { request in
            if way == .redirect, request.path == "/list" {
                return (302, ["Location": partner], Data())
            }
            if request.path == "/gamma" {
                return (200, Self.feedType, Data(String(decoding: Self.bookFeed, as: UTF8.self)
                    .replacingOccurrences(of: #""identifier":"book""#, with: #""identifier":"new""#).utf8))
            }
            let link = { (address: String, rel: String, title: String) in
                #"{"rel":"\#(rel)","href":"\#(address)","title":"\#(title)","type":"application/opds+json"}"#
            }
            let linked = link(partner, "subsection", "Partner")
            // The source gains a list at the time the linked server begins to refuse.
            let new = request.path == "/opds" && isRefusing.get() ? [link("/gamma", "subsection", "Gamma")] : []
            let (navigation, others) = switch (way, request.path) {
            case (.navigation, _): ([linked], "")
            case (.group, _): ([], #","groups":[{"metadata":{"title":"Group"},"navigation":[\#(linked)]}]"#)
            case (.nextPage, _), (.nextPageOfAList, "/list"): ([], #","links":[\#(link(partner, "next", "Next"))]"#)
            case (.nextPageOfAList, _), (.redirect, _): ([link("/list", "subsection", "Partner")], "")
            }
            return (200, Self.feedType, Data("""
            {"metadata":{"title":"Catalog"},"navigation":[\((navigation + new).joined(separator: ","))]\(others)}
            """.utf8))
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: source.url("/opds"))) }

        await environment.refreshSourceReportingError(saved)
        let stored = environment.series
        #expect(stored.count == 1)
        #expect(environment.refreshNotices(for: .all).isEmpty)

        isRefusing.set(true)
        for isAutomatic in [true, false] {
            if isAutomatic {
                await environment.refreshOnForegroundIfNeeded(now: Date().addingTimeInterval(3600))
            } else {
                await environment.refreshSourceReportingError(saved)
            }
            #expect(environment.series.count == 2)
            #expect(stored.allSatisfy { old in environment.series.contains { $0.id == old.id } })
            #expect(environment.series.map(\.title).contains("Gamma"))
            let notice = try #require(environment.refreshNotices(for: .all).first)
            #expect(notice.message.contains("One list could not be read."))
            #expect(notice.message.contains("127.0.0.1:\(other.port)"))
            #expect(notice.message.hasSuffix(
                way == .redirect ? "Check the source's address." : "use that name in the source's address."
            ))
            #expect(environment.lastErrorMessage == nil)
            environment.closeRefreshNotice(sourceID: saved.id)
        }
        #expect(other.requests.count == 3)
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil })
    }

    /// Another port of the source's host gets a second try like the source itself, but no sign-in.
    @Test("Every request of a refresh carries the sign-in to the source's server, each further try too, and none does elsewhere",
          arguments: ["127.0.0.1", "localhost"])
    @MainActor
    func signInDuringARefresh(linkedHost: String) async throws {
        let other = try RecordingHTTPServer { request in
            request.path == "/partner"
                ? (200, Self.feedType, Data(#"{"metadata":{"title":"P"},"links":[{"rel":"next","href":"/partner/2"}]}"#.utf8))
                : (503, ["Retry-After": "0"], Data())
        }
        let partner = other.url("/partner", host: linkedHost).absoluteString
        let tries = AppUITestBox<[String: Int]>([:])
        let source = try makeSourceServer { request in
            var number = 0
            tries.modify {
                $0[request.path, default: 0] += 1
                number = $0[request.path, default: 0]
            }
            switch request.path {
            case "/busy" where number < 3:
                return (503, ["Retry-After": "1"], Data())
            // A lost request is sent once more. A list for which that one is lost too is read again after the others.
            case "/lost" where number < 2, "/late" where number < 3:
                return RecordingHTTPServer.brokenOff
            case "/busy", "/lost", "/late", "/opds/2":
                return (200, Self.feedType, Self.bookFeed)
            default:
                return (200, Self.feedType, Data("""
                {"metadata":{"title":"Root"},"links":[{"rel":"next","href":"/opds/2"}],"navigation":[
                  {"href":"/busy","title":"Busy","type":"application/opds+json"},
                  {"href":"/lost","title":"Lost","type":"application/opds+json"},
                  {"href":"/late","title":"Late","type":"application/opds+json"},
                  {"href":"\(partner)","title":"Partner","type":"application/opds+json"}]}
                """.utf8))
            }
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: source.url("/opds"))) }

        await environment.refreshSourceReportingError(saved)
        #expect(tries.get() == ["/opds": 1, "/opds/2": 1, "/busy": 3, "/lost": 2, "/late": 3])
        #expect(source.requests.allSatisfy { $0.headers["authorization"] == Self.header })
        #expect(source.requests.dropFirst().allSatisfy { $0.headers["cookie"] == "SESSION=source" })
        let secondTry = linkedHost == "127.0.0.1" ? ["/partner/2"] : []
        #expect(other.requests.map(\.path) == ["/partner", "/partner/2"] + secondTry)
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
    }

    @Test("A list that the source's own server forbids is left out, and the others are read")
    @MainActor
    func forbiddenListOfTheSource() async throws {
        let source = try makeSourceServer { request in
            switch request.path {
            case "/closed": (403, [:], Data())
            case "/open": (200, Self.feedType, Self.bookFeed)
            default: (200, Self.feedType, Data("""
                {"metadata":{"title":"Root"},"navigation":[
                  {"href":"/closed","title":"Closed","type":"application/opds+json"},
                  {"href":"/open","title":"Open","type":"application/opds+json"}]}
                """.utf8))
            }
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: source.url("/opds"))) }

        await environment.refreshSourceReportingError(saved)
        #expect(source.requests.contains { $0.path == "/closed" })
        #expect(environment.series.map(\.title) == ["Open"])
        #expect(environment.lastErrorMessage == nil)
    }

    /// A server can write its links with a name of its own that is not the one in the source's address.
    @Test("A catalog that the server links under another name says which name to use")
    @MainActor
    func sameServerUnderAnotherName() async throws {
        let source = try makeSourceServer { request in
            let port = request.headers["host"]?.split(separator: ":").last ?? ""
            return (200, Self.feedType, Data("""
            {"metadata":{"title":"Root"},"navigation":[
              {"href":"http://localhost:\(port)/series","title":"Series","type":"application/opds+json"}]}
            """.utf8))
        }
        let auth = authorization(for: source.url("/opds"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        let index = try await OPDSAdapter().buildLibraryIndex(
            rootURL: source.url("/opds"),
            sourceID: "s",
            authHeader: auth
        )
        #expect(index.gaps.failedFeeds == 1)
        let reason = try #require(index.gaps.failureReason)
        #expect(reason.contains("leads to another server, localhost:\(source.port)"))
        #expect(reason.contains("use that name in the source's address"))
        #expect(source.requests.last?.headers["authorization"] == nil)
    }

    @Test("Two servers on one host with the same password do not share a session cookie")
    func cookiesStayWithTheirServer() async throws {
        let first = try makeSourceServer()
        let second = try makeSourceServer()
        let firstAuth = authorization(for: first.url("/"))
        let secondAuth = authorization(for: second.url("/"))
        let pool = AuthenticatedSessionPool()
        for (server, auth) in [(first, firstAuth), (second, secondAuth)] {
            _ = try await pool.data(for: URLRequest(url: server.url("/a"), authorization: auth), authHeader: auth)
        }
        #expect(second.requests.map { $0.headers["cookie"] } == [nil])
    }

    /// The comic reader asks for a page fitted to the screen, and for the original of a long strip as well.
    @Test("A page and its original are asked for with the sign-in, and neither takes it to another server")
    @MainActor
    func pagesAndTheirOriginals() async throws {
        let other = try makeOpenServer()
        let away = other.url("/page").absoluteString
        let source = try makeSourceServer { request in
            request.path.contains("/pages/1")
                ? (302, ["Location": away], Data())
                : (200, ["Content-Type": "image/png"], Data("png".utf8))
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { try? environment.deleteSource(saved) }
        let (volume, _) = makeBook(sourceID: saved.id, remoteURL: source.url("/unused"))
        let pages = try #require(environment.makePageProvider(for: volume, edition: Edition(
            id: "v1:raw", key: "raw", label: "CBZ", pageCount: 2, isDefault: true, mediaKind: .comic, volumeID: "v1"
        )))

        for index in 0...1 {
            _ = try await pages.pageData(at: index)
            _ = try await pages.originalPageData(at: index)
        }

        #expect(source.requests.map { $0.path.components(separatedBy: "/pages/").last } == ["0?w=2200", "0", "1?w=2200", "1"])
        #expect(source.requests.allSatisfy { $0.headers["authorization"] == Self.header })
        #expect(source.requests.dropFirst().allSatisfy { $0.headers["cookie"] == "SESSION=source" })
        #expect(other.requests.count == 2)
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
    }

    // MARK: - A gate in front of a Taiyaku server

    /// Answers a request without its cookie with the cookie and the same address again. The server behind it
    /// has an empty library.
    private func makeGate(needsSignIn: Bool = true) throws -> RecordingHTTPServer {
        let server = DirectionServer()
        return try RecordingHTTPServer { request in
            if needsSignIn, request.headers["authorization"] != Self.header {
                return (401, [:], Data())
            }
            guard request.headers["cookie"]?.contains("GATE=open") == true else {
                return (302, ["Location": request.path, "Set-Cookie": "GATE=open; Path=/"], Data())
            }
            if let redirect = RecordingHTTPServer.redirect(for: request) {
                return redirect
            }
            switch request.path {
            case "/api/works":
                return (200, ["Content-Type": "application/json"], Data("[]".utf8))
            case "/api/keys":
                return (200, ["Content-Type": "application/json"], Data(#"{"id":1,"name":"iPad","secret":"tyk_new"}"#.utf8))
            case let path where path.hasPrefix("/api/library"):
                return (404, [:], Data())
            case let path where path.hasPrefix("/api/me"):
                return server.reply(to: request)
            default:
                return (200, ["Content-Type": "image/png"], Data("png".utf8))
            }
        }
    }

    @Test("A Taiyaku server is reached through a gate that needs a cookie, with and without a sign-in", arguments: [true, false])
    @MainActor
    func taiyakuBehindAGate(needsSignIn: Bool) async throws {
        let gate = try makeGate(needsSignIn: needsSignIn)
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: gate.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        var source = saved
        if !needsSignIn {
            source = try await environment.saveSource(
                existingID: saved.id, kind: .taiyaku, name: "Source", baseURL: gate.url(""), sourceCredentials: nil
            )
        }
        defer { try? environment.deleteSource(source) }

        let credentials = needsSignIn ? SourceCredentials.basic(username: "reader", password: "hunter2") : nil
        _ = try await environment.testConnection(kind: .taiyaku, baseURL: gate.url(""), sourceCredentials: credentials)
        if needsSignIn {
            let key = try await environment.mintTaiyakuAPIKey(
                baseURL: gate.url(""), username: "reader", password: "hunter2", deviceName: "iPad"
            )
            #expect(key == "tyk_new")
        }
        #expect(gate.requests.last?.headers["cookie"] == "GATE=open")

        let tried = gate.requests.count
        let auth = environment.authHeader(for: source)
        let cover = CoverImageRequestBuilder.makeRequest(url: gate.url("/cover"), authHeader: auth)
        _ = try await AuthenticatedSessionPool.shared.data(for: cover, authHeader: auth)
        #expect(
            gate.requests.dropFirst(tried).map { $0.headers["cookie"] } == [nil, "GATE=open"],
            "A connection test leaves no cookie behind"
        )

        let opened = gate.requests.count
        try await environment.refreshSource(source)
        let (volume, edition) = makeBook(sourceID: source.id, remoteURL: gate.url("/book.epub"))
        let pages = try #require(environment.makePageProvider(for: volume, edition: Edition(
            id: "v1:raw", key: "raw", label: "CBZ", pageCount: 1, isDefault: true, mediaKind: .comic, volumeID: "v1"
        )))
        _ = try await pages.pageData(at: 0)
        _ = try? await environment.resolveLocalEPUBFile(for: volume, edition: edition)
        let later = gate.requests.dropFirst(opened)
        #expect(Set(later.map(\.path)).isSuperset(of: ["/api/works", "/book.epub"]))
        #expect(Set(later.map(\.route)).isSuperset(of: DirectionServer.routes))
        #expect(later.contains { $0.path.contains("/pages/0") })
        #expect(later.allSatisfy { $0.headers["cookie"] == "GATE=open" })
        #expect(HTTPCookieStorage.shared.cookies(for: gate.url("/"))?.contains { $0.name == "GATE" } != true)
    }

    @Test("A Taiyaku server's cookie does not reach another server on its host")
    @MainActor
    func taiyakuCookieStaysWithItsServer() async throws {
        let gate = try makeGate()
        let other = try makeOpenServer()
        let client = TaiyakuClient(baseURL: gate.url(""), credentials: Self.secret)
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: gate.url(""))) }
        _ = try await client.fetchPageData(work: "a", edition: "raw", index: 0)
        #expect(gate.requests.last?.headers["cookie"] == "GATE=open")

        _ = try await AuthenticatedSessionPool.shared.data(
            for: client.authorizedRequest(for: other.url("/linked")),
            authHeader: authorization(for: gate.url(""))
        )
        _ = try await AuthenticatedSessionPool.shared.data(
            for: client.authorizedRequest(for: gate.redirecting(302, to: other.url("/redirected").absoluteString)),
            authHeader: authorization(for: gate.url(""))
        )
        let neighbour = TaiyakuClient(baseURL: other.url(""), credentials: Self.secret)
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: other.url(""))) }
        _ = try await neighbour.fetchPageData(work: "a", edition: "raw", index: 0)
        #expect(other.requests.count == 3)
        #expect(other.requests.allSatisfy { $0.headers["cookie"] == nil })
    }

    enum SourceChange: CaseIterable, Sendable { case renamed, moved, newPassword, deleted }

    @Test("A source's cookies are gone once it is edited or deleted", arguments: [SourceKind.taiyaku, .opds], SourceChange.allCases)
    @MainActor
    func cookiesEndWithTheSource(kind: SourceKind, change: SourceChange) async throws {
        let server = try makeSourceServer()
        let (environment, source, directory, defaults) = try await makeEnvironment(source: server.url("/opds"), kind: kind)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let auth = try #require(environment.authHeader(for: source))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        func ask() async throws -> String? {
            _ = try await AuthenticatedSessionPool.shared.data(
                for: URLRequest(url: server.url("/cover"), authorization: auth),
                authHeader: auth
            )
            return server.requests.last?.headers["cookie"]
        }
        _ = try await ask()
        #expect(try await ask() == "SESSION=source")

        switch change {
        case .renamed, .moved, .newPassword:
            _ = try await environment.saveSource(
                existingID: source.id,
                kind: kind,
                name: change == .renamed ? "Renamed" : "Source",
                baseURL: change == .moved ? URL(string: "http://127.0.0.1:9/opds") : source.baseURL,
                sourceCredentials: .basic(username: "reader", password: "new"),
                replaceCredentials: change == .newPassword
            )
        case .deleted:
            try environment.deleteSource(source)
        }
        #expect(try await ask() == nil)
    }

    enum EditDuringRefresh: CaseIterable, Sendable {
        case address, path, addressAndPassword, password, name

        var movesSource: Bool { self != .password && self != .name }
        var changesPassword: Bool { self == .password || self == .addressAndPassword }
    }

    /// Waiting positions go on to the same address with the password that is stored now. The catalog is for the
    /// refresh after the edit.
    @Test("A refresh that began before an edit does not read the catalog, and after a move asks the old address for nothing more",
          arguments: EditDuringRefresh.allCases)
    @MainActor
    func refreshDuringAnEdit(edit: EditDuringRefresh) async throws {
        let allowAnswer = DispatchSemaphore(value: 0)
        let oldServer = try RecordingHTTPServer { _ in
            _ = allowAnswer.wait(timeout: .now() + 10)
            allowAnswer.signal()
            // 503 leaves pending rows waiting (unlike a permanent 404, which clears needsSync).
            return (503, [:], Data())
        }
        let newServer = try makeOpenServer()
        let (environment, source, directory, defaults) = try await makeEnvironment(source: oldServer.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        for name in ["a", "b"] {
            try environment.progressStore.saveProgress(
                ReadingProgress(volumeID: "\(source.id):work:\(name)", editionKey: "raw", pageIndex: 3, totalPages: 9),
                needsSync: true
            )
        }

        let refresh = Task { await environment.refreshSourceReportingError(source) }
        for _ in 0..<500 where oldServer.requests.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(oldServer.requests.count == 1)
        let newAddress = switch edit {
        case .address, .addressAndPassword: newServer.url("")
        case .path: oldServer.url("/new")
        case .password, .name: oldServer.url("")
        }
        _ = try await environment.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: edit == .name ? "Renamed" : "Source",
            baseURL: newAddress,
            sourceCredentials: .basic(username: "reader", password: "new"),
            replaceCredentials: edit.changesPassword
        )
        allowAnswer.signal()
        await refresh.value

        let askedAfter = oldServer.requests.dropFirst()
        if edit.movesSource {
            #expect(askedAfter.isEmpty)
        } else {
            let password = edit.changesPassword ? "new" : "hunter2"
            let header = TaiyakuCredentials.basic(username: "reader", password: password).authorizationHeaderValue
            #expect(askedAfter.count == 1)
            #expect(askedAfter.allSatisfy { $0.path.hasPrefix("/api/works/") })
            #expect(askedAfter.allSatisfy { $0.headers["authorization"] == header })
        }
        #expect(environment.lastErrorMessage == nil)
        #expect(newServer.requests.isEmpty)
        #expect(try environment.progressStore.fetchUnsyncedProgress().count == 2)
    }

    @Test("A refresh that is reading a catalog when its source is edited asks for nothing more, stores nothing and says nothing",
          arguments: EditDuringRefresh.allCases)
    @MainActor
    func crawlDuringAnEdit(edit: EditDuringRefresh) async throws {
        let allowAnswers = DispatchSemaphore(value: 0)
        // More lists than a refresh asks for at once. The first has a book, the others wait.
        let lists = (0..<12).map { #"{"href":"/list/\#($0)","title":"List \#($0)","type":"application/opds+json"}"# }
        let oldServer = try RecordingHTTPServer { request in
            if request.path == "/opds" {
                return (200, Self.feedType, Data(#"{"metadata":{"title":"Root"},"navigation":[\#(lists.joined(separator: ","))]}"#.utf8))
            }
            if request.path != "/list/0" {
                _ = allowAnswers.wait(timeout: .now() + 30)
                allowAnswers.signal()
            }
            return (200, Self.feedType, Self.bookFeed)
        }
        let newServer = try makeOpenServer()
        let (environment, source, directory, defaults) = try await makeEnvironment(source: oldServer.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }

        let refresh = Task { await environment.refreshSourceReportingError(source) }
        // The root, the first list, and as many others as it asks for at once.
        for _ in 0..<500 where oldServer.requests.count < 8 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(oldServer.requests.count == 8)
        let newAddress = switch edit {
        case .address, .addressAndPassword: newServer.url("/opds")
        case .path: oldServer.url("/new")
        case .password, .name: oldServer.url("/opds")
        }
        _ = try await environment.saveSource(
            existingID: source.id,
            kind: .opds,
            name: edit == .name ? "Renamed" : "Source",
            baseURL: newAddress,
            sourceCredentials: .basic(username: "reader", password: "new"),
            replaceCredentials: edit.changesPassword
        )
        allowAnswers.signal()
        await refresh.value
        // Long enough for a request that the answers would lead to.
        try await Task.sleep(for: .milliseconds(200))

        #expect(oldServer.requests.count == 8)
        #expect(newServer.requests.isEmpty)
        #expect(try environment.catalogStore.fetchSeries(sourceID: source.id, includeEPUBOnly: true).isEmpty)
        #expect(environment.series.isEmpty)
        #expect(environment.lastErrorMessage == nil)
        #expect(environment.refreshNotices(for: .all).isEmpty)
    }

    @Test(
        "A refresh that is given a source as it was before a move asks the new address alone, with the new password",
        arguments: [SourceKind.taiyaku, .opds], ["http://127.0.0.1:9/opds", "/opds/v2", "/opds/"]
    )
    @MainActor
    func refreshOfASourceThatHasMoved(kind: SourceKind, newAddress: String) async throws {
        let oldServer = try makeOpenServer()
        let (environment, source, directory, defaults) = try await makeEnvironment(source: oldServer.url("/opds"), kind: kind)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        _ = try await environment.saveSource(
            existingID: source.id,
            kind: kind,
            name: "Source",
            baseURL: URL(string: newAddress, relativeTo: oldServer.url(""))?.absoluteURL,
            sourceCredentials: .basic(username: "reader", password: "new")
        )
        await environment.refreshSourceReportingError(source)

        // The server is the same one when only the path is new.
        let newPassword = TaiyakuCredentials.basic(username: "reader", password: "new").authorizationHeaderValue
        #expect(oldServer.requests.isEmpty == newAddress.hasPrefix("http"))
        #expect(oldServer.requests.allSatisfy { $0.headers["authorization"] == newPassword })
        if !newAddress.hasPrefix("http") {
            #expect(oldServer.requests.allSatisfy { $0.path.hasPrefix(newAddress) })
        }
    }

    // MARK: - Reading directions

    @Test("Directions are read and sent through a redirect with the credential", arguments: [301, 302, 307, 308])
    func directionsThroughRedirect(status: Int) async throws {
        let server = DirectionServer()
        let source = try RecordingHTTPServer { request in
            request.path.hasPrefix("/moved")
                ? server.reply(to: request)
                : (status, ["Location": "/moved\(request.path)"], Data())
        }
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: authorization(for: source.url(""))) }
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        _ = try await client.fetchDirectionUserID()
        try await client.putDirection(DirectionWrite(
            target: .series(5), direction: .ltr, seed: false, writer: UUID().uuidString.lowercased(), sequence: 1
        ))
        _ = try await client.fetchDirections()
        #expect(server.directions == [.series(5): .ltr])
        #expect(source.requests.map(\.method) == ["GET", "GET", "PUT", "PUT", "GET", "GET"])
        #expect(source.requests.allSatisfy { $0.headers["authorization"] == Self.header })
    }

    /// A 404 from the source's own server means that it knows no directions, or that the series is gone.
    @Test("A direction request sent on to another server carries nothing there, and the choice waits", arguments: DirectionServer.routes)
    @MainActor
    func directionsRedirectedAway(route: String) async throws {
        let other = try makeOpenServer(status: 404, headers: ["Content-Type": "text/html"])
        let server = DirectionServer()
        let source = try RecordingHTTPServer { request in
            var (status, headers, body) = server.reply(to: request)
            headers["Set-Cookie"] = "SESSION=source; Path=/"
            return (status, headers, body)
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { try? environment.deleteSource(saved) }
        let directions = environment.directionCoordinator
        directions.autoSyncOnEdit = false
        await directions.sync(source: saved)

        server.redirects[route] = other.url("/elsewhere").absoluteString
        try directions.set(.ltr, for: .series(5), source: saved)
        await directions.sync(source: saved)
        #expect(other.requests.map(\.method) == [String(route.prefix(3))])
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
        #expect(!directions.isLocalOnly(saved))
        #expect(directions.choice(for: DirectionContext(target: .series(5)), source: saved).override == .ltr)

        server.redirects = [:]
        await directions.sync(source: saved)
        #expect(server.directions[.series(5)] == .ltr)
    }

    enum ForeignDirectionReply: CaseIterable, Sendable {
        case plainText404
        case json404
        case noAuthHTML404
        case noContent204
        case noAuthNoContent204

        var needsSignIn: Bool {
            switch self {
            case .plainText404, .json404, .noContent204: true
            case .noAuthHTML404, .noAuthNoContent204: false
            }
        }

        var status: Int {
            switch self {
            case .plainText404, .json404, .noAuthHTML404: 404
            case .noContent204, .noAuthNoContent204: 204
            }
        }

        var headers: [String: String] {
            switch self {
            case .plainText404: ["Content-Type": "text/plain"]
            case .json404: ["Content-Type": "application/json"]
            case .noAuthHTML404: ["Content-Type": "text/html"]
            case .noContent204, .noAuthNoContent204: [:]
            }
        }
    }

    @Test(
        "A foreign redirect returning non-HTML 404, no-auth HTML 404, or 204 keeps pending direction writes",
        arguments: DirectionServer.routes
    )
    @MainActor
    func directionsRedirectedToNonHTML404Or204KeepPendingChoices(route: String) async throws {
        for reply in ForeignDirectionReply.allCases {
            let other = try RecordingHTTPServer { _ in (reply.status, reply.headers, Data()) }
            let server = DirectionServer()
            let source = try RecordingHTTPServer { request in
                var (status, headers, body) = server.reply(to: request)
                headers["Set-Cookie"] = "SESSION=source; Path=/"
                return (status, headers, body)
            }
            let (environment, initial, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: .taiyaku)
            defer {
                defaults.cleanup()
                try? FileManager.default.removeItem(at: directory)
            }
            let saved: Source
            if reply.needsSignIn {
                saved = initial
            } else {
                saved = try await environment.saveSource(
                    existingID: initial.id,
                    kind: .taiyaku,
                    name: "Source",
                    baseURL: source.url(""),
                    sourceCredentials: nil,
                    replaceCredentials: true
                )
            }
            defer { try? environment.deleteSource(saved) }
            let directions = environment.directionCoordinator
            directions.autoSyncOnEdit = false
            await directions.sync(source: saved)

            server.redirects[route] = other.url("/elsewhere").absoluteString
            try directions.set(.ltr, for: .series(5), source: saved)
            await directions.sync(source: saved)

            let scope = DirectionScope.remote(sourceID: saved.id, serverURL: source.url(""), userID: DirectionServer.userID)
            #expect(other.requests.map(\.method) == [String(route.prefix(3))], "\(route) \(reply)")
            #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil }, "\(route) \(reply)")
            #expect(!directions.isLocalOnly(saved), "\(route) \(reply)")
            #expect(directions.choice(for: DirectionContext(target: .series(5)), source: saved).override == .ltr, "\(route) \(reply)")
            if route == "GET /api/me/reading-direction" {
                // PUT succeeded before the post-drain canonical GET redirected, so the choice is already saved.
                #expect(server.directions[.series(5)] == .ltr, "\(route) \(reply)")
            } else {
                #expect(try environment.directionStore.hasPendingWrites(in: scope) == true, "\(route) \(reply)")
            }

            server.redirects = [:]
            await directions.sync(source: saved)
            #expect(!directions.isLocalOnly(saved), "\(route) \(reply)")
            #expect(server.directions[.series(5)] == .ltr, "\(route) \(reply)")
            #expect(try environment.directionStore.hasPendingWrites(in: scope) == false, "\(route) \(reply)")
        }
    }

    @Test(
        "A direction request bounced through another server back to the source keeps pending writes",
        arguments: DirectionServer.routes
    )
    @MainActor
    func directionsBouncedThroughForeignServerKeepPendingChoices(route: String) async throws {
        for bouncedStatus in [404, 204] {
            let other = try makeOpenServer()
            let server = DirectionServer()
            let source = try RecordingHTTPServer { request in
                if request.path == "/bounced" {
                    let headers = bouncedStatus == 404 ? ["Content-Type": "text/plain"] : [:]
                    return (bouncedStatus, headers, Data())
                }
                var (status, headers, body) = server.reply(to: request)
                headers["Set-Cookie"] = "SESSION=source; Path=/"
                return (status, headers, body)
            }
            let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: .taiyaku)
            defer {
                defaults.cleanup()
                try? FileManager.default.removeItem(at: directory)
            }
            defer { try? environment.deleteSource(saved) }
            let directions = environment.directionCoordinator
            directions.autoSyncOnEdit = false
            await directions.sync(source: saved)

            server.redirects[route] = other.redirecting(307, to: source.url("/bounced").absoluteString).absoluteString
            try directions.set(.ltr, for: .series(5), source: saved)
            await directions.sync(source: saved)

            let scope = DirectionScope.remote(sourceID: saved.id, serverURL: source.url(""), userID: DirectionServer.userID)
            let bouncedRequests = source.requests.filter { $0.path == "/bounced" }
            #expect(other.requests.count == 1, "\(route) \(bouncedStatus)")
            #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil }, "\(route) \(bouncedStatus)")
            #expect(bouncedRequests.count == 1, "\(route) \(bouncedStatus)")
            #expect(bouncedRequests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil }, "\(route) \(bouncedStatus)")
            #expect(!directions.isLocalOnly(saved), "\(route) \(bouncedStatus)")
            #expect(directions.choice(for: DirectionContext(target: .series(5)), source: saved).override == .ltr, "\(route) \(bouncedStatus)")
            if route == "GET /api/me/reading-direction" {
                #expect(server.directions[.series(5)] == .ltr, "\(route) \(bouncedStatus)")
            } else {
                #expect(try environment.directionStore.hasPendingWrites(in: scope) == true, "\(route) \(bouncedStatus)")
            }

            server.redirects = [:]
            await directions.sync(source: saved)
            #expect(!directions.isLocalOnly(saved), "\(route) \(bouncedStatus)")
            #expect(server.directions[.series(5)] == .ltr, "\(route) \(bouncedStatus)")
            #expect(try environment.directionStore.hasPendingWrites(in: scope) == false, "\(route) \(bouncedStatus)")
        }
    }

    enum EditDuringSync: CaseIterable, Sendable {
        case address, path, addressAndPassword, password, name, deletion

        var movesSource: Bool { self == .path || movesToAnotherServer }
        var movesToAnotherServer: Bool { self == .address || self == .addressAndPassword }
        var changesPassword: Bool { self == .password || self == .addressAndPassword }
    }

    @Test(
        "A choice that is being sent when its source is edited reaches no other server, and waits for a new password",
        arguments: DirectionServer.routes, EditDuringSync.allCases
    )
    @MainActor
    func directionsDuringAnEdit(slowRoute: String, edit: EditDuringSync) async throws {
        let (old, new) = (DirectionServer(), DirectionServer())
        let oldServer = try RecordingHTTPServer { ($0.path.hasPrefix("/new") ? new : old).reply(to: $0) }
        let newServer = try RecordingHTTPServer { new.reply(to: $0) }
        let (environment, source, directory, defaults) = try await makeEnvironment(source: oldServer.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let directions = environment.directionCoordinator
        directions.autoSyncOnEdit = false
        await directions.sync(source: source)
        let choice = DirectionContext(target: .series(5))
        try directions.set(.ltr, for: .series(5), source: source)

        old.hold(slowRoute)
        let sync = Task { await directions.sync(source: source) }
        try await old.waitUntilHolding()
        let askedBefore = oldServer.requests.count
        var edited: Source?
        if edit == .deletion {
            try environment.deleteSource(source)
        } else {
            let newAddress = edit.movesToAnotherServer ? newServer.url("") : oldServer.url(edit == .path ? "/new" : "")
            edited = try await environment.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: edit == .name ? "Renamed" : "Source",
                baseURL: newAddress,
                sourceCredentials: .basic(username: "reader", password: "new"),
                replaceCredentials: edit.changesPassword
            )
        }
        let left = DirectionScope.remote(sourceID: source.id, serverURL: oldServer.url(""), userID: DirectionServer.userID)
        // The next sync of the new address removes these choices too, so only this moment shows the edit does.
        if edit.movesSource || edit == .deletion {
            #expect(try !environment.directionStore.hasPendingWrites(in: left))
            #expect(try environment.directionStore.choices(in: left).isEmpty)
        }
        if let edited, edit.movesToAnotherServer {
            await directions.sync(source: edited)
            #expect(newServer.requests.contains { $0.route == "GET /api/me" })
            #expect(old.isHolding, "The new address does not wait for an answer of the old server")
        }
        old.release()
        await sync.value
        if let edited {
            await directions.sync(source: edited)
        }
        defer { if let edited { try? environment.deleteSource(edited) } }

        let password = edit.changesPassword ? "new" : "hunter2"
        let header = TaiyakuCredentials.basic(username: "reader", password: password).authorizationHeaderValue
        let askedAfter = Array(oldServer.requests.dropFirst(askedBefore))
        #expect((askedAfter + newServer.requests).allSatisfy { $0.headers["authorization"] == header })
        #expect(new.directions[.series(5)] == nil)
        switch edit {
        case .address, .addressAndPassword, .path:
            #expect(askedAfter.allSatisfy { $0.path.hasPrefix("/new") })
            #expect(askedAfter.isEmpty != (edit == .path))
            #expect(try directions.choice(for: choice, source: #require(edited)).override == nil)
        case .password, .name:
            #expect(old.directions[.series(5)] == .ltr)
            #expect(try directions.choice(for: choice, source: #require(edited)).override == .ltr)
            // The server tells a repeated write from a new one by its number.
            #expect(Set(oldServer.requests.filter { $0.method == "PUT" }.map(\.body)).count == 2)
        case .deletion:
            #expect(askedAfter.isEmpty)
        }
        // The answer that came after the edit has stored nothing there either.
        if edit.movesSource || edit == .deletion {
            #expect(try !environment.directionStore.hasPendingWrites(in: left))
            #expect(try environment.directionStore.choices(in: left).isEmpty)
        }
    }

    @Test("A refresh that ends after its source moved asks no one for directions, and the next only the new address", arguments: [200, 500])
    @MainActor
    func directionsAfterALateRefresh(catalogStatus: Int) async throws {
        let (old, new) = (DirectionServer(catalogStatus: catalogStatus), DirectionServer())
        let oldServer = try RecordingHTTPServer { old.reply(to: $0) }
        let newServer = try RecordingHTTPServer { new.reply(to: $0) }
        let (environment, source, directory, defaults) = try await makeEnvironment(source: oldServer.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }

        old.hold("GET /api/works")
        let refresh = Task { await environment.refreshSourceReportingError(source) }
        try await old.waitUntilHolding()
        let edited = try await environment.saveSource(
            existingID: source.id,
            kind: .taiyaku,
            name: "Source",
            baseURL: newServer.url(""),
            sourceCredentials: .basic(username: "reader", password: "new")
        )
        defer { try? environment.deleteSource(edited) }
        old.release()
        await refresh.value

        #expect(oldServer.requests.allSatisfy { $0.headers["authorization"] == Self.header && !$0.path.hasPrefix("/api/me") })
        #expect(newServer.requests.isEmpty)
        // The caller still has the source as it was.
        await environment.directionCoordinator.sync(source: source)
        let header = TaiyakuCredentials.basic(username: "reader", password: "new").authorizationHeaderValue
        #expect(newServer.requests.first?.route == "GET /api/me")
        #expect(newServer.requests.allSatisfy { $0.headers["authorization"] == header })
        #expect(oldServer.requests.allSatisfy { !$0.path.hasPrefix("/api/me") })
    }

    @Test("An edit that cannot be saved leaves a choice on its way to the server", arguments: [EditDuringSync.address, .addressAndPassword, .password])
    @MainActor
    func directionsWhenAnEditIsNotSaved(edit: EditDuringSync) async throws {
        let (old, new) = (DirectionServer(), DirectionServer())
        let oldServer = try RecordingHTTPServer { old.reply(to: $0) }
        let newServer = try RecordingHTTPServer { new.reply(to: $0) }
        let database = try DatabaseManager.inMemory()
        let (environment, source, directory, defaults) = try await makeEnvironment(
            source: oldServer.url(""), kind: .taiyaku, database: database
        )
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { try? environment.deleteSource(source) }
        let directions = environment.directionCoordinator
        directions.autoSyncOnEdit = false
        await directions.sync(source: source)
        try directions.set(.ltr, for: .series(5), source: source)
        try await database.dbQueue.write { db in
            try db.execute(sql: "CREATE TRIGGER refuse BEFORE UPDATE ON sources BEGIN SELECT RAISE(ABORT, 'full'); END")
        }

        old.hold("GET /api/me")
        let sync = Task { await directions.sync(source: source) }
        try await old.waitUntilHolding()
        await #expect(throws: (any Error).self) {
            try await environment.saveSource(
                existingID: source.id,
                kind: .taiyaku,
                name: "Source",
                baseURL: edit.movesToAnotherServer ? newServer.url("") : source.baseURL,
                sourceCredentials: .basic(username: "reader", password: "new"),
                replaceCredentials: edit.changesPassword
            )
        }
        old.release()
        await sync.value

        #expect(old.directions[.series(5)] == .ltr)
        #expect(oldServer.requests.allSatisfy { $0.headers["authorization"] == Self.header })
        #expect(newServer.requests.isEmpty)
    }

    // MARK: - Redirects

    @Test("A redirect on the same server keeps the credential", arguments: [301, 302, 307, 308])
    @MainActor
    func redirectOnTheSameServer(status: Int) async throws {
        let source = try makeSourceServer { request in
            request.path.hasPrefix("/feed")
                ? (200, Self.feedType, Data(#"{"metadata":{"title":"Catalog"}}"#.utf8))
                : (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }
        let moved = { (path: String) in source.redirecting(status, to: path) }
        let auth = authorization(for: source.url("/opds"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }

        let (_, feed) = try await OPDSAdapter().detectAndFetchFeed(url: moved("/feed"), authHeader: auth)
        #expect(feed.title == "Catalog")
        let pages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: moved("/page"))], authHeader: auth)
        _ = try await pages.pageData(at: 0)
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        let (_, response) = try await URLSession.shared.data(
            for: client.authorizedRequest(for: moved("/api")),
            authorization: auth
        )
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(source.requests.count == 6)
        #expect(source.requests.allSatisfy { $0.headers["authorization"] == Self.header })
    }

    @Test("Signing in through a redirect sends the POST again with its body", arguments: [301, 302, 307, 308])
    func signInThroughRedirect(status: Int) async throws {
        let source = try RecordingHTTPServer { request in
            if !request.path.hasPrefix("/moved") {
                return (status, ["Location": "/moved\(request.path)"], Data())
            }
            guard request.method == "POST", request.headers["authorization"] == Self.header else {
                return (401, [:], Data())
            }
            return (200, ["Content-Type": "application/json"], Data(#"{"id":1,"name":"iPad","secret":"tyk_new"}"#.utf8))
        }
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        _ = try await client.mintAPIKey(name: "iPad")
        #expect(source.requests.map(\.method) == ["POST", "POST"])
        #expect(source.requests.last?.body == source.requests.first?.body)
        #expect(source.requests.last?.body.isEmpty == false)
    }

    @Test("A position is read and saved through a redirect with the credential", arguments: [301, 302, 307, 308])
    func positionThroughRedirect(status: Int) async throws {
        let source = try RecordingHTTPServer { request in
            if !request.path.hasPrefix("/moved") {
                return (status, ["Location": "/moved\(request.path)"], Data())
            }
            guard request.headers["authorization"] == Self.header else {
                return (401, [:], Data())
            }
            return request.method == "PUT"
                ? (204, [:], Data())
                : (200, ["Content-Type": "application/json"], Data(#"{"positions":[]}"#.utf8))
        }
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        _ = try await client.fetchPositions(work: "a")
        try await client.putProgress(work: "a", edition: "raw", slot: 7)
        #expect(source.requests.map(\.method) == ["GET", "GET", "PUT", "PUT"])
        #expect(source.requests.last?.body == source.requests[2].body)
        #expect(source.requests.last?.body.isEmpty == false)
    }

    /// A position that may be on the server must not be offered back as one from another device.
    @Test("A position sent on to another server may have arrived when a proxy there gives up", arguments: [
        (502, true), (504, true), (401, false), (200, false),
    ])
    func positionLostAfterRedirect(status: Int, mayHaveArrived: Bool) async throws {
        let other = try makeOpenServer(status: status, headers: ["Content-Type": "text/html"])
        let address = other.url("/progress").absoluteString
        let source = try RecordingHTTPServer { _ in (307, ["Location": address], Data()) }
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        do {
            try await client.putProgress(work: "a", edition: "raw", slot: 7)
            Issue.record("The position counted as saved")
        } catch {
            #expect((error is ForeignServerRefusal) != mayHaveArrived)
            #expect(AppEnvironment.mayHaveArrived(despite: error) == mayHaveArrived)
        }
        #expect(other.requests.map(\.method) == ["PUT"])
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil })
    }

    @Test("A redirect to another server loses the credential and cookies, on the way back too")
    func redirectAway() async throws {
        let other = try makeOpenServer()
        let source = try makeSourceServer()
        let auth = authorization(for: source.url("/opds"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        let pool = AuthenticatedSessionPool.shared

        _ = try await pool.data(for: URLRequest(url: source.url("/first"), authorization: auth), authHeader: auth)
        let away = source.redirecting(302, to: other.url("/cover").absoluteString)
        _ = try await pool.data(for: URLRequest(url: away, authorization: auth), authHeader: auth)
        let back = source.redirecting(302, to: other.redirecting(302, to: source.url("/back").absoluteString).absoluteString)
        let firstDeparture = ForeignServerRefusal(
            cause: .redirect(from: try #require(WebOrigin(source.url("/"))), droppedCredential: true),
            server: try #require(WebOrigin(other.url("/"))),
            statusCode: 401
        )
        await #expect(throws: firstDeparture) {
            _ = try await pool.data(for: URLRequest(url: back, authorization: auth), authHeader: auth)
        }

        #expect(other.requests.count == 2)
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil && $0.headers["cookie"] == nil })
        let returned = try #require(source.requests.last)
        #expect(returned.path == "/back")
        #expect(returned.headers["authorization"] == nil)
        #expect(returned.headers["cookie"] == nil)
    }

    @Test("A connection test that fails because of a redirect points to the address", arguments: [SourceKind.opds, .taiyaku])
    @MainActor
    func connectionTestAfterRedirect(kind: SourceKind) async throws {
        for (status, headers) in [(401, [:]), (200, ["Content-Type": "text/html; charset=utf-8"])] {
            let other = try makeOpenServer(status: status, headers: headers)
            let source = try RecordingHTTPServer { _ in
                (302, ["Location": other.url("/login").absoluteString], Data())
            }
            let (environment, _, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: kind)
            defer {
                defaults.cleanup()
                try? FileManager.default.removeItem(at: directory)
            }
            do {
                _ = try await environment.testConnection(
                    kind: kind,
                    baseURL: source.url(""),
                    sourceCredentials: .basic(username: "reader", password: "hunter2")
                )
                Issue.record("The connection test passed")
            } catch {
                let message = error.localizedDescription
                #expect(message.contains("http://127.0.0.1:\(source.port) redirected to http://127.0.0.1:\(other.port)"))
                #expect(message.contains("Check the source's address"))
                #expect(!message.contains("hunter2"))
                #expect(!message.contains(Self.header))
            }
            #expect(!other.requests.isEmpty)
            #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil })
        }
    }

    @Test("A source without a sign-in is not told that one was held back", arguments: [401, 403], [SourceKind.opds, .taiyaku])
    @MainActor
    func refusalAfterRedirectWithoutASignIn(status: Int, kind: SourceKind) async throws {
        let other = try makeOpenServer(status: status)
        let address = other.url("/moved").absoluteString
        let source = try RecordingHTTPServer { _ in (302, ["Location": address], Data()) }
        let (environment, _, directory, defaults) = try await makeEnvironment(source: source.url(""), kind: kind)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        do {
            _ = try await environment.testConnection(kind: kind, baseURL: source.url(""), sourceCredentials: nil)
            Issue.record("The connection test passed")
        } catch {
            #expect(
                error.localizedDescription
                    == "http://127.0.0.1:\(source.port) redirected to http://127.0.0.1:\(other.port), "
                    + "which refused the request. Check the source's address."
            )
        }
    }

    @Test("A server that has failed is not taken for a refused sign-in", arguments: [500, 502, 503])
    func failureAfterRedirect(status: Int) async throws {
        let other = try makeOpenServer(status: status, headers: ["Content-Type": "text/html"])
        let address = other.url("/feed").absoluteString
        let source = try RecordingHTTPServer { _ in (302, ["Location": address], Data()) }
        let auth = authorization(for: source.url("/opds"))
        defer { AuthenticatedSessionPool.shared.invalidate(authHeader: auth) }
        let client = TaiyakuClient(baseURL: source.url(""), credentials: Self.secret)
        for ask in [
            { _ = try await OPDSAdapter().detectAndFetchFeed(url: source.url("/opds"), authHeader: auth) },
            { _ = try await client.fetchPositions(work: "a") },
        ] as [() async throws -> Void] {
            do {
                try await ask()
                Issue.record("The server answered")
            } catch {
                #expect(error.localizedDescription.contains("HTTP \(status)"))
                #expect(!error.localizedDescription.contains("address"))
            }
        }
    }

    // MARK: - Downloads

    @Test("A download follows redirects on its own server with the credential", arguments: [1, 3])
    @MainActor
    func downloadThroughRedirects(hops: Int) async throws {
        let archive = try makeArchive()
        let source = try makeSourceServer { _ in (200, ["Content-Type": "application/zip"], archive) }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        var address = source.url("/book.epub")
        for _ in 0..<hops {
            address = source.redirecting(302, to: address.absoluteString, refusingWithout: Self.header)
        }
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: address)

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .completed = try await finishedState(environment.downloadManager) else {
            Issue.record("The download failed: \(environment.downloadManager.downloads.values.map(\.state))")
            return
        }
        #expect(source.requests.last?.path == "/book.epub")
        #expect(source.requests.last?.headers["authorization"] == Self.header)
    }

    @Test("A download redirected to another server carries nothing there, and says so when refused")
    @MainActor
    func downloadRedirectedAway() async throws {
        let other = try makeOpenServer(status: 403)
        let source = try makeSourceServer()
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let address = source.redirecting(302, to: other.url("/book.epub").absoluteString)
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: address)

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("The download did not fail")
            return
        }
        #expect(reason.contains("redirected to http://127.0.0.1:\(other.port)"))
        #expect(other.requests.count == 1)
        #expect(other.requests.first?.headers["authorization"] == nil)
    }

    /// Such a server sends a request without the credential to its sign-in page instead of refusing it.
    @Test("A download is asked for again with the credential when a redirect ended on a sign-in page")
    @MainActor
    func downloadThroughSignInPage() async throws {
        let archive = try makeArchive()
        let source = try RecordingHTTPServer { request in
            if request.path == "/login" {
                return (200, ["Content-Type": "text/html; charset=utf-8"], Data("<html>Sign in</html>".utf8))
            }
            guard request.headers["authorization"] == Self.header else {
                return (302, ["Location": "/login"], Data())
            }
            return request.path == "/dl.cbz"
                ? (302, ["Location": "/dl/book.epub"], Data())
                : (200, ["Content-Type": "application/zip"], archive)
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: source.url("/dl.cbz"))

        try environment.enqueueDownload(volume: volume, editions: [edition])
        let state = try await finishedState(environment.downloadManager)
        guard case .completed = state else {
            Issue.record("The download failed: \(state)")
            return
        }
        #expect(source.requests.last?.path == "/dl/book.epub")
        #expect(source.requests.last?.headers["authorization"] == Self.header)
    }

    @Test("A download that ends on another server's sign-in page points to the address")
    @MainActor
    func downloadEndsOnAnotherSignInPage() async throws {
        let other = try makeOpenServer(headers: ["Content-Type": "text/html; charset=utf-8"])
        let source = try makeSourceServer()
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let address = source.redirecting(302, to: other.url("/login").absoluteString)
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: address)

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("The download did not fail")
            return
        }
        #expect(
            reason == "http://127.0.0.1:\(source.port) redirected to http://127.0.0.1:\(other.port), "
                + "so your sign-in was not sent. Check the source's address."
        )
        #expect(other.requests.allSatisfy { $0.headers["authorization"] == nil })
    }

    @Test("A download whose redirects only ever lead to a web page ends, and says what arrived")
    @MainActor
    func downloadEndsOnAWebPage() async throws {
        let source = try RecordingHTTPServer { request in
            if request.headers["authorization"] == Self.header, let step = Int(request.path.dropFirst()) {
                return (302, ["Location": "/\(step + 1)"], Data())
            }
            return (200, ["Content-Type": "text/html"], Data("<html>Sign in</html>".utf8))
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: source.url("/1"))

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("The download did not fail")
            return
        }
        #expect(reason == "The server sent a web page instead of the file.")
        #expect(source.requests.count < 40)
    }

    @Test("An archive that the server labels as a web page is kept, since no redirect took the credential away")
    @MainActor
    func mislabelledArchive() async throws {
        let archive = try makeArchive()
        let source = try RecordingHTTPServer { request in
            request.headers["authorization"] == Self.header
                ? (200, ["Content-Type": "text/html"], archive)
                : (401, [:], Data())
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let (volume, edition) = makeBook(sourceID: saved.id, remoteURL: source.url("/book.epub"))

        try environment.enqueueDownload(volume: volume, editions: [edition])
        let state = try await finishedState(environment.downloadManager)
        guard case .completed = state else {
            Issue.record("The download failed: \(state)")
            return
        }
        #expect(source.requests.count == 1)
    }

    @Test("A download that comes back from another server stays without the credential")
    @MainActor
    func downloadRedirectedAwayAndBack() async throws {
        let other = try makeOpenServer()
        let source = try makeSourceServer()
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: source.url("/opds"))
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        let back = other.redirecting(302, to: source.url("/book.epub").absoluteString)
        let (volume, edition) = makeBook(
            sourceID: saved.id,
            remoteURL: source.redirecting(302, to: back.absoluteString)
        )

        try environment.enqueueDownload(volume: volume, editions: [edition])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("The download did not fail")
            return
        }
        #expect(reason.contains("Check the source's address"))
        #expect(source.requests.filter { $0.path == "/book.epub" }.map { $0.headers["authorization"] } == [nil])
    }

    // MARK: - O921: Cookie-gated OPDS/Taiyaku downloads & HTML sign-in errors

    private func makeMinimalEPUBData() throws -> Data {
        let archive = try Archive(accessMode: .create)
        let entries: [(String, Data)] = [
            ("mimetype", Data("application/epub+zip".utf8)),
            ("META-INF/container.xml", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
              <rootfiles>
                <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
              </rootfiles>
            </container>
            """.utf8)),
            ("OEBPS/content.opf", Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <package xmlns="http://www.idpf.org/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>Gated Book</dc:title>
                <dc:language>en</dc:language>
                <dc:identifier id="uid">urn:uuid:gated-1</dc:identifier>
              </metadata>
              <manifest>
                <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8)),
            ("OEBPS/ch1.xhtml", Data("<html><body><p>Hello</p></body></html>".utf8)),
        ]
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { position, size in
                data.subdata(in: Int(position)..<Int(position) + size)
            }
        }
        return try #require(archive.data)
    }

    @Test("An OPDS server behind a cookie gate works for connection test, refresh, cover, page stream, EPUB cache, and downloads", arguments: [true, false])
    @MainActor
    func opdsBehindAGate(needsSignIn: Bool) async throws {
        let cbzArchive = try makeArchive()
        let epubArchive = try makeMinimalEPUBData()
        let catalogJSON = Data(#"""
        {
          "metadata": { "title": "Gated OPDS" },
          "publications": [
            {
              "metadata": { "title": "Gated Comic", "identifier": "urn:gated:comic" },
              "images": [{ "href": "/cover.png", "type": "image/png" }],
              "links": [
                { "rel": "http://opds-spec.org/acquisition", "href": "/book.cbz", "type": "application/vnd.comicbook+zip" },
                { "rel": "self", "href": "/manifest.json", "type": "application/opds-publication+json" }
              ]
            }
          ]
        }
        """#.utf8)
        let manifestJSON = Data(#"""
        {
          "metadata": { "title": "Gated Comic", "identifier": "urn:gated:comic" },
          "readingOrder": [{ "href": "/page/0.png", "type": "image/png" }]
        }
        """#.utf8)

        let gate = try RecordingHTTPServer { request in
            if needsSignIn, request.headers["authorization"] != Self.header {
                return (401, [:], Data())
            }
            guard request.headers["cookie"]?.contains("GATE=open") == true else {
                return (302, ["Location": request.path, "Set-Cookie": "GATE=open; Path=/"], Data())
            }
            switch request.path {
            case "/opds":
                return (200, Self.feedType, catalogJSON)
            case "/manifest.json":
                return (200, ["Content-Type": "application/opds-publication+json"], manifestJSON)
            case "/cover.png", "/page/0.png":
                return (200, ["Content-Type": "image/png"], Data("png".utf8))
            case "/book.cbz":
                return (200, ["Content-Type": "application/vnd.comicbook+zip"], cbzArchive)
            case "/book.epub":
                return (200, ["Content-Type": "application/epub+zip"], epubArchive)
            default:
                return (404, [:], Data())
            }
        }

        let (environment, saved, directory, defaults) = try await makeEnvironment(source: gate.url("/opds"), kind: .opds)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        var source = saved
        if !needsSignIn {
            source = try await environment.saveSource(
                existingID: saved.id, kind: .opds, name: "Source", baseURL: gate.url("/opds"), sourceCredentials: nil
            )
        }
        defer { try? environment.deleteSource(source) }

        // 1. testConnection succeeds in a throwaway pool without touching HTTPCookieStorage.shared or shared pool.
        let credentials = needsSignIn ? SourceCredentials.basic(username: "reader", password: "hunter2") : nil
        let summary = try await environment.testConnection(kind: .opds, baseURL: gate.url("/opds"), sourceCredentials: credentials)
        #expect(summary.contains("Gated OPDS"))
        #expect(gate.requests.last?.headers["cookie"] == "GATE=open")
        #expect(HTTPCookieStorage.shared.cookies(for: gate.url("/"))?.contains { $0.name == "GATE" } != true)

        let afterTest = gate.requests.count
        let auth = try #require(environment.authHeader(for: source))
        #expect(!AuthenticatedSessionPool.shared.hasCookies(for: gate.url("/opds"), authHeader: auth))

        // 2. Refresh crawls the catalog and populates the source's in-memory session cookie.
        try await environment.refreshSource(source)
        #expect(gate.requests.dropFirst(afterTest).first?.headers["cookie"] == nil)
        #expect(gate.requests.last?.headers["cookie"] == "GATE=open")
        #expect(AuthenticatedSessionPool.shared.hasCookies(for: gate.url("/opds"), authHeader: auth))

        // 3. Cover, page stream, EPUB cache, and warm download all reuse the in-memory gate cookie.
        let afterRefresh = gate.requests.count
        let coverReq = CoverImageRequestBuilder.makeRequest(url: gate.url("/cover.png"), authHeader: auth)
        let (_, coverResp) = try await AuthenticatedSessionPool.shared.data(for: coverReq, authHeader: auth)
        #expect((coverResp as? HTTPURLResponse)?.statusCode == 200)

        let pages = OPDSRemotePageProvider(pageLinks: [OPDSLink(href: gate.url("/page/0.png"))], authHeader: auth)
        _ = try await pages.pageData(at: 0)

        let (epubVol, epubEd) = makeBook(sourceID: source.id, remoteURL: gate.url("/book.epub"))
        let cachedEPUB = try await environment.resolveLocalEPUBFile(for: epubVol, edition: epubEd)
        #expect(EPUBArchive.isEPUBArchive(at: cachedEPUB))

        let (dlVol, dlEd) = makeBook(sourceID: source.id, remoteURL: gate.url("/book.cbz"))
        try environment.enqueueDownload(volume: dlVol, editions: [dlEd])
        let warmState = try await finishedState(environment.downloadManager)
        guard case .completed = warmState else {
            Issue.record("Warm OPDS cookie-gated download failed: \(warmState)")
            return
        }

        let warmRequests = gate.requests.dropFirst(afterRefresh)
        #expect(Set(warmRequests.map(\.path)).isSuperset(of: ["/cover.png", "/page/0.png", "/book.epub", "/book.cbz"]))
        #expect(warmRequests.allSatisfy { $0.headers["cookie"] == "GATE=open" })

        // 4. Cold download (empty pool) falls back from background session to foreground cookie session once.
        AuthenticatedSessionPool.shared.invalidate(authHeader: auth)
        #expect(!AuthenticatedSessionPool.shared.hasCookies(for: gate.url("/book.cbz"), authHeader: auth))
        try environment.downloadManager.deleteDownload(sourceID: dlVol.sourceID, volumeID: dlVol.id, editionKey: dlEd.key)
        try environment.enqueueDownload(volume: dlVol, editions: [dlEd])
        let coldState = try await finishedState(environment.downloadManager)
        guard case .completed = coldState else {
            Issue.record("Cold OPDS cookie-gated download failed: \(coldState)")
            return
        }
        #expect(HTTPCookieStorage.shared.cookies(for: gate.url("/"))?.contains { $0.name == "GATE" } != true)
    }

    @Test("A Taiyaku download behind a cookie gate succeeds both cold and warm, with and without sign-in", arguments: [true, false])
    @MainActor
    func taiyakuDownloadBehindAGate(needsSignIn: Bool) async throws {
        let archive = try makeArchive()
        let gate = try RecordingHTTPServer { request in
            if needsSignIn, request.headers["authorization"] != Self.header {
                return (401, [:], Data())
            }
            guard request.headers["cookie"]?.contains("GATE=open") == true else {
                return (302, ["Location": request.path, "Set-Cookie": "GATE=open; Path=/"], Data())
            }
            if request.path.hasSuffix("/book") {
                return (404, [:], Data())
            }
            if request.path.hasPrefix("/api/works/") {
                return (200, ["Content-Type": "application/zip"], archive)
            }
            return (200, ["Content-Type": "application/json"], Data("[]".utf8))
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: gate.url(""), kind: .taiyaku)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        var source = saved
        if !needsSignIn {
            source = try await environment.saveSource(
                existingID: saved.id, kind: .taiyaku, name: "Source", baseURL: gate.url(""), sourceCredentials: nil
            )
        }
        defer { try? environment.deleteSource(source) }

        let (volume, edition) = makeBook(sourceID: source.id, remoteURL: gate.url("/api/works/demo/raw/download"))

        // Cold download (no cookies in pool yet -> background falls back once to foreground cookie session).
        try environment.enqueueDownload(volume: volume, editions: [edition])
        let coldState = try await finishedState(environment.downloadManager)
        guard case .completed = coldState else {
            Issue.record("Cold Taiyaku cookie-gated download failed: \(coldState)")
            return
        }

        // Warm download (cookie already in pool -> routes directly to foreground cookie session in 1 request).
        let beforeWarm = gate.requests.count
        try environment.downloadManager.deleteDownload(sourceID: volume.sourceID, volumeID: volume.id, editionKey: edition.key)
        try environment.enqueueDownload(volume: volume, editions: [edition])
        let warmState = try await finishedState(environment.downloadManager)
        guard case .completed = warmState else {
            Issue.record("Warm Taiyaku cookie-gated download failed: \(warmState)")
            return
        }
        let warmRequests = Array(gate.requests.dropFirst(beforeWarm))
        #expect(warmRequests.filter { $0.path == "/api/works/demo/raw/download" }.count == 1)
        #expect(warmRequests.allSatisfy { $0.headers["cookie"] == "GATE=open" })
        #expect(HTTPCookieStorage.shared.cookies(for: gate.url("/"))?.contains { $0.name == "GATE" } != true)
    }

    @Test("A cookie-gated download drops cookies and credentials on cross-origin redirects, including away and back", arguments: [true, false])
    @MainActor
    func cookieGatedDownloadDropsCookiesOnCrossOriginRedirect(needsSignIn: Bool) async throws {
        let other = try makeOpenServer(status: 403)
        let gate = try makeGate(needsSignIn: needsSignIn)
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: gate.url("/opds"), kind: .opds)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        var source = saved
        if !needsSignIn {
            source = try await environment.saveSource(
                existingID: saved.id, kind: .opds, name: "Source", baseURL: gate.url("/opds"), sourceCredentials: nil
            )
        }
        defer { try? environment.deleteSource(source) }

        // Warm the pool with GATE=open so downloads start on the foreground cookie-carrying session.
        let auth = try #require(environment.authHeader(for: source))
        _ = try await AuthenticatedSessionPool.shared.data(
            for: URLRequest(url: gate.url("/warm"), authorization: auth),
            authHeader: auth
        )
        #expect(AuthenticatedSessionPool.shared.hasCookies(for: gate.url("/warm"), authHeader: auth))

        // 1. Direct redirect to another origin must strip Cookie and Authorization.
        let away = gate.redirecting(302, to: other.url("/book.cbz").absoluteString)
        let (vol1, ed1) = makeBook(sourceID: source.id, remoteURL: away)
        try environment.enqueueDownload(volume: vol1, editions: [ed1])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("Expected cross-origin refusal failure")
            return
        }
        #expect(reason.contains("redirected to http://127.0.0.1:\(other.port)"))
        #expect(other.requests.count == 1)
        #expect(other.requests.first?.headers["cookie"] == nil)
        #expect(other.requests.first?.headers["authorization"] == nil)

        // 2. Redirect away and back to own origin keeps Cookie and Authorization stripped on return.
        try environment.downloadManager.deleteDownload(sourceID: vol1.sourceID, volumeID: vol1.id, editionKey: ed1.key)
        let bounceBack = gate.redirecting(302, to: other.redirecting(302, to: gate.url("/returned.cbz").absoluteString).absoluteString)
        let (vol2, ed2) = makeBook(sourceID: source.id, remoteURL: bounceBack)
        try environment.enqueueDownload(volume: vol2, editions: [ed2])
        _ = try await finishedState(environment.downloadManager)
        let returned = gate.requests.filter { $0.path == "/returned.cbz" }
        #expect(!returned.isEmpty)
        #expect(returned.allSatisfy { $0.headers["cookie"] == nil && $0.headers["authorization"] == nil })
    }

    @Test("A cookie-gated download drops cookies and credentials on an https-to-http downgrade redirect")
    func cookieGatedDownloadDropsCookiesOnHTTPSDowngrade() async throws {
        let httpsURL = URL(string: "https://secure-gate.example/book.cbz")!
        let httpURL = URL(string: "http://secure-gate.example/book.cbz")!
        let auth = try #require(SourceAuthorization(headerValue: Self.header, sourceURL: httpsURL, keepsCookies: true))

        var initial = URLRequest(url: httpsURL, authorization: auth)
        initial.setValue("GATE=open", forHTTPHeaderField: "Cookie")
        #expect(initial.httpShouldHandleCookies == true)
        #expect(initial.value(forHTTPHeaderField: "Authorization") == Self.header)

        let policy = CredentialRedirectPolicy()
        let redirectResponse = try #require(
            HTTPURLResponse(url: httpsURL, statusCode: 302, httpVersion: nil, headerFields: ["Location": httpURL.absoluteString])
        )
        var proposed = URLRequest(url: httpURL)
        proposed.httpShouldHandleCookies = true
        proposed.setValue("GATE=open", forHTTPHeaderField: "Cookie")
        proposed.setValue(Self.header, forHTTPHeaderField: "Authorization")

        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let dummyTask = session.downloadTask(with: initial)
        defer { dummyTask.cancel() }

        let nextRequest = await withCheckedContinuation { continuation in
            policy.urlSession(session, task: dummyTask, willPerformHTTPRedirection: redirectResponse, newRequest: proposed) { req in
                continuation.resume(returning: req)
            }
        }
        let downgraded = try #require(nextRequest)
        #expect(downgraded.httpShouldHandleCookies == false)
        #expect(downgraded.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(downgraded.value(forHTTPHeaderField: "Authorization") == nil)

        let refusedHTML = try #require(
            HTTPURLResponse(url: httpURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])
        )
        let refusal = try #require(policy.refusal(of: refusedHTML, to: initial, authorization: auth))
        #expect(refusal.localizedDescription.contains("redirected to http://secure-gate.example"))
    }

    @Test("Wrong-password HTML sign-in pages surface as web-page errors for CBZ downloads and EPUB cache", arguments: [false, true])
    @MainActor
    func wrongPasswordHTMLSurfacesAsWebPageError(viaLoginRedirect: Bool) async throws {
        let html = Data("<!DOCTYPE html><html><body><form>Sign in</form></body></html>".utf8)
        let sourceServer = try RecordingHTTPServer { request in
            if viaLoginRedirect, request.path != "/login" {
                return (302, ["Location": "/login"], Data())
            }
            return (200, ["Content-Type": "text/html; charset=utf-8"], html)
        }
        let (environment, saved, directory, defaults) = try await makeEnvironment(source: sourceServer.url("/opds"), kind: .opds)
        defer {
            defaults.cleanup()
            try? FileManager.default.removeItem(at: directory)
        }
        defer { try? environment.deleteSource(saved) }

        // 1. CBZ download via DownloadManager.
        let (cbzVol, cbzEd) = makeBook(sourceID: saved.id, remoteURL: sourceServer.url("/book.cbz"))
        try environment.enqueueDownload(volume: cbzVol, editions: [cbzEd])
        guard case .failed(let reason) = try await finishedState(environment.downloadManager) else {
            Issue.record("Expected CBZ download to fail with web page error")
            return
        }
        #expect(reason == "The server sent a web page instead of the file.")

        // 2. EPUB cache download via resolveLocalEPUBFile.
        let (epubVol, epubEd) = makeBook(sourceID: saved.id, remoteURL: sourceServer.url("/book.epub"))
        do {
            _ = try await environment.resolveLocalEPUBFile(for: epubVol, edition: epubEd)
            Issue.record("Expected EPUB cache download to fail with web page error")
        } catch {
            #expect(error.localizedDescription == "The server sent a web page instead of the file.")
        }
    }
}

/// The answers of a Taiyaku server with an empty library and one account, which keeps the directions it is sent.
private final class DirectionServer: @unchecked Sendable {
    static let userID = 7
    static let routes = ["GET /api/me", "GET /api/me/reading-direction", "PUT /api/me/reading-direction"]

    private let catalogStatus: Int
    private let lock = NSLock()
    private let allowAnswer = DispatchSemaphore(value: 0)
    private var entries: [DirectionTarget: DirectionEntry] = [:]
    private var redirectTargets: [String: String] = [:]
    private var slowRoute: String?
    private var holds = false

    init(catalogStatus: Int = 200) {
        self.catalogStatus = catalogStatus
    }

    var directions: [DirectionTarget: ReadingDirection] {
        lock.withLock { entries.compactMapValues(\.direction) }
    }

    var isHolding: Bool { lock.withLock { holds } }

    /// Where a request for a route is sent on to.
    var redirects: [String: String] {
        get { lock.withLock { redirectTargets } }
        set { lock.withLock { redirectTargets = newValue } }
    }

    /// Keeps back the next answer on `route` until `release()`.
    func hold(_ route: String) { lock.withLock { slowRoute = route } }

    func release() { allowAnswer.signal() }

    func waitUntilHolding() async throws {
        for _ in 0..<1500 where !isHolding {
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(isHolding)
    }

    func reply(to request: RecordingHTTPServer.Request) -> RecordingHTTPServer.Reply {
        let (isSlow, target) = lock.withLock {
            let isSlow = request.route == slowRoute
            if isSlow { (slowRoute, holds) = (nil, true) }
            return (isSlow, redirectTargets[request.route])
        }
        if isSlow {
            _ = allowAnswer.wait(timeout: .now() + 30)
            lock.withLock { holds = false }
        }
        return target.map { (307, ["Location": $0], Data()) } ?? answer(to: request)
    }

    private func answer(to request: RecordingHTTPServer.Request) -> RecordingHTTPServer.Reply {
        let json = ["Content-Type": "application/json"]
        switch request.route.replacingOccurrences(of: " /moved", with: " ").replacingOccurrences(of: " /new", with: " ") {
        case "GET /api/works":
            return (catalogStatus, json, Data("[]".utf8))
        case "GET /api/me":
            return (200, json, Data(#"{"user_id":\#(Self.userID)}"#.utf8))
        case "GET /api/me/reading-direction":
            let snapshot = lock.withLock { DirectionSnapshot(userID: Self.userID, entries: Array(entries.values)) }
            return (200, json, (try? JSONEncoder().encode(snapshot)) ?? Data())
        case "PUT /api/me/reading-direction":
            guard let write = try? JSONDecoder().decode(DirectionWrite.self, from: request.body) else {
                return (400, [:], Data())
            }
            lock.withLock {
                let revision = (entries[write.target]?.revision ?? 0) + 1
                entries[write.target] = DirectionEntry(target: write.target, direction: write.direction, revision: revision)
            }
            return (204, [:], Data())
        default:
            return (404, [:], Data())
        }
    }
}

/// An HTTP server on 127.0.0.1 that keeps every request it receives.
private final class RecordingHTTPServer: @unchecked Sendable {
    struct Request: Sendable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        var route: String { "\(method) \(path)" }
    }

    typealias Reply = (status: Int, headers: [String: String], body: Data)
    typealias Handler = @Sendable (Request) -> Reply

    /// Closes the connection in the middle of the answer. Closed before it, the system would send the request again by
    /// itself.
    static let brokenOff: Reply = (200, ["Content-Length": "1"], Data())

    let port: UInt16
    private let listener: Int32
    private let lock = NSLock()
    private var recorded: [Request] = []

    var requests: [Request] {
        lock.withLock { recorded }
    }

    func url(_ path: String, host: String = "127.0.0.1") -> URL {
        URL(string: "http://\(host):\(port)\(path)")!
    }

    /// An address on this server that redirects to `target`.
    func redirecting(
        _ status: Int,
        to target: String,
        refusingWithout header: String? = nil,
        host: String = "127.0.0.1"
    ) -> URL {
        let pack = { (text: String) in
            text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        }
        return url(
            "/redirect?status=\(status)&to=\(pack(target))" + (header.map { "&needs=\(pack($0))" } ?? ""),
            host: host
        )
    }

    static func redirect(for request: Request) -> Reply? {
        guard let components = URLComponents(string: request.path), components.path == "/redirect" else {
            return nil
        }
        let query = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        if let needed = query["needs"], request.headers["authorization"] != needed {
            return (401, [:], Data())
        }
        return (Int(query["status"] ?? "") ?? 302, ["Location": query["to"] ?? ""], Data())
    }

    init(handler: @escaping Handler) throws {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(descriptor, $0, length) == 0
                    && listen(descriptor, 32) == 0
                    && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard descriptor >= 0, isListening else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        listener = descriptor
        port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread { [weak self] in
            while true {
                let client = accept(descriptor, nil, nil)
                guard client >= 0 else { return }
                var enabled: Int32 = 1
                setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size))
                // An answer that a test holds back keeps no other request waiting.
                Thread.detachNewThread { [weak self] in
                    if let request = Self.readRequest(from: client) {
                        self?.lock.withLock { self?.recorded.append(request) }
                        Self.send(handler(request), to: client)
                    }
                    close(client)
                }
            }
        }
    }

    deinit {
        shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    private static func readRequest(from client: Int32) -> Request? {
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let blankLine = Data("\r\n\r\n".utf8)
        var headerEnd: Range<Data.Index>?
        while headerEnd == nil {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { return nil }
            received.append(buffer, count: count)
            headerEnd = received.range(of: blankLine)
        }
        guard let headerEnd else { return nil }
        let lines = String(decoding: received[..<headerEnd.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var body = Data(received[headerEnd.upperBound...])
        let length = headers["content-length"].flatMap(Int.init) ?? 0
        while body.count < length {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            body.append(buffer, count: count)
        }
        return Request(method: String(start[0]), path: String(start[1]), headers: headers, body: body)
    }

    private static func send(_ reply: Reply, to client: Int32) {
        var head = "HTTP/1.1 \(reply.status) Reply\r\nConnection: close\r\n"
        let length = ["Content-Length": String(reply.body.count)]
        for (name, value) in reply.headers.merging(length, uniquingKeysWith: { own, _ in own }) {
            head += "\(name): \(value)\r\n"
        }
        let payload = Data((head + "\r\n").utf8) + reply.body
        payload.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = write(client, bytes.baseAddress! + sent, bytes.count - sent)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
