import Foundation
import Testing
@testable import AppUI

@Suite("AppBuildInfo")
struct AppAboutTests {
    private let validHash = "0123456789abcdef0123456789abcdef01234567"

    @Test("Valid clean commit formats short hash, label, and commit URL")
    func validCommitClean() {
        let info = AppBuildInfo(
            shortVersion: "1.2.3",
            buildNumber: "45",
            commit: validHash,
            isDirty: false
        )

        #expect(info.commit == validHash)
        #expect(info.isDirty == false)
        #expect(info.shortCommit == "0123456")
        #expect(info.commitDisplay == "0123456")
        #expect(info.commitAccessibilityLabel == "Build 0123456")
        #expect(
            info.commitURL
                == URL(string: "https://github.com/Davey-Hughes/taiyaku/commit/0123456789abcdef0123456789abcdef01234567")
        )
    }

    @Test("Valid dirty commit appends uncommitted changes note and keeps commit URL")
    func validCommitDirty() {
        let info = AppBuildInfo(
            shortVersion: "1.2.3",
            buildNumber: "45",
            commit: validHash,
            isDirty: true
        )

        #expect(info.commit == validHash)
        #expect(info.isDirty == true)
        #expect(info.shortCommit == "0123456")
        #expect(info.commitDisplay == "0123456 (uncommitted changes)")
        #expect(info.commitAccessibilityLabel == "Build 0123456, with uncommitted changes")
        #expect(
            info.commitURL
                == URL(string: "https://github.com/Davey-Hughes/taiyaku/commit/0123456789abcdef0123456789abcdef01234567")
        )
    }

    @Test("Invalid commit hashes are rejected and clear dirty state")
    func invalidCommitsRejected() {
        let candidates: [String?] = [
            nil,
            "",
            String(validHash.dropLast()),
            validHash + "0",
            validHash.uppercased(),
            "0123456789abcdef0123456789abcdef0123456g",
            " \(validHash)",
            "\(validHash)\n",
        ]

        for candidate in candidates {
            #expect(AppBuildInfo.validFullHash(candidate) == nil)

            let info = AppBuildInfo(
                shortVersion: "1.0.0",
                buildNumber: "1",
                commit: candidate,
                isDirty: true
            )
            #expect(info.commit == nil)
            #expect(info.isDirty == false)
            #expect(info.shortCommit == nil)
            #expect(info.commitDisplay == "Unknown build")
            #expect(info.commitAccessibilityLabel == "Unknown build")
            #expect(info.commitURL == nil)
        }
    }

    @Test("Dirty flag without valid commit is ignored in Info.plist dictionary")
    func dirtyFlagWithoutValidCommit() {
        let missingCommitInfo = AppBuildInfo(infoDictionary: [
            AppBuildInfo.dirtyInfoKey: true,
        ])
        #expect(missingCommitInfo.commit == nil)
        #expect(missingCommitInfo.isDirty == false)
        #expect(missingCommitInfo.commitDisplay == "Unknown build")

        let invalidCommitInfo = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: "not-a-hash",
            AppBuildInfo.dirtyInfoKey: true,
        ])
        #expect(invalidCommitInfo.commit == nil)
        #expect(invalidCommitInfo.isDirty == false)
        #expect(invalidCommitInfo.commitDisplay == "Unknown build")
    }

    @Test("Info dictionary parsing reads version, commit, dirty representations, and defaults")
    func infoDictionaryParsingAndDefaults() {
        let defaults = AppBuildInfo(infoDictionary: nil)
        #expect(defaults.shortVersion == "0.1.0")
        #expect(defaults.buildNumber == "1")
        #expect(defaults.versionDisplay == "0.1.0 (1)")
        #expect(defaults.commit == nil)
        #expect(defaults.isDirty == false)
        #expect(defaults.repositoryURL == AppBuildInfo.defaultRepositoryURL)
        #expect(defaults.repositoryDisplayHostPath == "github.com/Davey-Hughes/taiyaku")

        let boolDirty = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "2.4.0",
            "CFBundleVersion": "99",
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: true,
        ])
        #expect(boolDirty.versionDisplay == "2.4.0 (99)")
        #expect(boolDirty.commit == validHash)
        #expect(boolDirty.isDirty == true)

        let trueStringDirty = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: "true",
        ])
        #expect(trueStringDirty.isDirty == true)

        let oneStringDirty = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: "1",
        ])
        #expect(oneStringDirty.isDirty == true)

        let numberDirty = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: NSNumber(value: 1),
        ])
        #expect(numberDirty.isDirty == true)

        let falseStringDirty = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: "false",
        ])
        #expect(falseStringDirty.isDirty == false)

        let zeroNumberDirty = AppBuildInfo(infoDictionary: [
            AppBuildInfo.commitInfoKey: validHash,
            AppBuildInfo.dirtyInfoKey: NSNumber(value: 0),
        ])
        #expect(zeroNumberDirty.isDirty == false)

        let whitespaceAndNonString = AppBuildInfo(infoDictionary: [
            "CFBundleShortVersionString": "   ",
            "CFBundleVersion": "\n\t",
            AppBuildInfo.commitInfoKey: 12345,
            AppBuildInfo.dirtyInfoKey: true,
        ])
        #expect(whitespaceAndNonString.versionDisplay == "0.1.0 (1)")
        #expect(whitespaceAndNonString.commit == nil)
        #expect(whitespaceAndNonString.isDirty == false)
    }

    @Test("A try build names its lane, and a blank or missing one is none")
    func tryLane() {
        #expect(AppBuildInfo(infoDictionary: ["TaiyakuTryLane": "ios-ebook-turns"]).tryLane == "ios-ebook-turns")
        #expect(AppBuildInfo(infoDictionary: ["TaiyakuTryLane": "  "]).tryLane == nil)
        #expect(AppBuildInfo(infoDictionary: nil).tryLane == nil)
    }

    @Test("Only a build with a lane is a try app", arguments: [("ios-ebook-turns", true), (nil, false), ("", false)])
    func isTryApp(lane: String?, isTryApp: Bool) {
        let info = lane.map { ["TaiyakuTryLane": $0] }
        #expect(AppBuildInfo(infoDictionary: info).isTryApp == isTryApp)
    }

    @Test("Only a build with the marker is the App Store's")
    func isAppStoreBuild() {
        #expect(AppBuildInfo(infoDictionary: ["TaiyakuAppStore": true]).isAppStoreBuild)
        #expect(!AppBuildInfo(infoDictionary: ["TaiyakuAppStore": false]).isAppStoreBuild)
        // As a property list gives a number, which Swift takes for a Boolean when asked.
        #expect(!AppBuildInfo(infoDictionary: ["TaiyakuAppStore": NSNumber(value: 1)]).isAppStoreBuild)
        #expect(!AppBuildInfo(infoDictionary: ["CFBundleVersion": "1"]).isAppStoreBuild)
        #expect(!AppBuildInfo(infoDictionary: nil).isAppStoreBuild)
    }

    @Test("Only a Boolean marks the App Store's build", arguments: ["1", "true", "yes", "YES"])
    func isAppStoreBuildByABooleanAlone(text: String) {
        #expect(!AppBuildInfo(infoDictionary: ["TaiyakuAppStore": text]).isAppStoreBuild)
    }

    @Test("The support page's address, and how About shows it")
    func supportAddress() {
        #expect(AppBuildInfo.supportURL == URL(string: "https://taiyaku.app/support"))
        #expect(AppBuildInfo.supportDisplayHostPath == "taiyaku.app/support")
    }

    @Test("The privacy policy's address, and how About shows it")
    func privacyPolicyAddress() {
        #expect(AppBuildInfo.privacyPolicyURL == URL(string: "https://taiyaku.app/privacy"))
        #expect(AppBuildInfo.privacyPolicyDisplayHostPath == "taiyaku.app/privacy")
    }
}

/// A property list in the app target's directory, which this package's tests can only read from the checkout.
private func appPropertyList(named name: String) throws -> [String: Any] {
    let iosRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // AppUITests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // TaiyakuKit
        .deletingLastPathComponent() // Packages
        .deletingLastPathComponent() // ios
    let url = iosRoot.appending(path: "App/\(name)", directoryHint: .notDirectory)
    let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), options: [], format: nil)
    return try #require(plist as? [String: Any])
}

@Suite("App Info.plist")
struct AppInfoPlistTests {
    @Test("Names a reason for local network access and lists no Bonjour services")
    func localNetworkPurpose() throws {
        let info = try appPropertyList(named: "Info.plist")

        #expect(
            info["NSLocalNetworkUsageDescription"] as? String
                == "Taiyaku connects to the server you add on your own network."
        )
        #expect(info["NSBonjourServices"] == nil)
    }

    /// Without this text iOS ends the app when a reader saves a picture from a book.
    @Test("Names a reason for adding a picture to the photo library")
    func photoLibraryPurpose() throws {
        #expect(
            try appPropertyList(named: "Info.plist")["NSPhotoLibraryAddUsageDescription"] as? String
                == "Taiyaku saves a picture to your photo library when you choose Save to Photos."
        )
    }

    /// Without an answer App Store Connect asks about encryption at each upload. The app hashes, and leaves encryption to
    /// the system's HTTPS and keychain, which are typically exempt. Code of its own that encrypts would change that.
    @Test("Answers that the app uses no encryption that Apple wants documents for")
    func encryptionAnswer() throws {
        #expect(try appPropertyList(named: "Info.plist")["ITSAppUsesNonExemptEncryption"] as? Bool == false)
    }

    /// App Review asks what each background mode is for. Apple's header asks for one only for other kinds of task than
    /// the `BGContinuedProcessingTask` that a refresh uses.
    @Test("Names its refresh tasks and declares no background mode")
    func backgroundRefresh() throws {
        let info = try appPropertyList(named: "Info.plist")
        #expect(
            info["BGTaskSchedulerPermittedIdentifiers"] as? [String] == ["$(PRODUCT_BUNDLE_IDENTIFIER).refresh.*"]
        )
        #expect(info["UIBackgroundModes"] == nil)
    }
}

@Suite("App privacy manifest")
struct AppPrivacyManifestTests {
    @Test("Gives Apple's reason for each system feature the app uses")
    func requiredReasons() throws {
        let manifest = try appPropertyList(named: "PrivacyInfo.xcprivacy")
        let entries = try #require(manifest["NSPrivacyAccessedAPITypes"] as? [[String: Any]])
        let reasons = try entries.map { entry in
            (
                try #require(entry["NSPrivacyAccessedAPIType"] as? String),
                try #require(entry["NSPrivacyAccessedAPITypeReasons"] as? [String])
            )
        }

        #expect(entries.count == 3)
        #expect(
            Dictionary(reasons, uniquingKeysWith: +) == [
                "NSPrivacyAccessedAPICategoryFileTimestamp": ["C617.1"],
                "NSPrivacyAccessedAPICategorySystemBootTime": ["35F9.1"],
                "NSPrivacyAccessedAPICategoryUserDefaults": ["CA92.1"],
            ]
        )
    }

    @Test("Declares no tracking and no collected data")
    func noTrackingOrCollection() throws {
        let manifest = try appPropertyList(named: "PrivacyInfo.xcprivacy")

        #expect(manifest["NSPrivacyTracking"] as? Bool == false)
        #expect((manifest["NSPrivacyTrackingDomains"] as? [Any])?.isEmpty == true)
        #expect((manifest["NSPrivacyCollectedDataTypes"] as? [Any])?.isEmpty == true)
    }
}

@Suite("LicensedWork")
struct LicensedWorkTests {
    @Test("Catalog preserves expected order, metadata, and summary label")
    func catalogOrderAndMetadata() {
        let works = LicensedWork.all
        #expect(works.count == 4)
        #expect(works.map(\.id) == ["taiyaku", "grdb-swift", "zipfoundation", "shippori-mincho-b1"])
        #expect(works.map(\.name) == ["taiyaku", "GRDB.swift", "ZIPFoundation", "Shippori Mincho B1"])
        #expect(works.map(\.spdxID) == ["GPL-3.0-or-later", "MIT", "MIT", "OFL-1.1"])
        #expect(works.allSatisfy { !$0.terms.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        #expect(LicensedWork.summaryLabel == "GPL-3.0-or-later & 3 others")
    }

    @Test("All bundled licence texts load with expected headers")
    func allBundledTextsLoad() {
        let expectedHeaders = [
            "taiyaku": "GNU GENERAL PUBLIC LICENSE",
            "grdb-swift": "Gwendal Roué",
            "zipfoundation": "Thomas Zoechling",
            "shippori-mincho-b1": "SIL OPEN FONT LICENSE Version 1.1",
        ]

        for work in LicensedWork.all {
            let text = work.loadText()
            #expect(text != nil, "Expected bundled text for \(work.id)")
            if let text {
                #expect(!text.isEmpty)
                let header = expectedHeaders[work.id]
                #expect(header != nil)
                if let header {
                    #expect(text.contains(header), "Expected \(work.id) text to contain \(header)")
                }
            }
        }
    }

    /// The licences of the code that GRDB.swift took over ask for their notices, which its own licence file lacks.
    @Test("GRDB.swift alone comes with the notices of code by others")
    func noticesOfCodeByOthers() throws {
        #expect(LicensedWork.all.filter { $0.noticesResourceName != nil }.map(\.id) == ["grdb-swift"])
        #expect(LicensedWork.all.filter { $0.loadNotices() != nil }.map(\.id) == ["grdb-swift"])

        let grdb = try #require(LicensedWork.all.first { $0.id == "grdb-swift" })
        let notices = try #require(grdb.loadNotices())
        #expect(notices.contains("Copyright (c) 2005-2019 David Heinemeier Hansson"))
        #expect(notices.contains("Copyright (c) 2014 - 2018 Apple Inc. and the Swift project authors"))
        #expect(notices.contains("Copyright (c) 2014 - 2020 Apple Inc. and the Swift project authors"))
        #expect(notices.contains("Runtime Library Exception to the Apache 2.0 License"))
        #expect(notices.contains("TERMS AND CONDITIONS FOR USE, REPRODUCTION, AND DISTRIBUTION"))
    }

    @Test("The notices of code by others are those of the GRDB.swift that is built, word for word")
    func noticesMatchTheCheckout() throws {
        let checkout = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // AppUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // TaiyakuKit
            .appending(path: ".build/checkouts/GRDB.swift/GRDB", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: checkout.path()) else { return }
        let grdb = try #require(LicensedWork.all.first { $0.id == "grdb-swift" })
        let notices = try #require(grdb.loadNotices())

        for (file, first, last) in [
            ("Utils/Inflections+English.swift", "Copyright (c) 2005-2019 David", "WITH THE SOFTWARE OR THE USE"),
            ("Core/Cursor.swift", "Parts of this file are derived", "See https://swift.org/LICENSE.txt"),
            ("Record/EncodableRecord.swift", "This function is part of the Swift.org", "See https://swift.org/CONTRIBUTORS.txt"),
            ("Record/FetchableRecord.swift", "This function is part of the Swift.org", "See https://swift.org/CONTRIBUTORS.txt"),
        ] {
            let source = try String(contentsOf: checkout.appending(path: file, directoryHint: .notDirectory), encoding: .utf8)
            let lines = source.components(separatedBy: "\n").map { line in
                let line = line.trimmingCharacters(in: .whitespaces)
                return line.hasPrefix("// ") ? String(line.dropFirst(3)) : line == "//" ? "" : line
            }
            let start = try #require(lines.firstIndex { $0.hasPrefix(first) }, "\(file)")
            let end = try #require(lines[start...].firstIndex { $0.hasPrefix(last) }, "\(file)")
            #expect(notices.contains(lines[start...end].joined(separator: "\n")), "\(file)")
        }
    }

    @Test("Missing resource returns nil without crashing")
    func missingResourceReturnsNil() {
        let missing = LicensedWork(
            id: "missing",
            name: "Missing Work",
            spdxID: "MIT",
            terms: "Missing test entry.",
            resourceName: "does-not-exist"
        )
        #expect(missing.loadText() == nil)
    }

    @Test("Bundled licence texts match repository root and dependency checkouts byte-for-byte")
    func taiyakuLicenseMatchesRepoRoot() throws {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let packageRoot = testFileURL
            .deletingLastPathComponent() // AppUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // TaiyakuKit
        let repoRoot = packageRoot
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // clients
            .deletingLastPathComponent() // repo root

        let taiyakuWork = try #require(LicensedWork.all.first(where: { $0.id == "taiyaku" }))
        let taiyakuText = try #require(taiyakuWork.loadText())
        let repoLicenseURL = repoRoot.appending(path: "LICENSE", directoryHint: .notDirectory)
        let repoLicense = try String(contentsOf: repoLicenseURL, encoding: .utf8)
        #expect(taiyakuText == repoLicense)

        let checkoutPairs: [(id: String, relativePath: String)] = [
            ("grdb-swift", ".build/checkouts/GRDB.swift/LICENSE"),
            ("zipfoundation", ".build/checkouts/ZIPFoundation/LICENSE"),
        ]
        for pair in checkoutPairs {
            let checkoutURL = packageRoot.appending(path: pair.relativePath, directoryHint: .notDirectory)
            if FileManager.default.fileExists(atPath: checkoutURL.path()) {
                let work = try #require(LicensedWork.all.first(where: { $0.id == pair.id }))
                let bundledText = try #require(work.loadText())
                let checkoutText = try String(contentsOf: checkoutURL, encoding: .utf8)
                #expect(bundledText == checkoutText)
            }
        }
    }
}

#if os(macOS)
@Suite("InjectBuildInfoScript")
struct InjectBuildInfoScriptTests {
    private let explicitHash = "fedcba9876543210fedcba9876543210fedcba98"
    private let staleHash = "0123456789abcdef0123456789abcdef01234567"

    @Test("A try build gains its lane and colours and claims no links; a regular one loses the try keys")
    func tryBuildKeys() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["CFBundleURLTypes": [["CFBundleURLSchemes": ["taiyaku"]]]], to: plistURL)
        let tryKeys = ["TaiyakuTryLane", "TaiyakuTryAccent", "TaiyakuTryReaderAccent"]

        try runInjectScript(plistURL: plistURL, repoURL: workspace)
        var dict = try readPlist(at: plistURL)
        #expect(tryKeys.allSatisfy { dict[$0] == nil })
        #expect(dict["CFBundleURLTypes"] != nil)

        try runInjectScript(
            plistURL: plistURL,
            repoURL: workspace,
            extraEnv: [
                "TAIYAKU_TRY_LANE": "ios-ebook-turns",
                "TAIYAKU_TRY_ACCENT": "#14897d",
                "TAIYAKU_TRY_READER_ACCENT": "#6fdccb",
            ]
        )
        dict = try readPlist(at: plistURL)
        #expect(dict["TaiyakuTryLane"] as? String == "ios-ebook-turns")
        #expect(dict["TaiyakuTryAccent"] as? String == "#14897d")
        #expect(dict["TaiyakuTryReaderAccent"] as? String == "#6fdccb")
        #expect(dict["CFBundleURLTypes"] == nil)

        try runInjectScript(plistURL: plistURL, repoURL: workspace)
        dict = try readPlist(at: plistURL)
        #expect(tryKeys.allSatisfy { dict[$0] == nil })
    }

    @Test("A lane PlistBuddy could not take is refused, and the plist is left alone")
    func unusableLaneRefused() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["TaiyakuTryLane": "earlier", "CFBundleURLTypes": [String]()], to: plistURL)
        let original = try Data(contentsOf: plistURL)

        for lane in ["ios-\"quoted", "ios-it's", "ios lane", "ios-lane\n"] {
            let result = try launch(
                injectScriptURL().path(),
                arguments: ["--plist", plistURL.path(), "--repo", workspace.path()],
                extraEnv: ["TAIYAKU_TRY_LANE": lane]
            )
            #expect(result.status == 1, "took \(lane)")
            #expect(result.errText.hasPrefix("error: TAIYAKU_TRY_LANE"))
            #expect(try Data(contentsOf: plistURL) == original)
        }
    }

    @Test("Only YES marks an App Store build, and the next build without it loses the marker")
    func appStoreMarker() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        for other in [nil, "", "NO", "yes", "1", "true", "YES "] {
            try runInjectScript(plistURL: plistURL, repoURL: workspace, extraEnv: ["TAIYAKU_APP_STORE": "YES"])
            var dict = try readPlist(at: plistURL)
            #expect(dict["TaiyakuAppStore"] as? Bool == true)
            #expect(AppBuildInfo(infoDictionary: dict).isAppStoreBuild)

            try runInjectScript(
                plistURL: plistURL,
                repoURL: workspace,
                extraEnv: other.map { ["TAIYAKU_APP_STORE": $0] } ?? [:]
            )
            dict = try readPlist(at: plistURL)
            #expect(dict["TaiyakuAppStore"] == nil, "\(other ?? "unset") left the marker")
        }
    }

    @Test("A try app of the App Store version is refused, and the plist is left alone")
    func appStoreLaneRefused() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["TaiyakuTryLane": "earlier"], to: plistURL)
        let original = try Data(contentsOf: plistURL)

        let result = try launch(
            injectScriptURL().path(),
            arguments: ["--plist", plistURL.path(), "--repo", workspace.path()],
            extraEnv: ["TAIYAKU_APP_STORE": "YES", "TAIYAKU_TRY_LANE": "ios-lane"]
        )
        #expect(result.status == 1)
        #expect(result.errText.hasPrefix("error: TAIYAKU_APP_STORE"))
        #expect(try Data(contentsOf: plistURL) == original)
    }

    @Test("Explicit TAIYAKU_COMMIT overrides dirty git repo and forces dirty to false")
    func explicitTaiyakuCommitEnv() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let repoDir = workspace.appending(path: "repo", directoryHint: .isDirectory)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        _ = try makeTempGitRepo(at: repoDir)
        try "dirty modification\n".write(
            to: repoDir.appending(path: "tracked.txt", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        try runInjectScript(
            plistURL: plistURL,
            repoURL: repoDir,
            extraEnv: ["TAIYAKU_COMMIT": explicitHash]
        )

        let dict = try readPlist(at: plistURL)
        #expect(dict[AppBuildInfo.commitInfoKey] as? String == explicitHash)
        #expect(dict[AppBuildInfo.dirtyInfoKey] as? Bool == false)

        let info = AppBuildInfo(infoDictionary: dict)
        #expect(info.commit == explicitHash)
        #expect(info.isDirty == false)
    }

    @Test("Clean git repo writes HEAD commit and sets dirty to false")
    func cleanGitRepo() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let repoDir = workspace.appending(path: "repo", directoryHint: .isDirectory)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        let head = try makeTempGitRepo(at: repoDir)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        try runInjectScript(plistURL: plistURL, repoURL: repoDir)

        let dict = try readPlist(at: plistURL)
        #expect(dict[AppBuildInfo.commitInfoKey] as? String == head)
        #expect(dict[AppBuildInfo.dirtyInfoKey] as? Bool == false)

        let info = AppBuildInfo(infoDictionary: dict)
        #expect(info.commit == head)
        #expect(info.isDirty == false)
    }

    @Test("Dirty tracked file sets dirty to true while untracked file alone stays clean")
    func dirtyGitRepo() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let repoDir = workspace.appending(path: "repo", directoryHint: .isDirectory)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        let head = try makeTempGitRepo(at: repoDir)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        try "untracked\n".write(
            to: repoDir.appending(path: "untracked.txt", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        try runInjectScript(plistURL: plistURL, repoURL: repoDir)

        let untrackedOnlyDict = try readPlist(at: plistURL)
        #expect(untrackedOnlyDict[AppBuildInfo.commitInfoKey] as? String == head)
        #expect(untrackedOnlyDict[AppBuildInfo.dirtyInfoKey] as? Bool == false)

        try "modified tracked content\n".write(
            to: repoDir.appending(path: "tracked.txt", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        try runInjectScript(plistURL: plistURL, repoURL: repoDir)

        let dirtyDict = try readPlist(at: plistURL)
        #expect(dirtyDict[AppBuildInfo.commitInfoKey] as? String == head)
        #expect(dirtyDict[AppBuildInfo.dirtyInfoKey] as? Bool == true)

        let info = AppBuildInfo(infoDictionary: dirtyDict)
        #expect(info.commit == head)
        #expect(info.isDirty == true)
    }

    @Test("Non-git directory deletes stale keys so AppBuildInfo reports Unknown build")
    func clearsStaleKeysInNonGitDirectory() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let nonGitDir = workspace.appending(path: "non-git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nonGitDir, withIntermediateDirectories: true)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)

        try writePlist(
            [
                "CFBundleShortVersionString": "0.1.0",
                AppBuildInfo.commitInfoKey: staleHash,
                AppBuildInfo.dirtyInfoKey: true,
            ],
            to: plistURL
        )

        try runInjectScript(plistURL: plistURL, repoURL: nonGitDir)

        let dict = try readPlist(at: plistURL)
        #expect(dict[AppBuildInfo.commitInfoKey] == nil)
        #expect(dict[AppBuildInfo.dirtyInfoKey] == nil)

        let info = AppBuildInfo(infoDictionary: dict)
        #expect(info.commit == nil)
        #expect(info.isDirty == false)
        #expect(info.commitDisplay == "Unknown build")
    }

    @Test("Invalid TAIYAKU_COMMIT falls back to git HEAD and dirty detection")
    func invalidTaiyakuCommitFallsBackToGit() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let repoDir = workspace.appending(path: "repo", directoryHint: .isDirectory)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        let head = try makeTempGitRepo(at: repoDir)
        try "dirty modification\n".write(
            to: repoDir.appending(path: "tracked.txt", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        for badValue in ["deadbeef", explicitHash.uppercased(), "not-a-hash"] {
            try runInjectScript(
                plistURL: plistURL,
                repoURL: repoDir,
                extraEnv: ["TAIYAKU_COMMIT": badValue]
            )
            let dict = try readPlist(at: plistURL)
            #expect(dict[AppBuildInfo.commitInfoKey] as? String == head)
            #expect(dict[AppBuildInfo.dirtyInfoKey] as? Bool == true)
        }
    }

    @Test("Incremental rebuild resets dirty flag back to false after cleaning repo")
    func dirtyToCleanIncrementalOverwrite() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let repoDir = workspace.appending(path: "repo", directoryHint: .isDirectory)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        let head = try makeTempGitRepo(at: repoDir)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        let trackedURL = repoDir.appending(path: "tracked.txt", directoryHint: .notDirectory)
        try "modified\n".write(to: trackedURL, atomically: true, encoding: .utf8)
        try runInjectScript(plistURL: plistURL, repoURL: repoDir)
        #expect((try readPlist(at: plistURL))[AppBuildInfo.dirtyInfoKey] as? Bool == true)

        try "initial\n".write(to: trackedURL, atomically: true, encoding: .utf8)
        try runInjectScript(plistURL: plistURL, repoURL: repoDir)
        let cleanedDict = try readPlist(at: plistURL)
        #expect(cleanedDict[AppBuildInfo.commitInfoKey] as? String == head)
        #expect(cleanedDict[AppBuildInfo.dirtyInfoKey] as? Bool == false)
    }

    @Test("Inherited GIT_DIR environment variables are ignored")
    func ignoresInheritedGitEnv() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let otherRepo = workspace.appending(path: "other-repo", directoryHint: .isDirectory)
        _ = try makeTempGitRepo(at: otherRepo)
        let nonGitDir = workspace.appending(path: "non-git", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nonGitDir, withIntermediateDirectories: true)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        try runInjectScript(
            plistURL: plistURL,
            repoURL: nonGitDir,
            extraEnv: [
                "GIT_DIR": otherRepo.appending(path: ".git", directoryHint: .isDirectory).path(),
                "GIT_WORK_TREE": otherRepo.path(),
            ]
        )

        let dict = try readPlist(at: plistURL)
        #expect(dict[AppBuildInfo.commitInfoKey] == nil)
        #expect(dict[AppBuildInfo.dirtyInfoKey] == nil)
    }

    @Test("Non-git subdirectory inside a parent git repo does not inherit parent HEAD")
    func nonGitSubdirectoryInsideParentRepoReportsUnknown() throws {
        let workspace = try makeTempWorkspace()
        defer { try? FileManager.default.removeItem(at: workspace) }

        let parentRepo = workspace.appending(path: "parent-repo", directoryHint: .isDirectory)
        _ = try makeTempGitRepo(at: parentRepo)
        let nestedDir = parentRepo.appending(path: "unpacked-archive", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        let plistURL = workspace.appending(path: "Info.plist", directoryHint: .notDirectory)
        try writePlist(["CFBundleShortVersionString": "0.1.0"], to: plistURL)

        try runInjectScript(plistURL: plistURL, repoURL: nestedDir)

        let dict = try readPlist(at: plistURL)
        #expect(dict[AppBuildInfo.commitInfoKey] == nil)
        #expect(dict[AppBuildInfo.dirtyInfoKey] == nil)
    }

    private func injectScriptURL() -> URL {
        let testFileURL = URL(fileURLWithPath: #filePath)
        let iosRoot = testFileURL
            .deletingLastPathComponent() // AppUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // TaiyakuKit
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // ios
        return iosRoot.appending(path: "scripts/inject-build-info.sh", directoryHint: .notDirectory)
    }

    private func makeTempWorkspace() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "taiyaku-inject-build-info-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeTempGitRepo(at repoDir: URL) throws -> String {
        try FileManager.default.createDirectory(at: repoDir, withIntermediateDirectories: true)
        try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "init", "-q"])
        try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "config", "user.name", "Taiyaku Test"])
        try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "config", "user.email", "test@taiyaku.invalid"])
        try "initial\n".write(
            to: repoDir.appending(path: "tracked.txt", directoryHint: .notDirectory),
            atomically: true,
            encoding: .utf8
        )
        try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "add", "tracked.txt"])
        try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "-c", "commit.gpgsign=false", "commit", "-q", "-m", "Initial commit"])
        return try runCommand("/usr/bin/git", arguments: ["-C", repoDir.path(), "rev-parse", "HEAD"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func writePlist(_ dict: [String: Any], to url: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try data.write(to: url)
    }

    private func readPlist(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url)
        let object = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        return try #require(object as? [String: Any])
    }

    private func runInjectScript(
        plistURL: URL,
        repoURL: URL,
        extraEnv: [String: String] = [:]
    ) throws {
        let scriptURL = injectScriptURL()
        try #require(
            FileManager.default.isExecutableFile(atPath: scriptURL.path()),
            "Expected executable script at \(scriptURL.path())"
        )
        _ = try runCommand(
            scriptURL.path(),
            arguments: ["--plist", plistURL.path(), "--repo", repoURL.path()],
            extraEnv: extraEnv
        )
    }

    @discardableResult
    private func runCommand(
        _ executablePath: String,
        arguments: [String],
        extraEnv: [String: String] = [:]
    ) throws -> String {
        let result = try launch(executablePath, arguments: arguments, extraEnv: extraEnv)
        try #require(
            result.status == 0,
            "\(executablePath) exited with \(result.status): \(result.errText)"
        )
        return result.outText
    }

    private func launch(
        _ executablePath: String,
        arguments: [String],
        extraEnv: [String: String] = [:]
    ) throws -> (status: Int32, outText: String, errText: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        var env = ProcessInfo.processInfo.environment
        for key in [
            "TAIYAKU_APP_STORE",
            "TAIYAKU_COMMIT",
            "TAIYAKU_TRY_LANE",
            "TAIYAKU_TRY_ACCENT",
            "TAIYAKU_TRY_READER_ACCENT",
            "TARGET_BUILD_DIR",
            "INFOPLIST_PATH",
            "GIT_DIR",
            "GIT_WORK_TREE",
            "GIT_INDEX_FILE",
            "GIT_COMMON_DIR",
        ] {
            env.removeValue(forKey: key)
        }
        for (key, value) in extraEnv {
            env[key] = value
        }
        process.environment = env

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr

        try process.run()
        let outData = stdout.fileHandleForReading.readDataToEndOfFile()
        let errData = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let outText = String(data: outData, encoding: .utf8) ?? ""
        let errText = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, outText, errText)
    }
}
#endif
