import Foundation
import Testing
@testable import CoreModels
@testable import TaiyakuAPI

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

private struct PositionSavesContractFixture: Decodable {
    struct Wire: Decodable {
        let get: TaiyakuProgressResponseDTO
        let getClearedEmpty: TaiyakuProgressResponseDTO
        let put: TaiyakuPutProgressRequestDTO
        let putWithClear: TaiyakuPutProgressRequestDTO
        let putNullClear: TaiyakuPutProgressRequestDTO
        let refusedEmpty: TaiyakuProgressResponseDTO
    }

    struct ClientVector: Decodable {
        let name: String
        let answer: [PositionSaveRefusalPosition]
        let cleared: String?
        let save: PositionSaveRefusalSave
        let laterOwn: [String]
        let unconfirmedOwn: PositionSaveKnewMap
        let openReader: Bool
        let isNewest: Bool
        let action: PositionSaveRefusalAction
    }

    let wire: Wire
    let client: [ClientVector]
}

@Suite("PositionSaveContractTests")
struct PositionSaveContractTests {
    @Test func testWireContractBodies() throws {
        let data = try Data(contentsOf: positionSavesContractURL())
        let fixture = try JSONDecoder().decode(PositionSavesContractFixture.self, from: data)

        #expect(fixture.wire.get.positions.count == 2)
        #expect(fixture.wire.get.cleared == nil)
        #expect(fixture.wire.get.positions[0].edition == "en")
        #expect(fixture.wire.get.positions[0].slot == 11)
        #expect(fixture.wire.get.positions[0].save == "w1")
        #expect(fixture.wire.get.positions[1].edition == "raw")
        #expect(fixture.wire.get.positions[1].slot == 4)
        #expect(fixture.wire.get.positions[1].save == "r1")

        #expect(fixture.wire.getClearedEmpty.positions.isEmpty)
        #expect(fixture.wire.getClearedEmpty.cleared == "c1")

        #expect(fixture.wire.put.edition == "en")
        #expect(fixture.wire.put.slot == 11)
        #expect(fixture.wire.put.save == "p1")
        #expect(fixture.wire.put.knew == ["en": ["w1"], "raw": ["r1"]])
        #expect(fixture.wire.put.knewClear == .absent)

        let reencoded = try JSONEncoder().encode(fixture.wire.put)
        let redecoded = try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: reencoded)
        #expect(redecoded == fixture.wire.put)
        let putObject = try #require(JSONSerialization.jsonObject(with: reencoded) as? [String: Any])
        #expect(!putObject.keys.contains("knew_clear"))

        #expect(fixture.wire.putWithClear.knewClear == .id("c1"))
        let putWithClearData = try JSONEncoder().encode(fixture.wire.putWithClear)
        let putWithClearObject = try #require(JSONSerialization.jsonObject(with: putWithClearData) as? [String: Any])
        #expect(putWithClearObject["knew_clear"] as? String == "c1")
        #expect(try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: putWithClearData) == fixture.wire.putWithClear)

        #expect(fixture.wire.putNullClear.knewClear == .null)
        let putNullClearData = try JSONEncoder().encode(fixture.wire.putNullClear)
        let putNullClearObject = try #require(JSONSerialization.jsonObject(with: putNullClearData) as? [String: Any])
        #expect(putNullClearObject.keys.contains("knew_clear"))
        #expect(putNullClearObject["knew_clear"] is NSNull)
        #expect(try JSONDecoder().decode(TaiyakuPutProgressRequestDTO.self, from: putNullClearData) == fixture.wire.putNullClear)

        #expect(fixture.wire.refusedEmpty.positions.isEmpty)
        #expect(fixture.wire.refusedEmpty.cleared == nil)
    }

    @Test func testClientRefusalContract() throws {
        let data = try Data(contentsOf: positionSavesContractURL())
        let fixture = try JSONDecoder().decode(PositionSavesContractFixture.self, from: data)

        #expect(fixture.client.count == 35)
        for vector in fixture.client {
            let input = PositionSaveRefusalCase(
                answer: vector.answer,
                cleared: vector.cleared,
                save: vector.save,
                laterOwn: vector.laterOwn,
                unconfirmedOwn: vector.unconfirmedOwn,
                openReader: vector.openReader,
                isNewest: vector.isNewest
            )
            let actual = PositionSaveCheck.classifyRefusal(input)
            #expect(actual == vector.action, "Mismatch for contract case: \(vector.name)")
        }
    }
}
