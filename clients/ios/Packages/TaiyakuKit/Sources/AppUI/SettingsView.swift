#if canImport(UIKit)
import CoreModels
import SwiftUI

/// User preferences for reader defaults, multi-edition download policy, cache management,
/// and application metadata.
@MainActor
public struct SettingsView: View {
    @Environment(AppEnvironment.self) private var environment

    @State private var cacheClearedBanner = false
    @State private var isRedeemingCode = false
    /// Whether the section of the trial and the unlock stands above About instead of first. Settled each time Settings
    /// appears, so that whoever pays, restores or redeems a code here reads the outcome where they are looking. A return
    /// from a page inside Settings counts as well, because the outcome has been read by then.
    @State private var isPassNearEnd: Bool?
    @State private var iconModel = AppIconPickerModel(controller: SystemAppIconController())

    private let buildInfo: AppBuildInfo
    private static let cacheLimitOptionsMB = [128, 256, 512, 1024]

    public init(buildInfo: AppBuildInfo = .main) {
        self.buildInfo = buildInfo
    }

    private var ownsUnlock: Bool { environment.readingLock.access == .unlocked }

    private var offlineBytes: Int64 {
        environment.downloadManager.completedDownloads.values.reduce(0) { total, record in
            if case let .completed(_, byteSize) = record.state {
                return total + byteSize
            }
            return total
        }
    }

    public var body: some View {
        @Bindable var env = environment
        let isNearEnd = isPassNearEnd ?? ownsUnlock

        Form {
            // First while there is something to begin or to buy, so that nobody has to look for it.
            if !isNearEnd {
                ReadingLockSettingsSection(isRedeemingCode: $isRedeemingCode)
            }

            Section {
                NavigationLink {
                    DirectionSettingsView()
                } label: {
                    LabeledContent(
                        "Reading Direction",
                        value: DirectionSettingsSnapshot.settingsSummary(environment: environment)
                    )
                }

                Picker("Page Layout", selection: $env.preferences.layoutMode) {
                    Text("Single Page").tag(PageLayoutMode.single)
                    Text("2-Page Spread").tag(PageLayoutMode.doubleSpread)
                    Text("Vertical Scroll").tag(PageLayoutMode.vertical)
                    Text("Compare Editions").tag(PageLayoutMode.compare)
                }

                Toggle("Regroup Spreads by Default", isOn: $env.preferences.regroupPagesDefault)

                Toggle("Instant Page Turns", isOn: $env.preferences.instantPageTurns)

                Toggle("Page Matching", isOn: $env.preferences.pageMatching)
            } header: {
                Text("Reader Defaults")
            } footer: {
                Text("Instant page turns disable slide animations when tapping to turn pages. Regrouping shifts 2-page spreads by one page so cover-less volumes pair spreads cleanly. Page matching draws the other edition's page at the size and place of the page you are reading, when you switch editions in Single Page or compare them.")
            }

            Section {
                Picker("Continue", selection: $env.preferences.continueStrip) {
                    Text("Off").tag(ContinueStripMode.off)
                    Text("Covers").tag(ContinueStripMode.covers)
                    Text("Progress").tag(ContinueStripMode.progress)
                }

                Toggle("Reading Progress", isOn: $env.preferences.readingProgress)

                if ArrangeLibrariesSnapshot.isOffered(in: environment) {
                    NavigationLink("Arrange Libraries") {
                        ArrangeLibrariesView()
                    }
                }
            } header: {
                Text("Library")
            } footer: {
                Text("Continue lists what you are reading, as covers alone or with your place. Reading Progress shows how far you have read, read counts and finished checkmarks in library grids and series pages.")
            }

            Section("Appearance") {
                NavigationLink {
                    AppIconPickerView(model: iconModel)
                } label: {
                    LabeledContent {
                        Text(iconModel.selectedIcon.displayName)
                            .multilineTextAlignment(.trailing)
                            .lineLimit(2)
                    } label: {
                        HStack(spacing: 12) {
                            AppIconPreviewThumbnail(option: iconModel.selectedIcon, size: 30)
                            Text("App Icon")
                                .layoutPriority(1)
                        }
                    }
                }
            }

            Section {
                Picker("Theme", selection: $env.preferences.bookPreferences.theme) {
                    ForEach(BookTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }

                Picker("Font", selection: $env.preferences.bookPreferences.fontFamily) {
                    ForEach(BookFontFamily.allCases) { font in
                        Text(font.displayName).tag(font)
                    }
                }

                Stepper(
                    value: $env.preferences.bookPreferences.fontSize,
                    in: BookReaderPreferences.fontSizeRange,
                    step: 1
                ) {
                    HStack {
                        Text("Font Size")
                        Spacer()
                        Text("\(Int(env.preferences.bookPreferences.fontSize.rounded())) pt")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }

                Picker("Layout Mode", selection: $env.preferences.bookPreferences.layoutMode) {
                    ForEach(BookLayoutMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Picker("Page Transition", selection: $env.preferences.bookPreferences.pageTransition) {
                    ForEach(BookPageTransition.allCases) { transition in
                        Text(transition.displayName).tag(transition)
                    }
                }
                .disabled(env.preferences.bookPreferences.layoutMode == .scroll)
            } header: {
                Text("Ebook Reader Defaults")
            } footer: {
                Text("Applied when opening EPUB books. Theme, typography, and layout can also be adjusted live inside the reader via Aa.")
            }

            Section {
                Picker("Multi-Edition Downloads", selection: $env.preferences.multiEditionDownloadPolicy) {
                    Text("Always Prompt").tag(MultiEditionDownloadPolicy.prompt)
                    Text("Default Edition Only").tag(MultiEditionDownloadPolicy.defaultOnly)
                    Text("All Editions").tag(MultiEditionDownloadPolicy.allEditions)
                }
            } header: {
                Text("Downloads")
            } footer: {
                Text(policyDescription(for: environment.preferences.multiEditionDownloadPolicy))
            }

            Section {
                HStack {
                    Text("Offline Downloads")
                    Spacer()
                    Text(TaiyakuFormatters.byteCount(offlineBytes))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }

                Picker("Image Cache Limit", selection: $env.preferences.imageCacheLimitMB) {
                    ForEach(Self.cacheLimitOptionsMB, id: \.self) { mb in
                        Text(mb >= 1024 ? "\(mb / 1024) GB" : "\(mb) MB").tag(mb)
                    }
                }

                Button(role: .destructive) {
                    environment.clearImageCache()
                    withAnimation(.easeInOut(duration: 0.2)) {
                        cacheClearedBanner = true
                    }
                    Task {
                        try? await Task.sleep(for: .seconds(2.5))
                        withAnimation(.easeInOut(duration: 0.2)) {
                            cacheClearedBanner = false
                        }
                    }
                } label: {
                    HStack {
                        Label("Clear Cache", systemImage: "trash")
                        Spacer()
                        if cacheClearedBanner {
                            Text("Cleared")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                    }
                }
            } header: {
                Text("Storage & Cache")
            } footer: {
                Text("Clearing the cache removes cached cover thumbnails, streamed EPUBs, and HTTP responses. Downloaded volumes are untouched.")
            }

            if isNearEnd {
                ReadingLockSettingsSection(isRedeemingCode: $isRedeemingCode)
            }

            Section("About") {
                if let tryLane = buildInfo.tryLane {
                    LabeledContent("Try build", value: tryLane)
                }

                LabeledContent("Version", value: buildInfo.versionDisplay)
                    .monospacedDigit()

                if let commitURL = buildInfo.commitURL {
                    Link(destination: commitURL) {
                        LabeledContent {
                            HStack(spacing: 4) {
                                Text(buildInfo.commitDisplay)
                                    .foregroundStyle(.secondary)
                                    .monospaced()
                                    .multilineTextAlignment(.trailing)
                                Image(systemName: "arrow.up.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                                    .accessibilityHidden(true)
                            }
                        } label: {
                            Text("Commit")
                                .foregroundStyle(.primary)
                                .layoutPriority(1)
                        }
                    }
                    .accessibilityLabel("Commit, \(buildInfo.commitAccessibilityLabel)")
                } else {
                    LabeledContent("Commit", value: buildInfo.commitDisplay)
                }

                aboutLink("Source", to: buildInfo.repositoryURL, showing: buildInfo.repositoryDisplayHostPath)
                aboutLink("Support", to: AppBuildInfo.supportURL, showing: AppBuildInfo.supportDisplayHostPath)
                aboutLink(
                    "Privacy Policy",
                    to: AppBuildInfo.privacyPolicyURL,
                    showing: AppBuildInfo.privacyPolicyDisplayHostPath
                )

                LabeledContent("Sources Connected", value: "\(environment.sources.count)")
                    .monospacedDigit()

                NavigationLink {
                    LicencesView()
                } label: {
                    LabeledContent("Licences", value: LicensedWork.summaryLabel)
                }
            }
        }
        .servesReadingLockSection(isRedeemingCode: $isRedeemingCode, environment: environment)
        .navigationTitle("Settings")
        .onAppear {
            isPassNearEnd = ownsUnlock
            iconModel.refresh()
        }
    }

    private func aboutLink(_ title: String, to destination: URL, showing hostPath: String) -> some View {
        Link(destination: destination) {
            LabeledContent {
                HStack(spacing: 4) {
                    Text(hostPath)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                    Image(systemName: "arrow.up.right")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            } label: {
                Text(title)
                    .foregroundStyle(.primary)
                    .layoutPriority(1)
            }
        }
        .accessibilityLabel("\(title), \(hostPath)")
    }

    private func policyDescription(for policy: MultiEditionDownloadPolicy) -> String {
        switch policy {
        case .prompt:
            return "When a work has multiple editions (e.g. Japanese & English), ask which edition(s) to download."
        case .defaultOnly:
            return "Download only the default or currently active edition without prompting."
        case .allEditions:
            return "Automatically queue every edition of a work for offline edition switching."
        }
    }
}
#endif
