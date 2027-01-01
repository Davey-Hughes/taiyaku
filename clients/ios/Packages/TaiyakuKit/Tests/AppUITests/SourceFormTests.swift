#if canImport(UIKit)
import CoreModels
import Foundation
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// The form that adds a server or edits one, worked by the words on it.
///
/// The way to sign in is chosen in a menu, which cannot be opened here. A draft or a saved source brings it instead.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SourceFormTests {
    @Test("Save adds the server, keeps its sign-in and closes the form", arguments: [SourceKind.taiyaku, .opds])
    func saveAddsTheServer(kind: SourceKind) async throws {
        let signIns = InMemoryCredentialProvider()
        let environment = try await OPDSLibrary(credentials: signIns).environment
        let server = CatalogServer()
        server.listTaiyakuSeries("Harbour")
        server.listOPDSSeries(["Harbour"])
        server["/api/keys"] = .feed(#"{"secret":"tyk_new"}"#)
        environment.saveSourceEditorDraft(SourceEditorDraft(authMode: .basic), for: kind)
        let screen = HostedScreen.sources(of: environment)
        defer { screen.close() }

        try await fillInAndSave(kind, at: server.url(kind == .taiyaku ? "" : "/opds"), on: screen)

        await screen.expectGone("Server URL", beside: "Attic")
        #expect(environment.sources.map(\.name).sorted() == ["Attic", "Komga"])
        let added = try #require(environment.sources.first { $0.name == "Attic" })
        // A Taiyaku server gives a key for the password, which is then not kept.
        let signIn: SourceCredentials = kind == .taiyaku
            ? .apiKey("tyk_new") : .basic(username: "reader", password: "hunter2")
        #expect(try signIns.of(added) == signIn)
        #expect(!environment.hasSourceEditorDraft(for: kind))
    }

    enum Refusal: CaseIterable, Sendable {
        case signIn, error, noAnswer

        var answer: CatalogServer.Answer {
            switch self {
            case .signIn: .status(401)
            case .error: .status(500)
            case .noAnswer: .failure(.timedOut)
            }
        }

        var message: String {
            switch self {
            case .signIn: "Authentication failed. Check your credentials."
            case .error: "Server returned HTTP 500."
            case .noAnswer: URLError(.timedOut).localizedDescription
            }
        }
    }

    @Test("A save that the server refuses keeps the form open, says why and adds nothing", arguments: Refusal.allCases)
    func refusedSaveKeepsTheForm(refusal: Refusal) async throws {
        let environment = try await OPDSLibrary().environment
        let server = CatalogServer()
        server["/api/keys"] = refusal.answer
        environment.saveSourceEditorDraft(SourceEditorDraft(authMode: .basic), for: .taiyaku)
        let screen = HostedScreen.sources(of: environment)
        defer { screen.close() }

        try await fillInAndSave(.taiyaku, at: server.url(""), on: screen)

        await screen.expectToShow(refusal.message)
        #expect(screen.text(in: "Server Name") == "Attic")
        #expect(screen.text(in: "Server URL") == server.url("").absoluteString)
        #expect(screen.text(in: "Username") == "reader")
        #expect(screen.text(in: "Password") == "hunter2")
        #expect(environment.sources.map(\.name) == ["Komga"])
    }

    @Test("Test Connection says what it found or what failed", arguments: [
        (SourceKind.taiyaku, nil, "Connected • 1 series"),
        (.taiyaku, 401, "Authentication failed. Check your credentials."),
        (.taiyaku, 500, "Server returned HTTP 500."),
        (.opds, nil, "Connected (OPDS 2.0) • Feed"),
        (.opds, 401, "Authentication failed. Please check your OPDS credentials."),
        (.opds, 500, "OPDS server returned HTTP 500."),
    ] as [(SourceKind, Int?, String)])
    func testSaysWhatItFound(kind: SourceKind, status: Int?, message: String) async throws {
        let environment = try await OPDSLibrary().environment
        let server = CatalogServer()
        server.listTaiyakuSeries("Harbour")
        server.listOPDSSeries(["Harbour"])
        if let status {
            for path in ["/opds", "/api/library/status", "/api/library/series"] { server[path] = .status(status) }
        }
        let screen = HostedScreen.form(in: environment) {
            SourceEditorSheet(kind: kind, existingSource: nil, initialDraft: nil)
        }
        defer { screen.close() }

        try await screen.type(server.url(kind == .taiyaku ? "" : "/opds").absoluteString, into: "Server URL")
        try await screen.press("Test Connection")
        await screen.expectToShow(message)
    }

    @Test("An opened connect link shows a filled form and tests it without being asked")
    func connectLinkFillsTheForm() async throws {
        let environment = try await OPDSLibrary().environment
        let server = CatalogServer()
        server.listTaiyakuSeries("Harbour")
        let screen = HostedScreen(RootNavigationView(environment: environment), size: HostedScreen.tallSize)
        defer { screen.close() }

        #expect(environment.handleIncomingURL(try #require(URL(string: server.connectLink(key: "tyk_link")))))
        await screen.expectToShow("Connected • 1 series")
        #expect(screen.text(in: "Server Name") == server.host)
        #expect(screen.text(in: "Server URL") == server.url("").absoluteString)
        #expect(screen.text(in: "API Key") == "tyk_link")
        #expect(server.signIns == [.apiKey("tyk_link")])
        #expect(environment.sources.map(\.name) == ["Komga"])
    }

    enum Code: CaseIterable, Sendable { case address, key, keyWithoutAddress, foreign }

    @Test(
        "A scanned code fills the form, a key alone keeps the address, and a foreign code changes nothing",
        arguments: Code.allCases
    )
    func scannedCodeFillsTheForm(code: Code) async throws {
        let environment = try await OPDSLibrary().environment
        let (typed, scanned) = (CatalogServer(), CatalogServer())
        for server in [typed, scanned] { server.listTaiyakuSeries("Harbour") }
        let draft = SourceEditorDraft(
            name: "Attic", urlText: code == .keyWithoutAddress ? "" : typed.url("").absoluteString, authMode: .apiKey,
            apiKey: "tyk_old"
        )
        let words = switch code {
        case .address: scanned.connectLink(key: "tyk_new")
        case .key, .keyWithoutAddress: "tyk_new"
        case .foreign: "https://books.example/moon-harbour"
        }
        let screen = HostedScreen.form(in: environment) {
            SourceEditorSheet(kind: .taiyaku, existingSource: nil, initialDraft: draft) { onScanned in
                AnyView(StagedScanner(code: words, onScanned: onScanned))
            }
        }
        defer { screen.close() }

        try await screen.press("Scan QR Code")
        try await screen.press("Hold the code before the camera")
        let message = switch code {
        case .address, .key: "Connected • 1 series"
        case .keyWithoutAddress: "API key filled. Enter your server URL to test connection."
        case .foreign: "Unsupported QR payload."
        }
        await screen.expectToShow(message)
        #expect(screen.text(in: "Server Name") == "Attic")
        #expect(screen.text(in: "Server URL") == (code == .address ? scanned.url("").absoluteString : draft.urlText))
        #expect(screen.text(in: "API Key") == (code == .foreign ? "tyk_old" : "tyk_new"))
        #expect(scanned.signIns == (code == .address ? [.apiKey("tyk_new")] : []))
        #expect(typed.signIns == (code == .key ? [.apiKey("tyk_new")] : []))
    }

    @Test("An edit with an empty password keeps the saved sign-in")
    func editKeepsTheSignIn() async throws {
        let signIns = InMemoryCredentialProvider()
        let library = try await OPDSLibrary(credentials: signIns)
        library.serveSeries(["Harbour"])
        let screen = HostedScreen.form(in: library.environment) {
            SourceEditorSheet(kind: .opds, existingSource: library.source, initialDraft: nil)
        }
        defer { screen.close() }

        // The form is there before it has the saved sign-in, and with that comes this field.
        await screen.expectToShow("Username")
        #expect(screen.text(in: "Username") == "reader")
        #expect(screen.text(in: "Password") == "")
        try await screen.type(" upstairs", into: "Server Name")
        try await screen.pressBarButton("Save")
        try await eventually("The edit is not saved") { library.environment.sources.map(\.name) == ["Komga upstairs"] }
        #expect(try signIns.of(library.environment.sources[0]) == .basic(username: "reader", password: "hunter2"))
    }

    @Test("Cancel keeps what was typed as a draft, and Clear Form removes it")
    func cancelKeepsADraft() async throws {
        let environment = try await OPDSLibrary().environment
        let screen = HostedScreen.sources(of: environment)
        defer { screen.close() }
        func addRow() -> String? { screen.labels().first { $0.hasPrefix("Add Taiyaku Server") } }

        try await screen.press("Add Taiyaku Server")
        try await screen.type("Attic", into: "Server Name")
        try await screen.pressBarButton("Cancel")
        try await screen.waitUntilGone("Server URL", beside: "Add Taiyaku Server")
        #expect(addRow()?.contains("Draft") == true)

        try await screen.press("Add Taiyaku Server")
        try await screen.waitFor("Server URL")
        #expect(screen.text(in: "Server Name") == "Attic")
        try await screen.press("Clear Form")
        // Without a word in it, the form does not offer to clear it.
        await screen.expectGone("Clear Form", beside: "Server URL")
        #expect(screen.text(in: "Server Name") == "")
        #expect(!environment.hasSourceEditorDraft(for: .taiyaku))
        try await screen.pressBarButton("Cancel")
        try await screen.waitUntilGone("Server URL", beside: "Add Taiyaku Server")
        #expect(addRow()?.contains("Draft") == false)
    }

    /// Opens the form from the list, which has to have a draft that signs in with a user name and a password.
    private func fillInAndSave(_ kind: SourceKind, at address: URL, on screen: HostedScreen) async throws {
        try await screen.press(kind == .taiyaku ? "Add Taiyaku Server" : "Add OPDS Server")
        try await screen.type("Attic", into: "Server Name")
        try await screen.type(address.absoluteString, into: "Server URL")
        try await screen.type("reader", into: "Username")
        try await screen.type("hunter2", into: "Password")
        try await screen.pressBarButton("Save")
    }
}

/// Stands in for the camera, and goes once it has read the code, as the app's scanner does.
private struct StagedScanner: View {
    let code: String
    let onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Button("Hold the code before the camera") {
            onScanned(code)
            dismiss()
        }
    }
}

private extension HostedScreen {
    static func form(in environment: AppEnvironment, _ form: () -> SourceEditorSheet) -> HostedScreen {
        HostedScreen(form().environment(environment), size: tallSize)
    }
}

private extension InMemoryCredentialProvider {
    func of(_ source: Source) throws -> SourceCredentials? {
        try source.authRef.flatMap(credentials)
    }
}

private extension CatalogServer {
    /// What a Taiyaku server's code holds.
    func connectLink(key: String) -> String {
        "taiyaku://connect?url=\(url("").absoluteString)&key=\(key)"
    }

    /// The keys that its requests came with, and nil if one came without any of those in these tests. It is empty when
    /// there was no request at all.
    var signIns: Set<SourceCredentials?> {
        let keys = ["tyk_link", "tyk_old", "tyk_new"].map(SourceCredentials.apiKey)
        return Set(requests.map { request in
            keys.first { $0.authorizationHeaderValue == request.value(forHTTPHeaderField: "Authorization") }
        })
    }
}
#endif
