import Foundation
import Testing
@testable import CoreModels

@Suite(.timeLimit(.minutes(1)))
struct DirectionSyncEdgeTests {
    // MARK: - Scopes

    @Test func anAddressWithoutAHostNamesTheSameServerWithOrWithoutItsLastSlash() throws {
        let typed = DirectionScope.remote(sourceID: "s", serverURL: " books.local:8080// ", userID: 1)
        let stored = DirectionScope.remote(sourceID: "s", serverURL: "books.local:8080", userID: 1)
        #expect(typed == stored)
        #expect(Set([typed, stored]).count == 1)
        let url = try #require(URL(string: "books.local/library/"))
        #expect(DirectionScope.normalizeServerURL(url) == "books.local/library")
    }

    @Test(arguments: [
        ("http://", "http:"), ("https:///library/", "https:///library"), ("http://:8080/", "http://:8080"),
    ])
    func anAddressWithASchemeAndNoHostIsComparedAsText(address: String, compared: String) throws {
        #expect(DirectionScope.normalizeServerURL(address) == compared)
        #expect(DirectionScope.normalizeServerURL(try #require(URL(string: address))) == compared)
    }

    @Test func aDeviceAndAnAccountOfOneSourceAreDifferentScopes() {
        let device = DirectionScope.local(sourceID: "s")
        let account = DirectionScope.remote(sourceID: "s", serverURL: "https://books.example", userID: 1)
        #expect(device != account)
        #expect(device != .local(sourceID: "other"))
        let values = [device: "device", account: "account"]
        #expect(values[.local(sourceID: "s")] == "device")
        #expect(values[.local(sourceID: "other")] == nil)
        #expect(values[account] == "account")
        #expect([device, account].map(\.sourceID) == ["s", "s"])
        #expect(DirectionScope.local(sourceID: "other").sourceID == "other")
    }

    // MARK: - Reading an answer

    private static func entry(target: String, revision: Int = 3, extra: String = "") -> String {
        #"{"target":\#(target),"direction":"rtl","revision":\#(revision)\#(extra)}"#
    }

    @Test(arguments: [
        #"{"kind":"library","id":4,"slug":"a"}"#,
        #"{"kind":"library","id":0}"#,
        #"{"kind":"series","id":4,"slug":"a"}"#,
        #"{"kind":"work","slug":"a","id":4}"#,
        #"{"kind":"work","slug":""}"#,
    ])
    func anAnswerWithATargetOutsideTheContractIsRefused(target: String) {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DirectionEntry.self, from: Data(Self.entry(target: target).utf8))
        }
    }

    @Test func anAnswerWithAnUnknownFieldOrANumberBelowOneIsRefused() throws {
        let work = #"{"kind":"work","slug":"a"}"#
        let good = Self.entry(target: work)
        let decoder = JSONDecoder()
        let snapshot = try decoder.decode(
            DirectionSnapshot.self, from: Data(#"{"user_id":7,"entries":[\#(good)]}"#.utf8)
        )
        #expect(snapshot.userID == 7)
        #expect(snapshot.entries == [DirectionEntry(target: .work(slug: "a"), direction: .rtl, revision: 3)])

        for entry in [Self.entry(target: work, revision: 0), Self.entry(target: work, extra: #","hidden":true"#)] {
            #expect(throws: DecodingError.self, "\(entry)") {
                try decoder.decode(DirectionEntry.self, from: Data(entry.utf8))
            }
        }
        for answer in [#"{"user_id":0,"entries":[]}"#, #"{"user_id":7,"entries":[],"more":true}"#] {
            #expect(throws: DecodingError.self, "\(answer)") {
                try decoder.decode(DirectionSnapshot.self, from: Data(answer.utf8))
            }
        }
    }

    // MARK: - Writing

    @Test(arguments: [
        (DirectionTarget.localSeries("a"), DirectionWireError.localTargetNotAllowed(.localSeries("a"))),
        (.library(0), .invalidTarget(.library(0))),
    ])
    func anEntryWithATargetTheServerCannotHoldIsNotWritten(target: DirectionTarget, error: DirectionWireError) {
        #expect(throws: error) {
            try JSONEncoder().encode(DirectionEntry(target: target, direction: .rtl, revision: 1))
        }
    }

    @Test func aChangeForAWorkWithoutANameIsNotValid() {
        let write = DirectionWrite(
            target: .work(slug: ""), direction: .rtl, seed: false, writer: UUID().uuidString, sequence: 1
        )
        #expect(throws: DirectionWireError.invalidTarget(.work(slug: ""))) { try write.validate() }
    }

    @Test func aRefusedNumberIsNamedInTheMessage() throws {
        let revision = try #require(#expect(throws: DirectionWireError.self) {
            try JSONEncoder().encode(DirectionEntry(target: .global, direction: .rtl, revision: -31))
        })
        #expect(revision == .invalidRevision(-31))
        #expect(revision.localizedDescription.contains("-31"))

        let user = try #require(#expect(throws: DirectionWireError.self) {
            try JSONEncoder().encode(DirectionSnapshot(userID: -47, entries: []))
        })
        #expect(user == .invalidUserID(-47))
        #expect(user.localizedDescription.contains("-47"))

        #expect(DirectionWireError.invalidTarget(.series(-53)).localizedDescription.contains("-53"))
    }
}
