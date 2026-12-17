import CoreModels
import Foundation
import Storage

/// Shared display labels and visibility rules for reading-direction controls across
/// Settings, Series Detail, and the comic reader.
public enum DirectionPresentation: Sendable {
    public static func shortLabel(_ direction: ReadingDirection) -> String {
        switch direction {
        case .rtl:
            return "RTL"
        case .ltr:
            return "LTR"
        }
    }

    public static func fullLabel(_ direction: ReadingDirection) -> String {
        switch direction {
        case .rtl:
            return "Right-to-left"
        case .ltr:
            return "Left-to-right"
        }
    }

    public static func useGlobalLabel(inherited: ReadingDirection) -> String {
        "Use global (\(shortLabel(inherited)))"
    }

    public static func automaticLabel(inherited: ReadingDirection) -> String {
        "Automatic (\(shortLabel(inherited)))"
    }

    public static func scopeLabel(for context: DirectionContext) -> String {
        guard let target = context.target, target.isItemTarget else {
            return "This session only"
        }
        switch target {
        case .series, .localSeries:
            return "Whole series"
        case .work, .localTitle:
            return "This title"
        case .global, .library, .localSource:
            return "This session only"
        }
    }

    /// Returns `true` only when the series has a persistent target and contains comic content.
    /// EPUB-only series and books hide the manga reading-direction control.
    public static func shouldShowSeriesDirectionControl(
        volumes: [Volume],
        catalogMediaKinds: Set<MediaKind>?,
        directionContext: DirectionContext
    ) -> Bool {
        guard let target = directionContext.target, target.isItemTarget else {
            return false
        }
        if !volumes.isEmpty {
            return LibraryMediaClassifier.mediaKinds(for: volumes).contains(.comic)
        }
        if let catalogMediaKinds, !catalogMediaKinds.isEmpty {
            return catalogMediaKinds.contains(.comic)
        }
        return false
    }

    /// Resolves media kinds for a single series without scanning the full catalog.
    public static func singleSeriesMediaKinds(
        seriesID: String,
        loadedVolumes: [Volume],
        taiyakuLibraryID: String?,
        catalogStore: CatalogStore
    ) -> Set<MediaKind> {
        if !loadedVolumes.isEmpty {
            return LibraryMediaClassifier.mediaKinds(for: loadedVolumes)
        }
        guard taiyakuLibraryID != nil,
              let unscoped = try? catalogStore.fetchVolumes(seriesID: seriesID, includeEPUB: true),
              !unscoped.isEmpty
        else {
            return []
        }
        return LibraryMediaClassifier.mediaKinds(for: unscoped)
    }
}

/// Pure-Swift snapshot backing `DirectionSettingsView` so account, library, local-source,
/// and local-only states are verifiable on macOS without UIKit.
public struct DirectionSettingsSnapshot: Sendable, Equatable {
    public struct LibraryChoiceItem: Identifiable, Sendable, Equatable {
        public let library: TaiyakuLibrary
        public let override: ReadingDirection?
        public let inherited: ReadingDirection

        public var id: String { library.id }

        public var useGlobalLabel: String {
            DirectionPresentation.useGlobalLabel(inherited: inherited)
        }
    }

    public struct TaiyakuAccountSection: Identifiable, Sendable, Equatable {
        public let source: Source
        public let globalDefault: ReadingDirection
        public let libraries: [LibraryChoiceItem]
        public let isLocalOnly: Bool

        public var id: String { source.id }
    }

    public struct LocalSourceChoiceItem: Identifiable, Sendable, Equatable {
        public let source: Source
        public let override: ReadingDirection?
        public let inherited: ReadingDirection

        public var id: String { source.id }

        public var useGlobalLabel: String {
            DirectionPresentation.useGlobalLabel(inherited: inherited)
        }
    }

    public let taiyakuAccounts: [TaiyakuAccountSection]
    public let deviceDefault: ReadingDirection
    public let localSources: [LocalSourceChoiceItem]

    @MainActor
    public static func build(environment: AppEnvironment) -> DirectionSettingsSnapshot {
        let coordinator = environment.directionCoordinator
        let deviceDefault = environment.preferences.readingDirection

        let taiyakuSources = environment.sources.filter { $0.kind == .taiyaku }
        let accountSections: [TaiyakuAccountSection] = taiyakuSources.map { source in
            let globalDefault = coordinator.choice(for: DirectionContext(), source: source).effective
            let isLocalOnly = coordinator.isLocalOnly(source)
            let libraries = environment.taiyakuLibraries(for: source.id)
                .sorted { lhs, rhs in
                    if lhs.sortOrder != rhs.sortOrder {
                        return lhs.sortOrder < rhs.sortOrder
                    }
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                .map { library in
                    let resolved = coordinator.choice(
                        for: DirectionContext(target: .library(library.remoteID)),
                        source: source
                    )
                    return LibraryChoiceItem(
                        library: library,
                        override: resolved.override,
                        inherited: globalDefault
                    )
                }
            return TaiyakuAccountSection(
                source: source,
                globalDefault: globalDefault,
                libraries: libraries,
                isLocalOnly: isLocalOnly
            )
        }

        let localSources: [LocalSourceChoiceItem] = environment.sources
            .filter { $0.kind == .opds || $0.kind == .local }
            .map { source in
                let resolved = coordinator.choice(
                    for: DirectionContext(target: .localSource),
                    source: source
                )
                return LocalSourceChoiceItem(
                    source: source,
                    override: resolved.override,
                    inherited: deviceDefault
                )
            }

        return DirectionSettingsSnapshot(
            taiyakuAccounts: accountSections,
            deviceDefault: deviceDefault,
            localSources: localSources
        )
    }

    @MainActor
    public static func settingsSummary(environment: AppEnvironment) -> String {
        let snapshot = build(environment: environment)
        let allGlobals = Set(
            [snapshot.deviceDefault] + snapshot.taiyakuAccounts.map(\.globalDefault)
        )
        let hasOverrides = snapshot.taiyakuAccounts.contains { section in
            section.libraries.contains { $0.override != nil }
        } || snapshot.localSources.contains { $0.override != nil }

        if allGlobals.count == 1, !hasOverrides, let single = allGlobals.first {
            return DirectionPresentation.fullLabel(single)
        }
        return "Custom"
    }
}

#if canImport(UIKit)
import SwiftUI

/// Configures reading-direction defaults per Taiyaku account and library, plus on-device
/// defaults for OPDS sources and local imports.
@MainActor
public struct DirectionSettingsView: View {
    @Environment(AppEnvironment.self) private var environment

    public init() {}

    public var body: some View {
        @Bindable var env = environment
        let snapshot = DirectionSettingsSnapshot.build(environment: environment)

        Form {
            ForEach(snapshot.taiyakuAccounts) { account in
                Section {
                    Picker(
                        "Global Default",
                        selection: Binding(
                            get: { account.globalDefault },
                            set: { newDirection in
                                updateDirection(newDirection, for: .global, source: account.source)
                            }
                        )
                    ) {
                        Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection.rtl)
                        Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection.ltr)
                    }

                    ForEach(account.libraries) { item in
                        Picker(
                            item.library.name,
                            selection: Binding(
                                get: { item.override },
                                set: { newOverride in
                                    updateDirection(
                                        newOverride,
                                        for: .library(item.library.remoteID),
                                        source: account.source
                                    )
                                }
                            )
                        ) {
                            Text(item.useGlobalLabel).tag(ReadingDirection?.none)
                            Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection?.some(.rtl))
                            Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection?.some(.ltr))
                        }
                    }
                } header: {
                    HStack {
                        Text(account.source.name)
                        if account.isLocalOnly {
                            Spacer()
                            Text("Local only")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    if account.isLocalOnly {
                        Text("This server does not support reading direction sync. Choices stay on this device and are rechecked when you refresh sources.")
                    } else {
                        Text("Synced with your Taiyaku account. Libraries set to Use global follow the account default; conflicting libraries fall back to it.")
                    }
                }
            }

            Section {
                Picker("Device Default", selection: $env.preferences.readingDirection) {
                    Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection.rtl)
                    Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection.ltr)
                }

                ForEach(snapshot.localSources) { item in
                    Picker(
                        item.source.name,
                        selection: Binding(
                            get: { item.override },
                            set: { newOverride in
                                updateDirection(
                                    newOverride,
                                    for: .localSource,
                                    source: item.source
                                )
                            }
                        )
                    ) {
                        Text(item.useGlobalLabel).tag(ReadingDirection?.none)
                        Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection?.some(.rtl))
                        Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection?.some(.ltr))
                    }
                }
            } header: {
                Text("On This Device")
            } footer: {
                Text("Applies to OPDS sources and local imports on this device and never syncs over the network.")
            }
        }
        .navigationTitle("Reading Direction")
    }

    private func updateDirection(
        _ direction: ReadingDirection?,
        for target: DirectionTarget,
        source: Source
    ) {
        do {
            try environment.directionCoordinator.set(direction, for: target, source: source)
        } catch {
            environment.lastErrorMessage = error.localizedDescription
        }
    }
}
#endif
