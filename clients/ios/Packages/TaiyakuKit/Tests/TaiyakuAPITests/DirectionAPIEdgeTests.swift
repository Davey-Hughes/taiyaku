import Foundation
import TestSupport
import Testing
@testable import CoreModels
@testable import TaiyakuAPI

@Suite(.timeLimit(.minutes(1)))
struct DirectionAPIEdgeTests {
    private static let account = "/base/api/me"
    private static let directions = "/base/api/me/reading-direction"

    private let write = DirectionWrite(
        target: .series(42), direction: .rtl, seed: false, writer: "7e3c4438-6cb3-45be-93fa-7717bbdd405d", sequence: 1
    )

    /// A proxy can answer with a page of its own. Taken for an empty list, it would drop the choices kept from the server.
    @Test(arguments: [
        StubServer.Answer(body: "<html></html>"),
        StubServer.Answer(body: #"{"user_id":7,"entries":[]}"#, isHTTP: false),
    ])
    func anAnswerThatIsNoListOfDirectionsIsAnError(answer: StubServer.Answer) async throws {
        let server = StubServer([Self.directions: answer])
        defer { server.stop() }
        await #expect(throws: DirectionAPIError.invalidResponse) {
            try await server.client.fetchDirections()
        }
    }

    @Test(arguments: [(7, true), (0, false), (-1, false)])
    func onlyAPositiveNumberNamesAnAccount(id: Int, isAccount: Bool) async throws {
        let server = StubServer([Self.account: .init(body: #"{"user_id":\#(id)}"#)])
        defer { server.stop() }
        if isAccount {
            #expect(try await server.client.fetchDirectionUserID() == id)
        } else {
            await #expect(throws: DirectionAPIError.invalidResponse) {
                try await server.client.fetchDirectionUserID()
            }
        }
    }

    @Test func aRefusedSignInIsToldFromOtherFailures() async throws {
        let server = StubServer([Self.directions: .init(status: 401)])
        defer { server.stop() }
        await #expect(throws: DirectionAPIError.unauthorized) {
            try await server.client.fetchDirections()
        }
        await #expect(throws: DirectionAPIError.unauthorized) {
            try await server.client.putDirection(write)
        }
    }
}
