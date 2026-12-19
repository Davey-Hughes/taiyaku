import Foundation
import Testing
@testable import AppUI
import CoreModels
import TaiyakuAPI

private func positionSavesContractURL(filePath: StaticString = #filePath) -> URL {
    var url = URL(fileURLWithPath: "\(filePath)")
    for _ in 0..<7 {
        url.deleteLastPathComponent()
    }
    return url
        .appendingPathComponent("docs", isDirectory: true)
        .appendingPathComponent("contracts", isDirectory: true)
        .appendingPathComponent("position-saves.json")
}

private struct ServerContractFixture: Decodable {
    struct Stored: Decodable {
        let edition: String
        let save: String
        let finished: Bool
    }

    struct PutSpec: Decodable {
        let edition: String
        let save: String
        let knew: [String: [String]]?
    }

    struct Vector: Decodable {
        let name: String
        let stored: [Stored]
        let overtaken: Bool
        let put: PutSpec
        let verdict: String
    }

    let server: [Vector]
}

@Suite("ProgressServerStub contract")
struct ProgressServerStubContractTests {
    @Test("ProgressServerStub matches all 26 server verdicts in docs/contracts/position-saves.json")
    func testServerContractVectors() async throws {
        let data = try Data(contentsOf: positionSavesContractURL())
        let fixture = try JSONDecoder().decode(ServerContractFixture.self, from: data)
        #expect(fixture.server.count == 26)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppUITestURLProtocol.self]
        let urlSession = URLSession(configuration: config)

        let seedSlot = 99
        let putSlot = 42
        let baseDate = Date(timeIntervalSince1970: 1_797_000_000)

        for vector in fixture.server {
            let server = ProgressServerStub(checkedSaves: true)
            let slug = "vol-contract"

            // Contract `stored` arrays are ordered newest-first; seed oldest-first so order matches.
            for (index, entry) in vector.stored.reversed().enumerated() {
                server.hold(
                    slug: slug,
                    edition: entry.edition,
                    slot: seedSlot,
                    updated: baseDate.addingTimeInterval(TimeInterval(index)),
                    isCompleted: entry.finished,
                    save: entry.save
                )
            }
            if vector.overtaken {
                server.setNextPutOvertaken(slug: slug)
            }

            let client = TaiyakuClient(
                baseURL: URL(string: "https://\(server.host)")!,
                credentials: nil,
                session: urlSession
            )
            let result = try await client.putProgress(
                work: slug,
                edition: vector.put.edition,
                slot: putSlot,
                at: nil,
                end: nil,
                save: vector.put.save,
                knew: vector.put.knew
            )

            switch vector.verdict {
            case "write":
                #expect(result == .saved, "Expected write (204) for '\(vector.name)'")
                #expect(server.puts.last?.didWrite == true, "Expected didWrite == true for '\(vector.name)'")
                let stored = try #require(
                    server.storedPosition(slug: slug, edition: vector.put.edition),
                    "Expected stored position after write for '\(vector.name)'"
                )
                #expect(stored.slot == putSlot, "Expected slot updated on write for '\(vector.name)'")
                #expect(stored.save == vector.put.save, "Expected save updated on write for '\(vector.name)'")
            case "landed":
                #expect(result == .saved, "Expected landed (204) for '\(vector.name)'")
                #expect(server.puts.last?.didWrite == false, "Expected didWrite == false for '\(vector.name)'")
                let stored = try #require(
                    server.storedPosition(slug: slug, edition: vector.put.edition),
                    "Expected existing position preserved on landed for '\(vector.name)'"
                )
                #expect(stored.slot == seedSlot, "Landed retry must not overwrite slot for '\(vector.name)'")
                #expect(stored.save == vector.put.save, "Landed retry must keep save id for '\(vector.name)'")
            case "refuse":
                guard case .conflict(let positions) = result else {
                    Issue.record("Expected refuse (409) for '\(vector.name)', got \(result)")
                    continue
                }
                #expect(server.puts.last?.didWrite == false, "Expected didWrite == false on refuse for '\(vector.name)'")
                #expect(positions.count == vector.stored.count, "Refusal position count mismatch for '\(vector.name)'")
                for (actual, expected) in zip(positions, vector.stored) {
                    #expect(actual.edition == expected.edition, "Refusal edition order mismatch for '\(vector.name)'")
                    #expect(actual.save == expected.save, "Refusal save id mismatch for '\(vector.name)'")
                    #expect((actual.end != nil) == expected.finished, "Refusal finish flag mismatch for '\(vector.name)'")
                }
                for expected in vector.stored {
                    let stored = try #require(server.storedPosition(slug: slug, edition: expected.edition))
                    #expect(stored.slot == seedSlot, "Refusal must not modify stored slot for '\(vector.name)'")
                    #expect(stored.save == expected.save, "Refusal must not modify stored save for '\(vector.name)'")
                }
                if !vector.stored.contains(where: { $0.edition == vector.put.edition }) {
                    #expect(
                        server.storedPosition(slug: slug, edition: vector.put.edition) == nil,
                        "Refusal must not create absent edition for '\(vector.name)'"
                    )
                }
            default:
                Issue.record("Unexpected verdict '\(vector.verdict)' in contract case '\(vector.name)'")
            }
        }
    }
}
