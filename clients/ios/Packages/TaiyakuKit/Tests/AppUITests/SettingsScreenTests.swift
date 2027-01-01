#if canImport(UIKit)
import CoreModels
import Foundation
import Storage
import SwiftUI
import Testing
import TestSupport
import UIKit
@testable import AppUI

/// Settings and the pages that it opens: reading directions, app icons and licences.
///
/// Its menus and its stepper cannot be worked here, so the tests read what they show and choose nothing in them.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SettingsScreenTests {
    @Test("Settings show the choices that are in force and the build")
    func choicesInForce() async throws {
        let device = try SettingsDevice()
        // None of them is the default.
        device.environment.preferences = ReaderPreferences(
            readingDirection: .ltr, layoutMode: .vertical, regroupPagesDefault: true, imageCacheLimitMB: 1024,
            instantPageTurns: true, pageMatching: false,
            bookPreferences: BookReaderPreferences(
                theme: .sepia, fontFamily: .palatino, fontSize: 22, pageTransition: .fade, layoutMode: .scroll
            ),
            continueStrip: .covers, readingProgress: false
        )
        let build = AppBuildInfo(
            shortVersion: "2.4.0", buildNumber: "99", commit: "0123456789abcdef0123456789abcdef01234567", isDirty: true,
            tryLane: "blue"
        )
        let screen = device.settings(build)
        defer { screen.close() }
        await screen.expectToShow("Version")

        let labels = screen.labels()
        for row in [
            "Reading Direction, Left-to-right", "Page Layout, Vertical Scroll", "Continue, Covers", "Theme, Sepia",
            "Font, Palatino", "Font Size, 22 pt", "Layout Mode, Scroll", "Page Transition, Fade",
            "Image Cache Limit, 1 GB", "Try build, blue", "Version, 2.4.0 (99)",
            "Commit, Build 0123456, with uncommitted changes", "Sources Connected, 1",
        ] {
            #expect(labels.contains(row), "\(row)")
        }
        for (toggle, value) in [
            ("Regroup Spreads by Default", "1"), ("Instant Page Turns", "1"), ("Page Matching", "0"),
            ("Reading Progress", "0"),
        ] {
            #expect(screen.element(toggle)?.accessibilityValue == value, "\(toggle)")
        }
        // Pages that scroll have no transition.
        #expect(screen.element("Page Transition")?.accessibilityTraits.contains(.notEnabled) == true)
    }

    @Test("Settings say what each choice for downloads of several editions does", arguments: [
        (MultiEditionDownloadPolicy.prompt, "Always Prompt",
         "When a work has multiple editions (e.g. Japanese & English), ask which edition(s) to download."),
        (.defaultOnly, "Default Edition Only",
         "Download only the default or currently active edition without prompting."),
        (.allEditions, "All Editions",
         "Automatically queue every edition of a work for offline edition switching."),
    ])
    func downloadPolicy(policy: MultiEditionDownloadPolicy, choice: String, explanation: String) async throws {
        let device = try SettingsDevice()
        device.environment.preferences.multiEditionDownloadPolicy = policy
        let screen = device.settings()
        defer { screen.close() }
        await screen.expectToShow("Multi-Edition Downloads")
        #expect(screen.labels().contains("Multi-Edition Downloads, \(choice)"))
        #expect(screen.labels().contains(explanation))
    }

    @Test("Clear Cache empties the cache, says so, and leaves what was downloaded")
    func clearCache() async throws {
        let device = try SettingsDevice()
        try device.fillCaches()
        let screen = device.settings()
        defer { screen.close() }
        await screen.expectToShow("Clear Cache")
        #expect(!screen.labels().contains { $0.contains("Cleared") })
        #expect(device.kept == ["cover in memory", "cover on disk", "streamed EPUB", "streamed picture", "downloaded picture"])

        try await screen.press("Clear Cache")
        await screen.expectToShow("Clear Cache, Cleared")
        #expect(device.kept == ["downloaded picture"])
    }

    @Test("Direction settings show the choice of each source and library, and which server keeps none")
    func directions() async throws {
        let library = try await OPDSLibrary()
        let environment = library.environment
        let (komga, coordinator) = (library.source, environment.directionCoordinator)

        // Attic keeps the choices of its readers. Cellar has no address for them.
        let (attic, atticServer) = try await Self.addTaiyaku("Attic", libraries: ["Atlases", "Ballads"], to: environment)
        let kept = DirectionSnapshot(userID: 7, entries: [
            DirectionEntry(target: .global, direction: .ltr, revision: 1),
            DirectionEntry(target: .library(1), direction: .rtl, revision: 1),
        ])
        atticServer["/api/me"] = .feed(#"{"user_id":7}"#)
        atticServer["/api/me/reading-direction"] = .feed(String(decoding: try JSONEncoder().encode(kept), as: UTF8.self))
        let (cellar, _) = try await Self.addTaiyaku("Cellar", libraries: ["Diaries", "Essays"], to: environment)
        for source in [attic, cellar] { await coordinator.sync(source: source) }
        try coordinator.set(.ltr, for: .library(1), source: cellar)

        let (stump, files) = (
            Source(id: "stump", kind: .opds, name: "Stump", baseURL: library.server.url("/stump")),
            Source(id: "files", kind: .local, name: "Files")
        )
        try environment.catalogStore.upsertSources([stump, files])
        try await environment.catalogStore.addCrawled(
            series: [], volumes: [], sourceID: komga.id, isComplete: true,
            libraries: [("c", "Comics"), ("m", "Manga")].map {
                CoreModels.OPDSLibrary(sourceID: komga.id, remoteKey: $0, name: $1, sortOrder: 0)
            }
        )
        environment.reloadFromStore()
        try coordinator.set(.ltr, for: .localSource, source: stump)
        try coordinator.set(.ltr, for: .localLibrary("c"), source: komga)

        let screen = HostedScreen(
            NavigationStack { DirectionSettingsView() }.environment(environment), size: HostedScreen.tallSize
        )
        defer { screen.close() }
        await screen.expectToShow("Files")
        let labels = screen.labels()
        // That of Attic, then that of Cellar.
        #expect(labels.filter { $0.hasPrefix("Global Default") } == [
            "Global Default, Left-to-right", "Global Default, Right-to-left",
        ])
        for row in [
            "Atlases, Right-to-left", "Ballads, Use global (LTR)", "Diaries, Left-to-right", "Essays, Use global (RTL)",
            "Device Default, Right-to-left", "Stump, Left-to-right", "Files, Use global (RTL)", "Komga, 1 library override",
        ] {
            #expect(labels.contains(row), "\(row)")
        }
        // What tells of a server stands after its name and before the next one.
        let synced = "Synced with your Taiyaku account."
        let unsupported = "This server does not support reading direction sync."
        #expect(labels.compactMap { label in
            ["Attic", "Cellar", "Local only", synced, unsupported].first { label.hasPrefix($0) }
        } == ["Attic", synced, "Cellar", "Local only", unsupported])

        try await screen.press("Komga")
        await screen.expectGone("Device Default", beside: "Source Default")
        let page = screen.labels()
        for row in ["Source Default, Use global (RTL)", "Comics, Left-to-right", "Manga, Use source (RTL)"] {
            #expect(page.contains(row), "\(row)")
        }
    }

    @Test("An app icon that is tapped is asked for and marked, and one that cannot be had is told of and not marked")
    func appIcons() async throws {
        let icons = Icons()
        let screen = HostedScreen(
            NavigationStack { AppIconPickerView(model: AppIconPickerModel(controller: icons)) }, size: HostedScreen.tallSize
        )
        defer { screen.close() }
        await screen.expectToShow("Stamped Shubun (Auto)")
        #expect(Self.marked(on: screen) == ["Stamped Shubun (Auto)"])

        try await screen.press("Bookplate (Dark)")
        try await eventually("The icon is not asked for") { !icons.asked.isEmpty }
        #expect(icons.asked == ["AppIconBookplateDark"])
        try await eventually("The mark stays where it was") { Self.marked(on: screen) != ["Stamped Shubun (Auto)"] }
        #expect(Self.marked(on: screen) == ["Bookplate (Dark)"])

        icons.refuses = true
        try await screen.press("Carved Hakubun (Light)")
        try await eventually("Nothing is said") { screen.alert != nil }
        #expect(icons.asked == ["AppIconBookplateDark", "AppIconHakubunLight"])
        #expect(screen.alert?.title == "Unable to Change App Icon")
        #expect(screen.alert?.message == "The icon is out of reach.")
        try await screen.answer("OK")
        await screen.expectToShow("Carved Hakubun (Light)")
        #expect(Self.marked(on: screen) == ["Bookplate (Dark)"])
    }

    @Test("A licence page shows its text and its notices, and says which of them could not be loaded",
          arguments: [["LICENSE", "notices"], ["LICENSE"], ["notices"], []])
    func licence(files: [String]) async throws {
        let screen = try Self.licencePage(notices: "Moss-notices", files: files)
        defer { screen.close() }
        await screen.expectToShow("SPDX: MIT")
        #expect(screen.labels() == [
            "Moss draws the covers.", "SPDX: MIT",
            files.contains("LICENSE") ? "The words of LICENSE" : "The licence text could not be loaded.",
            files.contains("notices") ? "The words of notices" : "The notices of code by others could not be loaded.",
        ])
    }

    @Test("The licence page of a work without code by others does not speak of notices")
    func licenceWithoutNotices() async throws {
        let screen = try Self.licencePage(notices: nil, files: ["LICENSE"])
        defer { screen.close() }
        await screen.expectToShow("SPDX: MIT")
        #expect(screen.labels() == ["Moss draws the covers.", "SPDX: MIT", "The words of LICENSE"])
    }

    private static func addTaiyaku(
        _ name: String, libraries: [String], to environment: AppEnvironment
    ) async throws -> (source: Source, server: CatalogServer) {
        let server = CatalogServer()
        let source = try await environment.saveSource(
            kind: .taiyaku, name: name, baseURL: server.url(""), sourceCredentials: nil
        )
        try environment.catalogStore.upsertTaiyakuLibraries(
            sourceID: source.id,
            libraries: libraries.enumerated().map { index, name in
                TaiyakuLibrary(
                    id: "\(source.id):library:\(index + 1)", sourceID: source.id, remoteID: index + 1, name: name
                )
            },
            seriesMemberships: [], volumeMemberships: []
        )
        return (source, server)
    }

    /// The icons that are marked as the one in use.
    private static func marked(on screen: HostedScreen) -> [String] {
        AppIconOption.allCases.map(\.displayName).filter {
            screen.element($0)?.accessibilityTraits.contains(.selected) == true
        }
    }

    private static func licencePage(notices: String?, files: [String]) throws -> HostedScreen {
        let directory = TemporaryDirectory()
        // The page reads the files when it is made.
        defer { withExtendedLifetime(directory) {} }
        let licences = directory.url.appendingPathComponent("Licences", isDirectory: true)
        try FileManager.default.createDirectory(at: licences, withIntermediateDirectories: true)
        for file in files {
            try Data("The words of \(file)".utf8).write(to: licences.appendingPathComponent("Moss-\(file).txt"))
        }
        let work = LicensedWork(
            id: "moss", name: "Moss", spdxID: "MIT", terms: "Moss draws the covers.", resourceName: "Moss-LICENSE",
            noticesResourceName: notices
        )
        let page = LicenceDetailView(work: work, bundle: Bundle(url: directory.url))
        return HostedScreen(NavigationStack { page })
    }
}

/// An app with one source, whose caches are its own. The app's usual cover cache is shared by the whole test process, and
/// a changed limit or Clear Cache would reach the other suites through it.
@MainActor
private final class SettingsDevice {
    let environment: AppEnvironment
    private let covers: CoverImageCache
    private let directory = TemporaryDirectory()
    private let defaults = EphemeralUserDefaults()
    private let cover = URL(string: "https://attic.local/cover.png?v=1")!
    private var streamedEPUB: URL { environment.epubCacheDirectory.appendingPathComponent("source/moon.epub") }

    init() throws {
        let root = directory.url
        func place(_ name: String) -> URL { root.appendingPathComponent(name, isDirectory: true) }
        let database = try DatabaseManager.inMemory()
        covers = CoverImageCache(diskDirectory: place("Covers"))
        environment = AppEnvironment(
            database: database,
            downloadManager: .idle(database: database, in: root),
            coverCache: covers, localStorageDirectory: place("LocalLibrary"), epubCacheDirectory: place("EPUBCache"),
            userDefaults: defaults.defaults, urlSession: CatalogServer.session()
        )
        try environment.catalogStore.upsertSources([
            Source(id: "attic", kind: .taiyaku, name: "Attic", baseURL: URL(string: "https://attic.local")),
        ])
        environment.reloadFromStore()
    }

    /// Higher than `tallSize`, so that each row of Settings is made.
    func settings(_ build: AppBuildInfo = .main) -> HostedScreen {
        HostedScreen(
            NavigationStack { SettingsView(buildInfo: build) }.environment(environment),
            size: CGSize(width: 402, height: 3600)
        )
    }

    func fillCaches() throws {
        let picture = PagesOfPictures.page
        covers.store(try #require(UIImage(data: picture)), forKey: "cover", sourceID: "attic")
        covers.diskCache.store(picture, for: cover, authHeader: nil, sourceID: "attic")
        try FileManager.default.createDirectory(
            at: streamedEPUB.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try picture.write(to: streamedEPUB)
        for name in ["streamed", "downloaded"] {
            try environment.bookCacheStore.saveImage(
                picture, mimeType: "image/png", volumeID: name, sourceID: "attic", editionKey: "ja", imageIndex: 0,
                imageVersion: nil, pinned: name == "downloaded"
            )
        }
    }

    /// Which of the things of `fillCaches` are still there.
    var kept: [String] {
        func hasPicture(_ volume: String) -> Bool {
            environment.bookCacheStore.loadImage(
                volumeID: volume, editionKey: "ja", imageIndex: 0, expectedImageVersion: nil
            ) != nil
        }
        return [
            ("cover in memory", covers.image(forKey: "cover") != nil),
            ("cover on disk", covers.diskCache.lookup(url: cover, authHeader: nil, sourceID: "attic") != nil),
            ("streamed EPUB", FileManager.default.fileExists(atPath: streamedEPUB.path)),
            ("streamed picture", hasPicture("streamed")),
            ("downloaded picture", hasPicture("downloaded")),
        ].filter(\.1).map(\.0)
    }
}

/// Stands for the system, which changes the icon of a real app alone.
@MainActor
private final class Icons: AppIconControlling {
    private struct Refusal: LocalizedError {
        var errorDescription: String? { "The icon is out of reach." }
    }

    let supportsAlternateIcons = true
    private(set) var currentAlternateIconName: String?
    private(set) var asked: [String?] = []
    var refuses = false

    func setAlternateIconName(_ iconName: String?) async throws {
        asked.append(iconName)
        if refuses { throw Refusal() }
        currentAlternateIconName = iconName
    }
}
#endif
