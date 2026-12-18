import CoreModels
import Foundation
import Storage
import TaiyakuAPI
import Testing
@testable import AppUI

/// Answers for one work of 200 pages and for the reading direction, each on its own terms.
private final class ReaderServerStub: @unchecked Sendable {
    enum Directions: CaseIterable {
        case works
        /// A server from before the reading direction was synced.
        case unsupported
        case unreachable
    }

    let host = "taiyaku-reader-\(UUID().uuidString.lowercased()).local"
    private let lock = NSLock()
    private let directions: Directions
    private var isOffline = false
    private var position: (slot: Int, updated: String)?
    private var sentSlots: [Int] = []
    private var writes: [DirectionWrite] = []
    private var positionReads = 0
    private var gates: [String: DispatchSemaphore] = [:]

    init(directions: Directions = .works) {
        self.directions = directions
        AppUITestURLProtocol.register(host: host) { [weak self] request in
            guard let self else { throw URLError(.cancelled) }
            return try self.answer(request)
        }
    }

    deinit {
        AppUITestURLProtocol.unregister(host: host)
    }

    var puts: [Int] { lock.withLock { sentSlots } }
    var chosen: [ReadingDirection?] { lock.withLock { writes.map(\.direction) } }
    var reads: Int { lock.withLock { positionReads } }

    func setOffline(_ isOffline: Bool) {
        lock.withLock { self.isOffline = isOffline }
    }

    /// Another device leaves a place.
    func leave(slot: Int, at date: Date) {
        lock.withLock { position = (slot, Self.stamp(date)) }
    }

    /// Keeps the answers to `path` back until the returned semaphore is signalled.
    func hold(_ path: String) -> DispatchSemaphore {
        let gate = DispatchSemaphore(value: 0)
        lock.withLock { gates[path] = gate }
        return gate
    }

    private func answer(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = try #require(request.url)
        let isPut = request.httpMethod == "PUT"
        if let gate = lock.withLock({ gates[url.path] }) {
            _ = gate.wait(timeout: .now() + 10)
            gate.signal()
        }
        if lock.withLock({ isOffline }) { throw URLError(.notConnectedToInternet) }

        switch url.path {
        case "/api/works/vol-1":
            return respond(url, 200, Self.sidecar)
        case "/api/works/vol-1/progress" where isPut:
            let data = try #require(AppUITestURLProtocol.readBody(from: request))
            let body = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: data)
            lock.withLock {
                sentSlots.append(body.slot)
                position = (body.slot, Self.stamp(Date()))
            }
            return respond(url, 204)
        case "/api/works/vol-1/progress":
            let held = lock.withLock {
                positionReads += 1
                return position
            }
            guard let held else { return respond(url, 204) }
            return respond(url, 200, """
            { "positions": [{ "edition": "raw", "slot": \(held.slot), "updated": "\(held.updated)" }] }
            """)
        case "/api/me", "/api/me/reading-direction":
            return try answerDirection(request, url, isPut: isPut)
        default:
            return respond(url, 404)
        }
    }

    private func answerDirection(_ request: URLRequest, _ url: URL, isPut: Bool) throws -> (HTTPURLResponse, Data) {
        switch directions {
        case .works: break
        case .unsupported where url.path != "/api/me": return respond(url, 404)
        case .unsupported: break
        case .unreachable: throw URLError(.timedOut)
        }
        if url.path == "/api/me" {
            return respond(url, 200, #"{ "user_id": 7 }"#)
        }
        if isPut {
            let data = try #require(AppUITestURLProtocol.readBody(from: request))
            let write = try JSONDecoder().decode(DirectionWrite.self, from: data)
            lock.withLock {
                if !write.seed { writes.append(write) }
            }
            return respond(url, 204)
        }
        let entries = lock.withLock { writes.last }.map {
            [DirectionEntry(target: $0.target, direction: $0.direction, revision: 1)]
        } ?? []
        let snapshot = try JSONEncoder().encode(DirectionSnapshot(userID: 7, entries: entries))
        return respond(url, 200, String(decoding: snapshot, as: UTF8.self))
    }

    private func respond(_ url: URL, _ status: Int, _ json: String = "") -> (HTTPURLResponse, Data) {
        (HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(json.utf8))
    }

    /// The server's own format: UTC, whole seconds.
    private static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter.string(from: date)
    }

    private static let sidecar = """
    {
      "taiyaku": 1,
      "work": { "title": "Work", "reading": "rtl" },
      "editions": {
        "raw": {
          "label": "Raw",
          "members": [{ "path": "raw.cbz", "sha256": "comic", "pages": 200 }],
          "spreads": []
        }
      },
      "hub": "raw",
      "alignments": []
    }
    """
}

/// The reader asks the server where another device stands, and the reading direction has answers of its own to
/// wait for. Neither may hold up, stand in for or repeat the other.
@Suite("Reading direction and progress", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct ReadingDirectionProgressTests {
    private let localTime = Date(timeIntervalSince1970: 1_797_000_000)

    private struct Device {
        let env: AppEnvironment
        let source: Source
        let volume: Volume
        let defaults: EphemeralUserDefaults
    }

    /// A device that last read page 10, which the server has.
    private func device(on server: ReaderServerStub) throws -> Device {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let defaults = EphemeralUserDefaults()
        let env = try AppEnvironment(
            database: DatabaseManager.inMemory(),
            userDefaults: defaults.defaults,
            urlSession: URLSession(configuration: config),
            progressSyncDebounceInterval: .milliseconds(1)
        )
        let source = Source(id: "home", kind: .taiyaku, name: "Home", baseURL: URL(string: "https://\(server.host)")!)
        try env.catalogStore.upsertSources([source])
        let id = TaiyakuClient.volumeID(sourceID: source.id, slug: "vol-1")
        let edition = Edition(
            id: TaiyakuClient.editionID(sourceID: source.id, slug: "vol-1", key: "raw"),
            key: "raw",
            label: "Raw",
            pageCount: 200,
            isDefault: true,
            volumeID: id
        )
        let series = Series(id: "home:series:1", sourceID: source.id, title: "Series", volumeCount: 1, unreadCount: 1)
        let volume = Volume(id: id, sourceID: source.id, seriesID: series.id, title: "Vol. 1", editions: [edition])
        try env.catalogStore.upsertCatalog(
            sourceID: source.id,
            series: [series],
            volumes: [volume],
            editions: [edition],
            pruneMissing: false
        )
        env.reloadFromStore()
        try env.progressStore.saveProgress(place(10, in: volume, at: localTime), needsSync: false)
        return Device(env: env, source: source, volume: volume, defaults: defaults)
    }

    private func place(_ page: Int, in volume: Volume, at date: Date = Date()) -> ReadingProgress {
        ReadingProgress(volumeID: volume.id, editionKey: "raw", pageIndex: page, totalPages: 200, updatedAt: date)
    }

    private func settle(_ device: Device, _ reader: ReaderProgressSession) async {
        while let check = reader.serverCheck {
            await check.value
        }
        await device.env.waitForPendingProgressSyncs()
        await device.env.syncPendingProgress()
        await device.env.directionCoordinator.waitForInFlightSync(sourceID: device.source.id)
    }

    @Test("A direction chosen before the server has said where the reader stands says nothing for the reader",
          arguments: ReaderServerStub.Directions.allCases)
    private func testChoosingBeforeThePositionIsKnown(directions: ReaderServerStub.Directions) async throws {
        let server = ReaderServerStub(directions: directions)
        let device = try device(on: server)
        defer { device.defaults.cleanup() }
        let env = device.env
        server.leave(slot: 150, at: localTime.addingTimeInterval(3_600))
        let answer = server.hold("/api/works/vol-1/progress")

        let session = env.makeReaderSession(volume: device.volume)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        async let preparation = env.prepareTaiyakuReader(for: device.volume, currentEditions: session.editions)
        reader.readerMoved(to: place(11, in: device.volume))

        #expect(env.applyReaderSessionDirection(.ltr, for: session))
        await env.directionCoordinator.waitForInFlightSync(sourceID: device.source.id)
        #expect(server.chosen == (directions == .works ? [.ltr] : []))
        #expect(server.reads == 0)
        #expect(server.puts.isEmpty)

        answer.signal()
        reader.opened(with: try await preparation)
        #expect(reader.offer?.pageIndex == 150)

        #expect(env.applyReaderSessionDirection(.rtl, for: session))
        await settle(device, reader)
        #expect(reader.offer?.pageIndex == 150)
        #expect(server.puts.isEmpty)
        #expect(env.makeReaderSession(volume: device.volume).directionChoice.override == .rtl)

        reader.dismissOffer()
        await settle(device, reader)
        #expect(server.puts == [11])
    }

    @Test("A page is compared and sent while the direction still has no answer")
    func testDirectionThatHangsHoldsNoPageBack() async throws {
        let server = ReaderServerStub()
        let device = try device(on: server)
        defer { device.defaults.cleanup() }
        let env = device.env
        let answer = server.hold("/api/me")

        let session = env.makeReaderSession(volume: device.volume)
        #expect(env.applyReaderSessionDirection(.ltr, for: session))
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(for: device.volume, currentEditions: session.editions))
        reader.readerMoved(to: place(11, in: device.volume))
        await env.waitForPendingProgressSyncs()
        #expect(server.puts == [11])
        #expect(server.chosen.isEmpty)

        answer.signal()
        await settle(device, reader)
        #expect(server.puts == [11])
        #expect(server.chosen == [.ltr])
    }

    @Test("A page turned and a direction chosen offline are each sent once when the app comes back")
    func testComingBackOnlineSendsBothOnce() async throws {
        let server = ReaderServerStub()
        let device = try device(on: server)
        defer { device.defaults.cleanup() }
        let env = device.env
        server.setOffline(true)

        let session = env.makeReaderSession(volume: device.volume)
        let reader = ReaderProgressSession(environment: env, session: session)
        reader.open()
        reader.opened(with: try await env.prepareTaiyakuReader(for: device.volume, currentEditions: session.editions))
        reader.readerMoved(to: place(11, in: device.volume))
        #expect(env.applyReaderSessionDirection(.ltr, for: session))
        await settle(device, reader)
        #expect(reader.offer == nil)
        #expect(env.makeReaderSession(volume: device.volume).directionChoice.override == .ltr)

        reader.sceneLeftForeground()
        server.setOffline(false)
        reader.sceneReturnedToForeground()
        await settle(device, reader)
        await env.syncPendingProgress()
        await env.refreshOnForegroundIfNeeded()
        await settle(device, reader)
        #expect(server.puts == [11])
        #expect(server.chosen == [.ltr])
        #expect(reader.offer == nil)
    }
}
