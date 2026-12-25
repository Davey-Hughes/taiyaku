import Foundation
import Testing

@Suite("InMemoryUserDefaults")
struct InMemoryUserDefaultsTests {
    @Test("no test opens real settings")
    func noTestOpensRealSettings() throws {
        let tests = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(files.contains { $0.lastPathComponent == "InMemoryUserDefaults.swift" })

        // `Regex` has no lookbehind, which keeps `InMemoryUserDefaults(suiteName:)` out.
        let realSettings = try NSRegularExpression(
            pattern: #"(?<![A-Za-z])UserDefaults(\.standard|(\.init)?\s*\(\s*(suiteName:|\)))"#
        )
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for match in realSettings.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                let line = (text as NSString).substring(to: match.range.location).components(separatedBy: "\n").count
                Issue.record("""
                \(file.lastPathComponent):\(line) opens real settings, and a real suite leaves a file in \
                ~/Library/Preferences for good. Use InMemoryUserDefaults(suiteName:).
                """)
            }
        }
    }

    @Test("every kind of value reads back, and none reaches the settings service")
    func valuesStayInMemory() throws {
        let suiteName = "taiyaku.test.memory.\(UUID().uuidString)"
        let defaults: UserDefaults = InMemoryUserDefaults(suiteName: suiteName)
        let key = { (kind: String) in "\(suiteName).\(kind)" }
        let url = try #require(URL(string: "https://example.com/opds"))

        defaults.set("text", forKey: key("string"))
        defaults.set(Data([1, 2]), forKey: key("data"))
        defaults.set(["a", "b"], forKey: key("strings"))
        defaults.set(["a": ["b"]], forKey: key("dictionary"))
        defaults.set(true, forKey: key("bool"))
        defaults.set(7, forKey: key("integer"))
        defaults.set(1.5, forKey: key("double"))
        defaults.set(Float(2.5), forKey: key("float"))
        defaults.set(url, forKey: key("url"))

        #expect(defaults.string(forKey: key("string")) == "text")
        #expect(defaults.data(forKey: key("data")) == Data([1, 2]))
        #expect(defaults.stringArray(forKey: key("strings")) == ["a", "b"])
        #expect(defaults.dictionary(forKey: key("dictionary")) as? [String: [String]] == ["a": ["b"]])
        #expect(defaults.object(forKey: key("bool")) as? Bool == true)
        #expect(defaults.bool(forKey: key("bool")))
        #expect(defaults.integer(forKey: key("integer")) == 7)
        #expect(defaults.double(forKey: key("double")) == 1.5)
        #expect(defaults.float(forKey: key("float")) == 2.5)
        #expect(defaults.url(forKey: key("url")) == url)

        for kind in ["string", "data", "strings", "dictionary", "bool", "integer", "double", "float", "url"] {
            #expect(CFPreferencesCopyAppValue(key(kind) as CFString, suiteName as CFString) == nil, "\(kind)")
            #expect(CFPreferencesCopyAppValue(key(kind) as CFString, kCFPreferencesCurrentApplication) == nil, "\(kind)")
        }
    }

    @Test("a value goes when it is set to nil, removed, or its suite is removed")
    func valuesGo() {
        let defaults = InMemoryUserDefaults(suiteName: "mine")
        for key in ["nil", "removed", "kept"] { defaults.set("value", forKey: key) }

        defaults.set(nil as Data?, forKey: "nil")
        defaults.removeObject(forKey: "removed")
        #expect(defaults.object(forKey: "nil") == nil)
        #expect(defaults.object(forKey: "removed") == nil)

        defaults.removePersistentDomain(forName: "another")
        #expect(defaults.string(forKey: "kept") == "value")
        defaults.removePersistentDomain(forName: "mine")
        #expect(defaults.object(forKey: "kept") == nil)
    }

    @Test("a stored key is listed until its suite is removed")
    func valuesAreListed() {
        let defaults: UserDefaults = InMemoryUserDefaults(suiteName: "mine")
        defaults.set([1, 2], forKey: "key")
        #expect(defaults.dictionaryRepresentation()["key"] as? [Int] == [1, 2])

        defaults.removePersistentDomain(forName: "mine")
        #expect(defaults.dictionaryRepresentation()["key"] == nil)
    }

    @Test("two suites share nothing, whatever their names")
    func suitesAreSeparate() {
        let first = InMemoryUserDefaults(suiteName: "same")
        let second = InMemoryUserDefaults(suiteName: "same")
        first.set("value", forKey: "key")
        #expect(second.object(forKey: "key") == nil)
    }
}
