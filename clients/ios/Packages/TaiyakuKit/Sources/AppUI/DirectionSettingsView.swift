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

    public static func useSourceLabel(inherited: ReadingDirection) -> String {
        "Use source (\(shortLabel(inherited)))"
    }

    public static func localSourceSummary(_ item: DirectionSettingsSnapshot.LocalSourceChoiceItem) -> String {
        let overrideCount = item.libraries.filter { $0.override != nil }.count
        if overrideCount == 1 {
            return "1 library override"
        }
        if overrideCount > 1 {
            return "\(overrideCount) library overrides"
        }
        return fullLabel(item.effectiveDirection)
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
        case .global, .library, .localSource, .localLibrary:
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
        scope: LibraryScope,
        catalogStore: CatalogStore
    ) -> Set<MediaKind> {
        if !loadedVolumes.isEmpty {
            return LibraryMediaClassifier.mediaKinds(for: loadedVolumes)
        }
        // In any other scope the loaded volumes are all that the store has.
        guard scope.hasOwnTiles,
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

    public struct OPDSLibraryChoiceItem: Identifiable, Sendable, Equatable {
        public let library: OPDSLibrary
        public let override: ReadingDirection?
        public let inherited: ReadingDirection

        public var id: String { library.id }

        public var useSourceLabel: String {
            DirectionPresentation.useSourceLabel(inherited: inherited)
        }
    }

    public struct LocalSourceChoiceItem: Identifiable, Sendable, Equatable {
        public let source: Source
        public let override: ReadingDirection?
        public let inherited: ReadingDirection
        public let libraries: [OPDSLibraryChoiceItem]

        public var id: String { source.id }

        public var useGlobalLabel: String {
            DirectionPresentation.useGlobalLabel(inherited: inherited)
        }

        public var effectiveDirection: ReadingDirection {
            override ?? inherited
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
                let sourceEffective = resolved.effective
                let rawOPDSLibraries = source.kind == .opds ? environment.opdsLibraries(for: source.id) : []
                // Single-library OPDS sources stay flat unless a saved library override must remain visible and clearable.
                let libraries: [OPDSLibraryChoiceItem]
                if rawOPDSLibraries.count >= 2 || rawOPDSLibraries.contains(where: { library in
                    coordinator.choice(
                        for: DirectionContext(target: .localLibrary(library.remoteKey)),
                        source: source
                    ).override != nil
                }) {
                    libraries = rawOPDSLibraries
                        .sorted { lhs, rhs in
                            if lhs.sortOrder != rhs.sortOrder {
                                return lhs.sortOrder < rhs.sortOrder
                            }
                            let byName = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                            if byName != .orderedSame {
                                return byName == .orderedAscending
                            }
                            return lhs.remoteKey < rhs.remoteKey
                        }
                        .map { library in
                            let libraryResolved = coordinator.choice(
                                for: DirectionContext(target: .localLibrary(library.remoteKey)),
                                source: source
                            )
                            return OPDSLibraryChoiceItem(
                                library: library,
                                override: libraryResolved.override,
                                inherited: sourceEffective
                            )
                        }
                } else {
                    libraries = []
                }
                return LocalSourceChoiceItem(
                    source: source,
                    override: resolved.override,
                    inherited: deviceDefault,
                    libraries: libraries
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
        } || snapshot.localSources.contains { source in
            source.override != nil || source.libraries.contains { $0.override != nil }
        }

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
                                updateDirection(newDirection, for: .global, source: account.source, in: environment)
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
                                        source: account.source,
                                        in: environment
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
                    if !item.libraries.isEmpty {
                        NavigationLink {
                            OPDSDirectionSettingsDetailView(sourceID: item.source.id)
                        } label: {
                            LabeledContent(
                                item.source.name,
                                value: DirectionPresentation.localSourceSummary(item)
                            )
                        }
                    } else {
                        Picker(
                            item.source.name,
                            selection: Binding(
                                get: { item.override },
                                set: { newOverride in
                                    updateDirection(
                                        newOverride,
                                        for: .localSource,
                                        source: item.source,
                                        in: environment
                                    )
                                }
                            )
                        ) {
                            Text(item.useGlobalLabel).tag(ReadingDirection?.none)
                            Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection?.some(.rtl))
                            Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection?.some(.ltr))
                        }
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
}

@MainActor
private struct OPDSDirectionSettingsDetailView: View {
    @Environment(AppEnvironment.self) private var environment
    let sourceID: String

    var body: some View {
        let snapshot = DirectionSettingsSnapshot.build(environment: environment)
        if let item = snapshot.localSources.first(where: { $0.source.id == sourceID }) {
            Form {
                Section {
                    Picker(
                        "Source Default",
                        selection: Binding(
                            get: { item.override },
                            set: { newOverride in
                                updateDirection(
                                    newOverride,
                                    for: .localSource,
                                    source: item.source,
                                    in: environment
                                )
                            }
                        )
                    ) {
                        Text(item.useGlobalLabel).tag(ReadingDirection?.none)
                        Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection?.some(.rtl))
                        Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection?.some(.ltr))
                    }
                } footer: {
                    Text("Used for libraries set to Use source, and when a series belongs to libraries with conflicting directions.")
                }

                if !item.libraries.isEmpty {
                    Section {
                        ForEach(item.libraries) { libraryItem in
                            Picker(
                                libraryItem.library.name,
                                selection: Binding(
                                    get: { libraryItem.override },
                                    set: { newOverride in
                                        updateDirection(
                                            newOverride,
                                            for: .localLibrary(libraryItem.library.remoteKey),
                                            source: item.source,
                                            in: environment
                                        )
                                    }
                                )
                            ) {
                                Text(libraryItem.useSourceLabel).tag(ReadingDirection?.none)
                                Text(DirectionPresentation.fullLabel(.rtl)).tag(ReadingDirection?.some(.rtl))
                                Text(DirectionPresentation.fullLabel(.ltr)).tag(ReadingDirection?.some(.ltr))
                            }
                        }
                    } header: {
                        Text("Libraries")
                    } footer: {
                        Text("Choices stay on this device and never sync over the network.")
                    }
                }
            }
            .navigationTitle(item.source.name)
        }
    }
}

@MainActor
private func updateDirection(
    _ direction: ReadingDirection?,
    for target: DirectionTarget,
    source: Source,
    in environment: AppEnvironment
) {
    do {
        try environment.directionCoordinator.set(direction, for: target, source: source)
    } catch {
        environment.lastErrorMessage = error.localizedDescription
    }
}
#endif
