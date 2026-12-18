import CryptoKit
import Foundation
import Testing
import ZIPFoundation
@testable import AppUI
import ArchiveReader
import CoreModels
import Storage
import TaiyakuAPI

@Suite("EPUB cache validation, revalidation, LRU eviction, and source cleanup")
struct EPUBCacheTests {
    private struct SidecarMeta: Decodable {
        let sha256: String
        let remoteURL: String
        let etag: String?
        let lastModified: String?
        let byteSize: Int64
    }

    private static func makeEPUBData(title: String, bodyPaddingBytes: Int = 0) throws -> Data {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-cache-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("book.epub")
        let archive = try Archive(url: url, accessMode: .create)
        let padding = bodyPaddingBytes > 0 ? String(repeating: "x", count: bodyPaddingBytes) : ""
        let entries: [(String, Data)] = [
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
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="uid">
              <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
                <dc:title>\(title)</dc:title>
                <dc:identifier id="uid">urn:uuid:\(UUID().uuidString)</dc:identifier>
              </metadata>
              <manifest>
                <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
              </manifest>
              <spine><itemref idref="ch1"/></spine>
            </package>
            """.utf8)),
            ("OEBPS/ch1.xhtml", Data("<html><body><p>\(title)\(padding)</p></body></html>".utf8)),
        ]
        for (path, data) in entries {
            try archive.addEntry(
                with: path,
                type: .file,
                uncompressedSize: Int64(data.count),
                compressionMethod: .none,
                provider: { position, size in
                    let start = Int(position)
                    return data.subdata(in: start..<(start + size))
                }
            )
        }
        return try Data(contentsOf: url)
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func makeTempRoot(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("taiyaku-epub-cache-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @Test("Stores per-source cache and .meta sidecar and redownloads on Taiyaku SHA-256 mismatch")
    @MainActor
    func taiyakuHashValidationAndRedownload() async throws {
        let host = "tyk-hash-\(UUID().uuidString.lowercased()).local"
        let tempRoot = try Self.makeTempRoot("hash")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubV1 = try Self.makeEPUBData(title: "Edition V1")
        let epubV2 = try Self.makeEPUBData(title: "Edition V2 Updated")
        let shaV1 = Self.sha256Hex(epubV1)
        let shaV2 = Self.sha256Hex(epubV2)
        #expect(shaV1 != shaV2)

        let servedData = AppUITestBox(epubV1)
        let downloadCount = AppUITestBox(0)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if url.path == "/api/works/book-1/ja/download" {
                downloadCount.modify { $0 += 1 }
                return (
                    HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/epub+zip"]
                    )!,
                    servedData.get()
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let db = try DatabaseManager.inMemory()
        let defaultsBox = EphemeralUserDefaults()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            userDefaults: defaultsBox.defaults,
            urlSession: Self.makeSession()
        )

        let source = Source(id: "tyk-src", kind: .taiyaku, name: "Server", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        let volID = TaiyakuClient.volumeID(sourceID: source.id, slug: "book-1")
        let ed = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "book-1", key: "ja"),
            key: "ja",
            label: "JA",
            pageCount: 100,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID
        )
        let vol = Volume(id: volID, sourceID: source.id, seriesID: "s1", title: "Book 1", mediaKind: .epub, editions: [ed])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [Series(id: "s1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)],
            volumes: [vol],
            editions: [ed]
        )
        env.reloadFromStore()

        // Seed persisted edition layout with V1 hash.
        try env.progressStore.saveEditionLayouts(
            ["ja": PersistedEditionLayout(isRTL: true, members: [PersistedEditionMember(sha256: shaV1, pages: 100)], isBook: true)],
            volumeID: volID,
            sourceID: source.id
        )

        let firstURL = try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        #expect(downloadCount.get() == 1)
        #expect(
            firstURL.deletingLastPathComponent().standardizedFileURL
                == env.epubCacheDirectory(forSourceID: source.id).standardizedFileURL
        )
        #expect(try EPUBArchive(fileURL: firstURL).metadata.title == "Edition V1")

        // Verify .meta sidecar contents.
        let metaURL = firstURL.deletingPathExtension().appendingPathExtension("meta")
        let metaData = try Data(contentsOf: metaURL)
        let meta = try JSONDecoder().decode(SidecarMeta.self, from: metaData)
        #expect(meta.sha256 == shaV1)
        #expect(meta.remoteURL == "https://\(host)/api/works/book-1/ja/download")
        #expect(meta.byteSize == Int64(epubV1.count))

        // Matching persisted layout hash hits cache with 0 extra network requests.
        _ = try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        #expect(downloadCount.get() == 1)

        // Update server payload and persisted expected hash to V2 -> cache mismatch triggers redownload.
        servedData.set(epubV2)
        try env.progressStore.saveEditionLayouts(
            ["ja": PersistedEditionLayout(isRTL: true, members: [PersistedEditionMember(sha256: shaV2, pages: 100)], isBook: true)],
            volumeID: volID,
            sourceID: source.id
        )

        let secondURL = try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        #expect(secondURL == firstURL)
        #expect(downloadCount.get() == 2)
        #expect(try EPUBArchive(fileURL: secondURL).metadata.title == "Edition V2 Updated")

        let updatedMeta = try JSONDecoder().decode(SidecarMeta.self, from: try Data(contentsOf: metaURL))
        #expect(updatedMeta.sha256 == shaV2)
        #expect(updatedMeta.byteSize == Int64(epubV2.count))
    }

    @Test("Revalidates ETag with 304 hit, 200 replacement, remoteURL change, and offline fallback")
    @MainActor
    func etagRevalidationRemoteURLChangeAndOfflineFallback() async throws {
        let host = "opds-reval-\(UUID().uuidString.lowercased()).local"
        let tempRoot = try Self.makeTempRoot("reval")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubV1 = try Self.makeEPUBData(title: "OPDS V1")
        let epubV2 = try Self.makeEPUBData(title: "OPDS V2")
        let epubV3 = try Self.makeEPUBData(title: "OPDS V3 Moved URL")

        let currentETag = AppUITestBox("\"v1\"")
        let currentData = AppUITestBox(epubV1)
        let offline = AppUITestBox(false)
        let seenIfNoneMatch = AppUITestBox<[String?]>([])
        let fetchCount = AppUITestBox(0)

        AppUITestURLProtocol.register(host: host) { request in
            if offline.get() {
                throw URLError(.notConnectedToInternet)
            }
            let url = try #require(request.url)
            fetchCount.modify { $0 += 1 }
            let inm = request.value(forHTTPHeaderField: "If-None-Match")
            seenIfNoneMatch.modify { $0.append(inm) }

            if url.path == "/books/v1.epub" {
                let tag = currentETag.get()
                if inm == tag {
                    return (
                        HTTPURLResponse(
                            url: url,
                            statusCode: 304,
                            httpVersion: nil,
                            headerFields: ["ETag": tag]
                        )!,
                        Data()
                    )
                }
                return (
                    HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/epub+zip", "ETag": tag]
                    )!,
                    currentData.get()
                )
            }
            if url.path == "/books/v2.epub" {
                return (
                    HTTPURLResponse(
                        url: url,
                        statusCode: 200,
                        httpVersion: nil,
                        headerFields: ["Content-Type": "application/epub+zip", "ETag": "\"v3\""]
                    )!,
                    epubV3
                )
            }
            return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let db = try DatabaseManager.inMemory()
        let defaultsBox = EphemeralUserDefaults()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            userDefaults: defaultsBox.defaults,
            urlSession: Self.makeSession()
        )

        let source = Source(id: "opds-1", kind: .opds, name: "Catalog", baseURL: URL(string: "https://\(host)/opds")!)
        try env.catalogStore.upsertSources([source])
        let volID = "opds-1:vol:1"
        let edV1 = Edition(
            id: "\(volID):default",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: URL(string: "https://\(host)/books/v1.epub")!
        )
        let vol = Volume(id: volID, sourceID: source.id, seriesID: "s1", title: "Book", mediaKind: .epub, editions: [edV1])

        // 1. Initial download caches V1 with ETag "v1".
        let url1 = try await env.resolveLocalEPUBFile(for: vol, edition: edV1)
        #expect(fetchCount.get() == 1)
        #expect(try EPUBArchive(fileURL: url1).metadata.title == "OPDS V1")

        // 2. Second resolve sends If-None-Match: "v1" and receives 304 -> keeps V1 cleanly.
        let url2 = try await env.resolveLocalEPUBFile(for: vol, edition: edV1)
        #expect(url2 == url1)
        #expect(fetchCount.get() == 2)
        #expect(seenIfNoneMatch.get().last == "\"v1\"")
        #expect(try EPUBArchive(fileURL: url2).metadata.title == "OPDS V1")

        // 3. Server updates file and ETag to "v2" -> conditional GET returns 200 and replaces cached EPUB.
        currentETag.set("\"v2\"")
        currentData.set(epubV2)
        let url3 = try await env.resolveLocalEPUBFile(for: vol, edition: edV1)
        #expect(url3 == url1)
        #expect(fetchCount.get() == 3)
        #expect(try EPUBArchive(fileURL: url3).metadata.title == "OPDS V2")

        // 4. Offline while revalidating -> falls back to cached V2 cleanly.
        offline.set(true)
        let urlOffline = try await env.resolveLocalEPUBFile(for: vol, edition: edV1)
        #expect(urlOffline == url1)
        #expect(try EPUBArchive(fileURL: urlOffline).metadata.title == "OPDS V2")

        // 5. Back online with changed remoteURL -> redownloads from new URL.
        offline.set(false)
        let edMoved = Edition(
            id: "\(volID):default",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: URL(string: "https://\(host)/books/v2.epub")!
        )
        let urlMoved = try await env.resolveLocalEPUBFile(for: vol, edition: edMoved)
        #expect(urlMoved == url1)
        #expect(try EPUBArchive(fileURL: urlMoved).metadata.title == "OPDS V3 Moved URL")
    }

    @Test("Touches mtime on cache hit and evicts least-recently-used EPUBs past byte cap")
    @MainActor
    func lruEvictionRespectsCacheHitMtimeTouch() async throws {
        let host = "opds-lru-\(UUID().uuidString.lowercased()).local"
        let tempRoot = try Self.makeTempRoot("lru")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let dataA = try Self.makeEPUBData(title: "Book A", bodyPaddingBytes: 8_192)
        let dataB = try Self.makeEPUBData(title: "Book B", bodyPaddingBytes: 8_192)
        let dataC = try Self.makeEPUBData(title: "Book C", bodyPaddingBytes: 8_192)
        // Limit fits 2 books + metadata, but not 3.
        let limitBytes = Int64(dataA.count + dataB.count + 1_024)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            let payload: Data?
            switch url.path {
            case "/a.epub": payload = dataA
            case "/b.epub": payload = dataB
            case "/c.epub": payload = dataC
            default: payload = nil
            }
            guard let payload else {
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (
                HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/epub+zip"]
                )!,
                payload
            )
        }
        defer { AppUITestURLProtocol.unregister(host: host) }

        let db = try DatabaseManager.inMemory()
        let defaultsBox = EphemeralUserDefaults()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            epubCacheLimitBytes: limitBytes,
            userDefaults: defaultsBox.defaults,
            urlSession: Self.makeSession()
        )

        let source = Source(id: "opds-lru", kind: .opds, name: "LRU", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])

        func makePair(_ name: String) -> (Volume, Edition) {
            let volID = "opds-lru:v:\(name)"
            let ed = Edition(
                id: "\(volID):default",
                key: "default",
                label: "EPUB",
                pageCount: 0,
                isDefault: true,
                mediaKind: .epub,
                volumeID: volID,
                remoteURL: URL(string: "https://\(host)/\(name).epub")!
            )
            let vol = Volume(id: volID, sourceID: source.id, seriesID: "s", title: name, mediaKind: .epub, editions: [ed])
            return (vol, ed)
        }

        let (volA, edA) = makePair("a")
        let (volB, edB) = makePair("b")
        let (volC, edC) = makePair("c")

        let urlA = try await env.resolveLocalEPUBFile(for: volA, edition: edA)
        let urlB = try await env.resolveLocalEPUBFile(for: volB, edition: edB)

        // Make A older than B explicitly, then hit A so its mtime becomes newer than B.
        let oldDate = Date(timeIntervalSinceNow: -120)
        let midDate = Date(timeIntervalSinceNow: -60)
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: urlA.path)
        try FileManager.default.setAttributes([.modificationDate: midDate], ofItemAtPath: urlB.path)

        _ = try await env.resolveLocalEPUBFile(for: volA, edition: edA)
        let attrsA = try FileManager.default.attributesOfItem(atPath: urlA.path)
        let touchedMtimeA = try #require(attrsA[.modificationDate] as? Date)
        #expect(touchedMtimeA > midDate)

        // Caching C pushes total over limitBytes -> evicts B (oldest), preserving A and C.
        let urlC = try await env.resolveLocalEPUBFile(for: volC, edition: edC)
        let metaB = urlB.deletingPathExtension().appendingPathExtension("meta")

        #expect(FileManager.default.fileExists(atPath: urlA.path))
        #expect(FileManager.default.fileExists(atPath: urlC.path))
        #expect(!FileManager.default.fileExists(atPath: urlB.path))
        #expect(!FileManager.default.fileExists(atPath: metaB.path))
    }

    @Test("deleteSource, source URL change, and clearEPUBCache cancel in-flight tasks and delete cache directories")
    @MainActor
    func sourceDeleteURLChangeAndClearEPUBCacheCleanup() async throws {
        let hostA = "opds-clean-a-\(UUID().uuidString.lowercased()).local"
        let hostB = "opds-clean-b-\(UUID().uuidString.lowercased()).local"
        let tempRoot = try Self.makeTempRoot("cleanup")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubData = try Self.makeEPUBData(title: "Cleanup Book")
        let slowStarted = AppUITestBox(false)
        let slowSemaphore = DispatchSemaphore(value: 0)

        AppUITestURLProtocol.register(host: hostA) { request in
            let url = try #require(request.url)
            if url.path == "/slow.epub" {
                slowStarted.set(true)
                _ = slowSemaphore.wait(timeout: .now() + 5)
                return (
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                    epubData
                )
            }
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                epubData
            )
        }
        AppUITestURLProtocol.register(host: hostB) { request in
            let url = try #require(request.url)
            return (
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                epubData
            )
        }
        defer {
            slowSemaphore.signal()
            AppUITestURLProtocol.unregister(host: hostA)
            AppUITestURLProtocol.unregister(host: hostB)
        }

        let db = try DatabaseManager.inMemory()
        let defaultsBox = EphemeralUserDefaults()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            userDefaults: defaultsBox.defaults,
            urlSession: Self.makeSession()
        )

        let srcA = Source(id: "src-a", kind: .opds, name: "A", baseURL: URL(string: "https://\(hostA)")!)
        let srcB = Source(id: "src-b", kind: .opds, name: "B", baseURL: URL(string: "https://\(hostB)")!)
        try env.catalogStore.upsertSources([srcA, srcB])
        env.reloadFromStore()

        let edA = Edition(
            id: "a:v1:d",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "a:v1",
            remoteURL: URL(string: "https://\(hostA)/fast.epub")!
        )
        let volA = Volume(id: "a:v1", sourceID: srcA.id, seriesID: "sa", title: "A", mediaKind: .epub, editions: [edA])

        let edASlow = Edition(
            id: "a:v2:d",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "a:v2",
            remoteURL: URL(string: "https://\(hostA)/slow.epub")!
        )
        let volASlow = Volume(id: "a:v2", sourceID: srcA.id, seriesID: "sa", title: "ASlow", mediaKind: .epub, editions: [edASlow])

        let edB = Edition(
            id: "b:v1:d",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: "b:v1",
            remoteURL: URL(string: "https://\(hostB)/fast.epub")!
        )
        let volB = Volume(id: "b:v1", sourceID: srcB.id, seriesID: "sb", title: "B", mediaKind: .epub, editions: [edB])

        let cachedA = try await env.resolveLocalEPUBFile(for: volA, edition: edA)
        let cachedB = try await env.resolveLocalEPUBFile(for: volB, edition: edB)
        #expect(FileManager.default.fileExists(atPath: cachedA.path))
        #expect(FileManager.default.fileExists(atPath: cachedB.path))

        // Start a slow download on srcA, then change srcA's URL -> cancels in-flight task & clears srcA cache directory.
        let inFlightBeforeURLChange = Task {
            try await env.resolveLocalEPUBFile(for: volASlow, edition: edASlow)
        }
        for _ in 0..<200 where !slowStarted.get() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(slowStarted.get())

        _ = try await env.saveSource(
            existingID: srcA.id,
            kind: .opds,
            name: "A Moved",
            baseURL: URL(string: "https://\(hostA)/moved")!,
            sourceCredentials: nil,
            replaceCredentials: false
        )
        slowSemaphore.signal()
        await #expect(throws: CancellationError.self) {
            _ = try await inFlightBeforeURLChange.value
        }
        #expect(!FileManager.default.fileExists(atPath: env.epubCacheDirectory(forSourceID: srcA.id).path))
        #expect(FileManager.default.fileExists(atPath: cachedB.path))

        // Re-cache srcA, then deleteSource(srcA) -> deletes srcA directory, preserves srcB.
        let cachedAAgain = try await env.resolveLocalEPUBFile(for: volA, edition: edA)
        #expect(FileManager.default.fileExists(atPath: cachedAAgain.path))
        let updatedSrcA = try #require(env.source(id: srcA.id))
        try env.deleteSource(updatedSrcA)
        #expect(!FileManager.default.fileExists(atPath: env.epubCacheDirectory(forSourceID: srcA.id).path))
        #expect(FileManager.default.fileExists(atPath: cachedB.path))

        // Add legacy flat .epub + .meta and verify clearEPUBCache clears subdirectories AND legacy flat files.
        let legacyEPUB = cacheDir.appendingPathComponent("legacy-flat.epub")
        let legacyMeta = cacheDir.appendingPathComponent("legacy-flat.meta")
        let inFlightTmp = cacheDir.appendingPathComponent("in-flight.tmp")
        try Data("legacy".utf8).write(to: legacyEPUB)
        try Data("{}".utf8).write(to: legacyMeta)
        try Data("tmp".utf8).write(to: inFlightTmp)

        env.clearEPUBCache()

        #expect(!FileManager.default.fileExists(atPath: cachedB.path))
        #expect(!FileManager.default.fileExists(atPath: env.epubCacheDirectory(forSourceID: srcB.id).path))
        #expect(!FileManager.default.fileExists(atPath: legacyEPUB.path))
        #expect(!FileManager.default.fileExists(atPath: legacyMeta.path))
        #expect(FileManager.default.fileExists(atPath: inFlightTmp.path))
    }

    @Test("Cancelled revalidation download propagates CancellationError instead of falling back to cached EPUB")
    @MainActor
    func cancelledRevalidationPropagatesCancellationInsteadOfOfflineFallback() async throws {
        let host = "opds-cancel-reval-\(UUID().uuidString.lowercased()).local"
        let tempRoot = try Self.makeTempRoot("cancel-reval")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let epubData = try Self.makeEPUBData(title: "Cached Book")
        let returnURLErrorCancelled = AppUITestBox(false)
        let holdRevalidation = AppUITestBox(false)
        let revalidationStarted = AppUITestBox(false)
        let revalidationGate = DispatchSemaphore(value: 0)

        AppUITestURLProtocol.register(host: host) { request in
            let url = try #require(request.url)
            if returnURLErrorCancelled.get() {
                throw URLError(.cancelled)
            }
            if holdRevalidation.get() {
                revalidationStarted.set(true)
                _ = revalidationGate.wait(timeout: .now() + 5)
                throw URLError(.cancelled)
            }
            return (
                HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["Content-Type": "application/epub+zip", "ETag": "\"v1\""]
                )!,
                epubData
            )
        }
        defer {
            revalidationGate.signal()
            AppUITestURLProtocol.unregister(host: host)
        }

        let db = try DatabaseManager.inMemory()
        let defaultsBox = EphemeralUserDefaults()
        let cacheDir = tempRoot.appendingPathComponent("EPUBCache", isDirectory: true)
        let env = AppEnvironment(
            database: db,
            epubCacheDirectory: cacheDir,
            userDefaults: defaultsBox.defaults,
            urlSession: Self.makeSession()
        )

        let source = Source(id: "opds-cancel", kind: .opds, name: "Catalog", baseURL: URL(string: "https://\(host)")!)
        try env.catalogStore.upsertSources([source])
        let volID = "opds-cancel:vol:1"
        let ed = Edition(
            id: "\(volID):default",
            key: "default",
            label: "EPUB",
            pageCount: 0,
            isDefault: true,
            mediaKind: .epub,
            volumeID: volID,
            remoteURL: URL(string: "https://\(host)/book.epub")!
        )
        let vol = Volume(id: volID, sourceID: source.id, seriesID: "s1", title: "Book", mediaKind: .epub, editions: [ed])

        // 1. Seed cache with ETag "v1".
        let cachedURL = try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        #expect(FileManager.default.fileExists(atPath: cachedURL.path))

        // 2. Transport throws URLError(.cancelled) during conditional revalidation -> must throw CancellationError, not return cachedURL.
        returnURLErrorCancelled.set(true)
        await #expect(throws: CancellationError.self) {
            _ = try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        }

        // 3. Task cancellation while revalidation is in flight -> must throw CancellationError, not return cachedURL.
        returnURLErrorCancelled.set(false)
        holdRevalidation.set(true)
        let revalidationTask = Task {
            try await env.resolveLocalEPUBFile(for: vol, edition: ed)
        }
        for _ in 0..<200 where !revalidationStarted.get() {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(revalidationStarted.get())
        revalidationTask.cancel()
        revalidationGate.signal()
        await #expect(throws: CancellationError.self) {
            _ = try await revalidationTask.value
        }
    }
}
