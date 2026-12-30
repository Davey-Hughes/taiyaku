import CoreModels
import Foundation
import Storage
import Testing
@testable import AppUI

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct ReaderProgressSessionEdgeTests {
    /// When a gesture began that was under way before any offer in the test appeared.
    private let beforeOffer = ProcessInfo.processInfo.systemUptime

    /// A reader that went from page 10 to page 11 before the server answered that another device is on page 150.
    private func readerWithOffer(_ volume: Volume, in device: ProgressSyncTests) async throws -> ReaderProgressSession {
        try device.savePending(volume, page: 10)
        try device.env.progressStore.markSynced(volumeID: volume.id, editionKey: "raw")
        device.server.hold(slug: "vol-1", slot: 150, updated: device.localTime.addingTimeInterval(3_600))

        let reader = ReaderProgressSession(
            environment: device.env, session: device.env.makeReaderSession(volume: volume, editionKey: "raw")
        )
        reader.open()
        reader.readerMoved(to: device.turn(volume, to: 11), began: beforeOffer)
        reader.opened(with: try await device.env.prepareTaiyakuReader(for: volume, currentEditions: volume.editions))
        try #require(reader.offer?.pageIndex == 150)
        return reader
    }

    /// A server that names its saves makes an offer that is kept on the device; an older one makes it here alone.
    @Test(arguments: [true, false])
    func anOfferStandsUntilItsOwnEditionIsFinished(namesSaves: Bool) async throws {
        let device = try ProgressSyncTests(checkedSaves: namesSaves)
        let volume = try device.addVolume("vol-1", otherComics: ["en"])
        let reader = try await readerWithOffer(volume, in: device)

        reader.clearOfferForCompletion(editionKey: "en")
        #expect(reader.offer?.pageIndex == 150)
        reader.clearOfferForCompletion(editionKey: "raw")
        #expect(reader.offer == nil)
        reader.close()
        await device.settleSyncs(reader)
    }

    @Test func aFinishReachedUnderAnOfferNobodySawReplacesTheServersPlace() async throws {
        let device = try ProgressSyncTests(checkedSaves: true)
        let volume = try device.addVolume("vol-1")
        let reader = try await readerWithOffer(volume, in: device)
        var last = device.turn(volume, to: 199)
        last.isCompleted = true
        reader.readerMoved(to: last, began: beforeOffer)
        #expect(reader.offer?.pageIndex == 150)
        reader.close()
        await device.settleSyncs(reader)

        // The server takes it only from a device that says it knows the place it replaces.
        #expect(device.server.puts.map(\.status) == [204])
        #expect(device.server.storedPosition(slug: "vol-1")?.slot == 199)
        #expect(device.server.isFinished("raw"))
    }

    @Test func aReaderThatNeedsNoServerSendsItsFirstTurn() async throws {
        let device = try ProgressSyncTests()
        let volume = try device.addVolume("vol-1")
        let reader = ReaderProgressSession(environment: device.env, session: device.env.makeReaderSession(volume: volume))
        reader.open()
        reader.openedWithoutServer()
        reader.show(device.turn(volume, to: 10))
        reader.readerMoved(to: device.turn(volume, to: 11), began: ProcessInfo.processInfo.systemUptime)
        await device.env.waitForPendingProgressSyncs()

        #expect(device.server.puts.map(\.body.slot) == [11])
        reader.close()
    }
}
