import CoreModels
import Foundation
import Testing
@testable import AppUI

@Suite("Address of a source in its row")
struct SourceAddressTests {
    @Test(
        "Shows the server and its port, and nothing that can hold a password or a key",
        arguments: [
            ("https://reader:secret@books.home.example/opds", "https://books.home.example"),
            ("https://books.home.example/opds?apikey=secret", "https://books.home.example"),
            ("https://books.home.example/opds#secret", "https://books.home.example"),
            // A Kavita server gives out addresses with the key in the path.
            ("https://books.home.example/api/opds/secret", "https://books.home.example"),
            ("http://reader:secret@books.home.example:8080/opds/v1.2?token=secret#top", "http://books.home.example:8080"),
            ("http://[fd00::1]:5000/api/opds/secret", "http://[fd00::1]:5000"),
            ("https://books.home.example", "https://books.home.example"),
        ]
    )
    func remoteSource(address: String, shown: String) throws {
        let url = try #require(URL(string: address))
        let source = Source(id: "s1", kind: .opds, name: "Home", baseURL: url)

        #expect(source.addressLine == shown)
        // Sign-in can depend on what the row leaves out.
        #expect(source.baseURL == url)
    }

    @Test("A source without an address is said to be on this device")
    func localSource() {
        #expect(Source(id: "local", kind: .local, name: "Imports").addressLine == "Stored locally on this device")
    }
}
