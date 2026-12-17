import Foundation
import Testing
@testable import CoreModels

struct SourceAuthorizationTests {
    private static let secret = "Basic dXNlcjpwYXNz"

    private func request(source: String, link: String) throws -> URLRequest {
        let authorization = try #require(
            SourceAuthorization(headerValue: Self.secret, sourceURL: URL(string: source))
        )
        return URLRequest(url: try #require(URL(string: link)), authorization: authorization)
    }

    @Test("The credential goes to the source's own origin", arguments: [
        ("https://storage.example/opds", "https://storage.example/opds/v2/page?n=2"),
        ("https://storage.example/opds", "https://STORAGE.example:443/cover"),
        ("https://storage.example:8443/opds", "https://storage.example:8443/cover"),
        ("http://192.168.1.5:8080/opds", "http://192.168.1.5:8080/cover"),
        ("http://storage.example/opds", "http://storage.example:80/cover"),
        ("http://storage.example:8080/opds", "https://storage.example/cover"),
        ("http://storage.example:8080/opds", "https://storage.example:8080/cover"),
        ("http://storage.example/opds", "https://storage.example:80/cover"),
        ("http://[::1]:8080/opds", "http://[::1]:8080/cover"),
        ("http://[::1]:8080/opds", "https://[::1]/cover"),
    ])
    func credentialStaysOnOrigin(source: String, link: String) throws {
        let request = try request(source: source, link: link)
        #expect(request.url?.absoluteString == link)
        #expect(request.value(forHTTPHeaderField: "Authorization") == Self.secret)
        #expect(request.httpShouldHandleCookies)
    }

    @Test("No credential and no cookies go to any other origin", arguments: [
        ("https://storage.example/opds", "https://cdn.example/cover"),
        ("https://storage.example/opds", "http://cdn.example/cover"),
        ("https://storage.example/opds", "https://storage.example:8443/cover"),
        ("https://storage.example/opds", "https://storage.example.evil.test/cover"),
        ("https://storage.example/opds", "https://sub.storage.example/cover"),
        ("https://storage.example/opds", "https://storage.example@evil.test/cover"),
        ("http://storage.example:8080/opds", "http://storage.example:9090/cover"),
        ("http://storage.example/opds", "https://cdn.example/cover"),
        ("http://storage.example:8080/opds", "https://storage.example:8443/cover"),
        ("http://storage.example/opds", "https://storage.example:8443/cover"),
        ("http://storage.example/opds", "https://storage.example:8080/cover"),
    ])
    func otherOriginsGetNothing(source: String, link: String) throws {
        let request = try request(source: source, link: link)
        #expect(request.url?.absoluteString == link)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!request.httpShouldHandleCookies)
    }

    /// One host as a person types it, as an address is saved, and as `URLSession` gives the target of a
    /// redirect whose `Location` is not ASCII.
    private static let spellings = [
        "http://bücher.test:8080", "http://BÜCHER.test:8080", "http://bu\u{308}cher.test:8080",
        "http://xn--bcher-kva.test:8080", "http://XN--BCHER-KVA.test:8080",
        "http://b%C3%BCcher.test:8080", "http://b%c3%bccher.test:8080", "http://B%C3%9CCHER.test:8080",
    ]

    @Test("A host is the same server however its letters are written", arguments: spellings)
    func spellingsOfOneHost(source: String) throws {
        let relative = try #require(URL(string: "cover", relativeTo: URL(string: source + "/opds/")))
        for link in Self.spellings.map({ $0 + "/cover" }) + [relative.absoluteString] {
            let request = try request(source: source + "/opds", link: link)
            #expect(request.value(forHTTPHeaderField: "Authorization") == Self.secret, "\(link)")
            #expect(request.httpShouldHandleCookies, "\(link)")
            let redirected = try follow([(302, link)], from: source + "/opds")
            #expect(redirected.value(forHTTPHeaderField: "Authorization") == Self.secret, "\(link)")
        }
        let overTLS = try request(source: source.replacingOccurrences(of: "http:", with: "https:"), link: source + "/cover")
        #expect(overTLS.url?.scheme == "https")
        #expect(overTLS.value(forHTTPHeaderField: "Authorization") == Self.secret)
    }

    @Test("Labels are written as DNS carries them", arguments: [
        ("storage", "storage"), ("my-storage", "my-storage"), ("", ""),
        ("bücher", "xn--bcher-kva"), ("straße", "xn--strae-oqa"), ("ü", "xn--tda"), ("\u{430}pple", "xn--pple-43d"),
        ("日本語", "xn--wgv71a119e"), ("例え", "xn--r8jz45g"), ("테스트", "xn--9t4b11yi5a"), ("münchen-ost", "xn--mnchen-ost-9db"),
        ("3年b組金八先生", "xn--3b-ww4c5e180e575a65lsy2b"), ("ليهمابتكلموشعربي؟", "xn--egbpdaj6bu4bxfgehfvwxn"),
    ])
    func punycode(label: String, ascii: String) {
        #expect(Punycode.asciiLabel(label) == ascii)
    }

    @Test("Hosts that only look alike are different servers", arguments: [
        ("http://apple.test", "http://\u{430}pple.test"),
        ("http://bücher.test", "http://bucher.test"),
        ("http://bücher.test", "http://b\u{438}cher.test"),
        ("http://bücher.test", "http://xn--bcher-kvb.test"),
        ("http://straße.test", "http://strasse.test"),
        ("http://storage.example", "http://storage.example%2F.evil.test"),
        ("http://storage.example", "http://storage.example%2Fevil.test"),
        ("http://storage.example", "http://storage.example%40evil.test"),
        ("http://storage.example", "http://storage.example%3A80.evil.test"),
        ("http://storage.example", "http://storage.example%23.evil.test"),
        ("http://storage.example", "http://storage.example%EF%BC%8Fevil.test"),
        ("http://storage.example", "http://storage%252Eexample"),
        ("http://1.storage.example", "http://%E2%92%88storage.example"),
        ("http://bücher.test", "http://xn--BCHER-koa.test"),
        ("http://storage.example", "http://storage.example."),
    ])
    func lookalikes(one: String, other: String) throws {
        for (source, link) in [(one, other), (other, one)] {
            let request = try request(source: source + "/opds", link: link + "/cover")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil, "\(source) to \(link)")
            #expect(!request.httpShouldHandleCookies)
            let redirected = try follow([(302, link + "/cover")], from: source + "/opds")
            #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil, "\(source) to \(link)")
        }
    }

    @Test("An http link back to an https source is fetched over https at the source's port", arguments: [
        ("https://storage.example/opds", "http://storage.example/a%20b?x=1&y=%2F", "https://storage.example/a%20b?x=1&y=%2F"),
        ("https://storage.example/opds", "http://storage.example:8080/cover", "https://storage.example/cover"),
        ("https://storage.example:8443/opds", "http://storage.example/cover", "https://storage.example:8443/cover"),
    ])
    func httpLinksAreUpgraded(source: String, link: String, fetched: String) throws {
        let request = try request(source: source, link: link)
        #expect(request.url?.absoluteString == fetched)
        #expect(request.value(forHTTPHeaderField: "Authorization") == Self.secret)
    }

    @Test("A source without credentials attaches nothing")
    func anonymousSource() throws {
        let authorization = try #require(
            SourceAuthorization(headerValue: "", sourceURL: URL(string: "https://storage.example/opds"))
        )
        let request = URLRequest(url: try #require(URL(string: "https://storage.example/cover")), authorization: authorization)
        #expect(authorization.headerValue == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!request.httpShouldHandleCookies)
        #expect(SourceAuthorization(headerValue: Self.secret, sourceURL: URL(string: "file:///a.cbz")) == nil)
        #expect(SourceAuthorization(headerValue: Self.secret, sourceURL: nil) == nil)
    }

    private func follow(
        _ hops: [(status: Int, to: String)],
        from start: String,
        method: String = "GET"
    ) throws -> URLRequest {
        let url = try #require(URL(string: start))
        var original = URLRequest(
            url: url,
            authorization: SourceAuthorization(headerValue: Self.secret, sourceURL: url)
        )
        original.httpMethod = method
        original.httpBody = method == "GET" ? nil : Data("{}".utf8)
        let policy = CredentialRedirectPolicy()
        var current = original
        for hop in hops {
            let address = try #require(current.url)
            let response = try #require(
                HTTPURLResponse(url: address, statusCode: hop.status, httpVersion: nil, headerFields: nil)
            )
            // URLSession's own proposal: no Authorization, and a POST turned into a GET.
            let proposed = URLRequest(url: try #require(URL(string: hop.to)))
            current = policy.nextRequest(after: original, response: response, proposed: proposed)
        }
        return current
    }

    @Test("A redirect on the same server, or from http to https on its host, keeps the credential", arguments: [
        ("https://storage.example/opds", "https://storage.example/opds/"),
        ("http://storage.example/opds", "https://storage.example/opds"),
        ("http://storage.example:8080/opds", "https://storage.example/opds"),
        ("http://storage.example:8080/opds", "https://storage.example:8080/opds"),
    ])
    func redirectKeepsCredential(from: String, to: String) throws {
        for status in [301, 302, 303, 307, 308] {
            let next = try follow([(status, to)], from: from)
            #expect(next.url?.absoluteString == to)
            #expect(next.value(forHTTPHeaderField: "Authorization") == Self.secret)
            #expect(next.httpShouldHandleCookies)
        }
    }

    @Test("Any other redirect drops the credential and cookies", arguments: [
        ("https://storage.example/opds", "http://storage.example/opds"),
        ("https://storage.example/opds", "https://storage.example:8443/opds"),
        ("http://storage.example/opds", "http://storage.example:8080/opds"),
        ("https://storage.example/opds", "https://cdn.example/opds"),
        ("http://storage.example:8080/opds", "https://storage.example:8443/opds"),
        ("http://storage.example/opds", "https://storage.example:8443/opds"),
    ])
    func redirectDropsCredential(from: String, to: String) throws {
        let next = try follow([(302, to)], from: from)
        #expect(next.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!next.httpShouldHandleCookies)

        let returned = try follow([(302, to), (302, from)], from: from)
        #expect(returned.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(!returned.httpShouldHandleCookies)
    }

    @Test("The credential does not go back to http after an upgrade to https")
    func downgradeAfterUpgrade() throws {
        let next = try follow(
            [(301, "https://storage.example/opds"), (302, "http://storage.example/opds/")],
            from: "http://storage.example/opds"
        )
        #expect(next.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test("A redirected POST arrives as a POST, except after 303")
    func redirectKeepsMethodAndBody() throws {
        for status in [301, 302, 307, 308] {
            let next = try follow([(status, "https://storage.example/api/keys")], from: "http://storage.example/api/keys", method: "POST")
            #expect(next.httpMethod == "POST")
            #expect(next.httpBody == Data("{}".utf8))
        }
        let seeOther = try follow([(303, "https://storage.example/done")], from: "http://storage.example/api/keys", method: "POST")
        #expect(seeOther.httpMethod == "GET")
        #expect(seeOther.httpBody == nil)
    }

    @Test("A web page where the file should be is a refusal, unless the server says that it has failed", arguments: [
        (200, true), (401, true), (403, true), (404, true), (500, false), (502, false), (503, false), (504, false),
    ])
    func webPageAsRefusal(status: Int, isRefusal: Bool) throws {
        let address = try #require(URL(string: "https://cdn.example/login"))
        let response = try #require(HTTPURLResponse(
            url: address,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/html"]
        ))
        #expect(ForeignServerRefusal.isRefusalWithoutCredential(response) == isRefusal)
    }

    @Test("Only a refusal by another server is blamed on that server")
    func refusalMessages() throws {
        let authorization = try #require(
            SourceAuthorization(headerValue: Self.secret, sourceURL: URL(string: "https://storage.example/opds"))
        )
        let own = try #require(URL(string: "https://storage.example/book.cbz"))
        let ownOverHTTP = try #require(URL(string: "http://storage.example/book.cbz"))
        let foreign = try #require(URL(string: "https://cdn.example:8443/book.cbz"))

        #expect(authorization.refusal(statusCode: 401, requestedURL: own) == nil)
        #expect(authorization.refusal(statusCode: 401, requestedURL: ownOverHTTP) == nil)
        #expect(authorization.refusal(statusCode: 404, requestedURL: foreign) == nil)
        for status in [401, 403] {
            let refusal = try #require(authorization.refusal(statusCode: status, requestedURL: foreign))
            #expect(refusal.cause == .link)
            #expect(
                refusal.localizedDescription
                    == "This link leads to another server, cdn.example:8443, which refused the request. "
                    + "If that is your own server under another name, use that name in the source's address."
            )
        }
        for (droppedCredential, outcome) in [(true, "so your sign-in was not sent"), (false, "which refused the request")] {
            let moved = ForeignServerRefusal(
                cause: .redirect(from: authorization.origin, droppedCredential: droppedCredential),
                server: try #require(WebOrigin(ownOverHTTP)),
                statusCode: 401
            )
            #expect(
                moved.localizedDescription
                    == "https://storage.example redirected to http://storage.example, \(outcome). Check the source's address."
            )
        }
    }
}
