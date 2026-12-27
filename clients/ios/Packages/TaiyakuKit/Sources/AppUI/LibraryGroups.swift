import CoreModels
import Foundation
import Observation
import os
import Storage
import TaiyakuAPI

#if canImport(UIKit)
import SwiftUI
import TaiyakuDesign
#endif

extension LibraryScope {
    /// Whether the scope is a library or a group, which stores a tile of its own for each series. Its
    /// cover must win over the one its volumes share with other libraries.
    var hasOwnTiles: Bool {
        switch self {
        case .taiyakuLibrary, .taiyakuGroup: true
        case .all, .opdsLibrary, .source: false
        }
    }

    /// What the search picker calls searching this scope alone.
    var narrowedSearchTitle: String {
        switch self {
        case .taiyakuGroup: "This Group"
        case .source: "This Source"
        case .all, .taiyakuLibrary, .opdsLibrary: "This Library"
        }
    }

    /// The source that the scope is in, `nil` for all of them.
    var sourceID: String? {
        switch self {
        case .all: nil
        case .taiyakuLibrary(let sourceID, _), .taiyakuGroup(let sourceID, _), .opdsLibrary(let sourceID, _),
             .source(let sourceID): sourceID
        }
    }
}

extension LibraryGroupName {
    /// What VoiceOver calls a library. Only an indent says to the eye that it is in `group`.
    static func spoken(library: String, in group: String?) -> String {
        group.map { "\(library), in \($0)" } ?? library
    }
}

/// Which library groups are collapsed on this device. Every account's group ids start at 1, so they
/// are kept under the source and the account they belong to.
@MainActor
@Observable
final class LibraryGroupCollapse {
    /// The collapsed remote ids of each account changed since launch, by key. The rest are in `userDefaults`.
    private var changed: [String: Set<Int>] = [:]
    /// What was chosen while nothing said whose groups these are, by source and remote id.
    private var choicesOfUnknownAccount: [String: [Int: Bool]] = [:]
    @ObservationIgnored private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
    }

    func isCollapsed(_ group: TaiyakuLibraryGroup, userID: Int?) -> Bool {
        guard let userID else {
            return choicesOfUnknownAccount[group.sourceID]?[group.remoteID] ?? false
        }
        return collapsedIDs(forKey: Self.key(sourceID: group.sourceID, userID: userID)).contains(group.remoteID)
    }

    func setCollapsed(_ collapsed: Bool, for group: TaiyakuLibraryGroup, userID: Int?) {
        if let userID {
            store([group.remoteID: collapsed], sourceID: group.sourceID, userID: userID)
        } else {
            choicesOfUnknownAccount[group.sourceID, default: [:]][group.remoteID] = collapsed
        }
    }

    /// Stores what was chosen before the account of `sourceID` was known to be `userID`.
    func keepChoices(sourceID: String, userID: Int) {
        guard let choices = choicesOfUnknownAccount[sourceID] else { return }
        choicesOfUnknownAccount[sourceID] = nil
        store(choices, sourceID: sourceID, userID: userID)
    }

    /// Drops what was chosen under credentials that were replaced before they named an account.
    func forgetChoicesOfUnknownAccount(sourceID: String) {
        choicesOfUnknownAccount[sourceID] = nil
    }

    /// Drops everything kept for `sourceID`, of every account it has had.
    func forgetSource(id sourceID: String) {
        forgetChoicesOfUnknownAccount(sourceID: sourceID)
        let prefix = Self.keyPrefix(sourceID: sourceID)
        changed = changed.filter { !$0.key.hasPrefix(prefix) }
        for key in userDefaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            userDefaults.removeObject(forKey: key)
        }
    }

    private func collapsedIDs(forKey key: String) -> Set<Int> {
        changed[key] ?? Set(userDefaults.array(forKey: key) as? [Int] ?? [])
    }

    private func store(_ choices: [Int: Bool], sourceID: String, userID: Int) {
        let key = Self.key(sourceID: sourceID, userID: userID)
        var ids = collapsedIDs(forKey: key)
        for (id, collapsed) in choices {
            if collapsed {
                ids.insert(id)
            } else {
                ids.remove(id)
            }
        }
        changed[key] = ids
        userDefaults.set(ids.sorted(), forKey: key)
    }

    private static func keyPrefix(sourceID: String) -> String {
        "taiyaku.collapsedLibraryGroups.\(sourceID)."
    }

    private static func key(sourceID: String, userID: Int) -> String {
        "\(keyPrefix(sourceID: sourceID))\(userID)"
    }
}

/// The editor of each source's arrangement, and what its saves leave for the store to catch up with.
@MainActor
final class LibraryArrangements {
    private struct Epoch: Equatable {
        /// Counts the arrangements an editor has stored.
        var arrangements = 0
        /// Counts the refreshes that have stored groups with their series.
        var refreshes = 0
    }

    private var editors: [String: LibraryArrangementEditor] = [:]
    /// Ids of the groups whose stored series are not yet those of their libraries, by source.
    var groupsAwaitingSeries: [String: Set<String>] = [:]
    /// What has been stored for each source, which an answer from the server can be older than.
    private let epochs = OSAllocatedUnfairLock<[String: Epoch]>(initialState: [:])

    /// The source's one editor. It is kept here and not by a screen, so that leaving the screen
    /// ends none of its saves.
    func editor(forSourceID sourceID: String, make: () -> LibraryArrangementEditor) -> LibraryArrangementEditor {
        if let editor = editors[sourceID] { return editor }
        let editor = make()
        editors[sourceID] = editor
        return editor
    }

    /// Makes every answer asked for until now too old to be stored.
    func moveEpoch(forSourceID sourceID: String) {
        epochs.withLock { $0[sourceID, default: Epoch()].arrangements += 1 }
    }

    /// Makes every group's series asked for until now too old to be stored. A refresh calls it in the
    /// transaction that stores its own, because the app hears of the commit only later.
    nonisolated func noteRefreshedGroups(ofSourceID sourceID: String) {
        epochs.withLock { $0[sourceID, default: Epoch()].refreshes += 1 }
    }

    /// Answers, from any thread, whether an arrangement asked for now may still be stored.
    func currentEpochCheck(forSourceID sourceID: String) -> @Sendable () -> Bool {
        let epochs = epochs
        let asked = epochs.withLock { $0[sourceID, default: Epoch()].arrangements }
        return { epochs.withLock { $0[sourceID, default: Epoch()].arrangements } == asked }
    }

    /// Answers, from any thread, whether the series of groups asked for now may still be stored.
    func currentSeriesCheck(forSourceID sourceID: String) -> @Sendable () -> Bool {
        let epochs = epochs
        let asked = epochs.withLock { $0[sourceID, default: Epoch()] }
        return { epochs.withLock { $0[sourceID, default: Epoch()] } == asked }
    }

    /// Ends the arrangement work of a source whose account is replaced or deleted.
    func discard(sourceID: String) {
        editors.removeValue(forKey: sourceID)?.discard()
        groupsAwaitingSeries[sourceID] = nil
    }
}

extension AppEnvironment {
    var sidebarLayout: SidebarLayoutModel {
        SidebarLayoutModel.build(
            sources: sources,
            taiyakuLibrariesBySourceID: Dictionary(grouping: taiyakuLibraries, by: \.sourceID),
            taiyakuGroupsBySourceID: Dictionary(grouping: taiyakuLibraryGroups, by: \.sourceID),
            opdsLibrariesBySourceID: opdsLibrariesBySourceID
        )
    }

    /// The sidebar's selected row. A source's only library has no row, and the source's own row stands for it.
    var selectedSidebarRow: SidebarDestination {
        guard case .library(.opdsLibrary(let sourceID, _)) = selectedDestination,
              opdsLibraries(for: sourceID).count < 2
        else { return selectedDestination }
        return .library(.source(sourceID: sourceID))
    }

    public func isLibraryGroupCollapsed(_ group: TaiyakuLibraryGroup) -> Bool {
        libraryGroupCollapse.isCollapsed(
            group, userID: directionCoordinator.verifiedUserID(forSourceID: group.sourceID)
        )
    }

    public func setLibraryGroupCollapsed(_ collapsed: Bool, for group: TaiyakuLibraryGroup) {
        libraryGroupCollapse.setCollapsed(
            collapsed, for: group, userID: directionCoordinator.verifiedUserID(forSourceID: group.sourceID)
        )
    }

    /// Whether the open library has no row to show it, because it is in `group` and that is collapsed.
    func hidesOpenLibrary(_ group: TaiyakuLibraryGroup) -> Bool {
        guard case .library(.taiyakuLibrary(_, let libraryID)) = selectedDestination else { return false }
        return taiyakuLibrary(id: libraryID)?.groupID == group.id && isLibraryGroupCollapsed(group)
    }

    /// Whether the name of a source's section in the sidebar is marked as open: no row in view stands for the open
    /// page. The source's own page has no row, and a collapsed section shows none.
    func sidebarMarksName(of source: Source) -> Bool {
        guard case .library(let scope) = selectedDestination, scope.sourceID == source.id else { return false }
        return !isSidebarSectionExpanded(for: source.id) || scope == .source(sourceID: source.id)
    }

    public func taiyakuLibraryGroup(id: String) -> TaiyakuLibraryGroup? {
        taiyakuLibraryGroups.first { $0.id == id }
    }

    /// The group that a search of `scope` covers alone, to be named with what it finds. `nil` beside the picker of a
    /// wide window, which says This Group. A narrow window has no chip for a group, and that of its source, which is
    /// lit, would pass for what is searched.
    func searchedGroupName(in scope: LibraryScope, besidePicker: Bool) -> String? {
        guard !besidePicker, case .taiyakuGroup(_, let groupID) = scope else { return nil }
        return taiyakuLibraryGroup(id: groupID)?.name
    }

    /// The group `id` of a source, or `nil` when there is nothing to open: the group is gone, or it
    /// holds no library.
    func usableTaiyakuGroup(id: String?, sourceID: String) -> TaiyakuLibraryGroup? {
        taiyakuLibraryGroups.first { group in
            group.id == id && group.sourceID == sourceID && taiyakuLibraries.contains { $0.groupID == group.id }
        }
    }

    /// Identifies what a series page loads, so that the page loads again when it changes.
    func seriesPageLoadID(seriesID: String, libraryID: String?, groupID: String?) -> String {
        if let libraryID {
            return "\(seriesID):\(libraryID)"
        }
        // A group loads from each of its libraries, so one joining or leaving it changes the load.
        let members = groupID.map { id in taiyakuLibraries.filter { $0.groupID == id }.map(\.id).sorted() } ?? []
        return "\(seriesID):\(groupID ?? ""):\(members.joined(separator: ","))"
    }

    /// Loads a series from each library of the group that holds it, or from all of them when none is
    /// known to. The answers are stored together: a volume no library has claimed yet is left out of
    /// the group, so a page stored in part would lack volumes and not say so.
    ///
    /// Returns each volume the answers hold once, with its cleared place, or `nil` when nothing was stored.
    func loadSeries(
        id seriesID: String,
        remoteSeriesID: Int,
        inGroup group: TaiyakuLibraryGroup,
        client: TaiyakuClient,
        isStillCurrent: @escaping @Sendable () -> Bool
    ) async throws -> (volumes: [Volume], clearedByVolumeID: [String: String])? {
        let sourceID = group.sourceID
        let libraries = taiyakuLibraries.filter { $0.groupID == group.id }
        let holderIDs = try catalogStore.libraryRemoteIDs(holdingSeriesID: seriesID, sourceID: sourceID)
        let holders = libraries.filter { holderIDs.contains($0.remoteID) }
        let asked = holders.isEmpty ? libraries : holders

        let answers = try await withThrowingTaskGroup(of: (Int, TaiyakuSeriesDetailHydration?).self) { tasks in
            var waiting = asked.enumerated().makeIterator()
            func startNext() {
                guard let (index, library) = waiting.next() else { return }
                let libraryRemoteID = library.remoteID
                tasks.addTask {
                    (index, try await client.fetchSeriesVolumes(
                        sourceID: sourceID,
                        remoteSeriesID: remoteSeriesID,
                        libraryRemoteID: libraryRemoteID
                    ))
                }
            }
            for _ in 0..<TaiyakuClient.maxConcurrentScopeRequests {
                startNext()
            }
            var answers = [TaiyakuSeriesDetailHydration?](repeating: nil, count: asked.count)
            while let (index, answer) = try await tasks.next() {
                answers[index] = answer
                startNext()
            }
            return answers
        }
        // A library without the series answers nothing, which is no failure.
        let held = zip(asked, answers).compactMap { library, answer in
            answer.map { (libraryID: library.id, answer: $0) }
        }
        // With no answer at all nothing is forgotten, so the page stored before stays readable, as a page
        // in one library does. A library loses its claim only while another of the group still answers.
        guard !held.isEmpty, isStillCurrent() else { return nil }
        try await catalogStore.upsertSeriesDetails(
            sourceID: sourceID,
            details: held.map { ($0.libraryID, $0.answer.series, $0.answer.volumes, $0.answer.editions) },
            absent: zip(asked, answers).compactMap { library, answer in
                answer == nil ? (library.id, seriesID) : nil
            },
            shouldWrite: isStillCurrent
        )

        // The store keeps the last answer for a volume two libraries hold, so its read state and its
        // cleared place are that answer's too.
        var volumesByID: [String: Volume] = [:]
        var clearedByVolumeID: [String: String] = [:]
        for (_, answer) in held {
            for volume in answer.volumes {
                volumesByID[volume.id] = volume
                clearedByVolumeID[volume.id] = answer.clearedByVolumeID[volume.id]
            }
        }
        return (Array(volumesByID.values), clearedByVolumeID)
    }
}

// MARK: - Editing an arrangement

extension AppEnvironment {
    /// The one editor of a source's arrangement, until the source's address or credentials change.
    func libraryArrangementEditor(for source: Source) -> LibraryArrangementEditor {
        let sourceID = source.id
        return libraryArrangements.editor(forSourceID: sourceID) {
            LibraryArrangementEditor(
                // The caller may hold the source from before an edit, and the credentials are the new ones.
                makeClient: { [weak self] in
                    self.flatMap { app in app.source(id: sourceID).flatMap(app.taiyakuClient(for:)) }
                },
                cached: { [weak self] in self?.storedLibraryArrangement(sourceID: sourceID) ?? [] },
                store: { [weak self] in self?.storeLibraryArrangement($0, sourceID: sourceID) }
            )
        }
    }

    private func taiyakuClient(for source: Source) -> TaiyakuClient? {
        source.baseURL.map { baseURL in
            TaiyakuClient(
                baseURL: baseURL,
                credentials: credentials(for: source)?.taiyakuCredentials,
                session: customURLSession
            )
        }
    }

    private func storedLibraryArrangement(sourceID: String) -> [LibraryArrangementItem] {
        TaiyakuLibraryLayout.entries(
            libraries: taiyakuLibraries(for: sourceID),
            groups: taiyakuLibraryGroups.filter { $0.sourceID == sourceID },
            keepingEmptyGroups: true
        ).map { entry in
            switch entry {
            case .library(let library):
                .library(library.remoteID)
            case .group(let group, let libraries):
                .group(LibraryArrangementGroup(
                    id: group.remoteID, name: group.name, libraries: libraries.map(\.remoteID)
                ))
            }
        }
    }

    private func storeLibraryArrangement(_ items: [LibraryArrangementItem], sourceID: String) {
        // Before the write, so that a refresh holding an older arrangement either lands ahead of this
        // one or leaves it alone.
        libraryArrangements.moveEpoch(forSourceID: sourceID)
        do {
            let changed = try catalogStore.storeLibraryArrangement(items, sourceID: sourceID)
            libraryArrangements.groupsAwaitingSeries[sourceID, default: []].formUnion(changed)
        } catch {
            lastErrorMessage = error.localizedDescription
        }
        reloadFromStore()

        Task { await fetchSeriesOfChangedGroups(sourceID: sourceID) }
        // A library added on the server since the last refresh has no name or series here yet.
        let known = Set(taiyakuLibraries(for: sourceID).map(\.remoteID))
        let named = items.flatMap { item in
            switch item {
            case .library(let id): [id]
            case .group(let group): group.libraries
            }
        }
        if let source = source(id: sourceID), !known.isSuperset(of: named) {
            Task { try? await refreshSource(source) }
        }
    }

    /// Fetches the series of the groups whose libraries an arrangement changed. A group that fails, or
    /// that another arrangement overtakes, stays awaited until the next fetch or refresh.
    private func fetchSeriesOfChangedGroups(sourceID: String) async {
        let changed = libraryArrangements.groupsAwaitingSeries[sourceID] ?? []
        guard !changed.isEmpty, let client = source(id: sourceID).flatMap(taiyakuClient(for:)) else { return }
        let isCurrent = libraryArrangements.currentSeriesCheck(forSourceID: sourceID)
        // A group without a library is not asked for, and is stored without series.
        let filled = changed.compactMap { usableTaiyakuGroup(id: $0, sourceID: sourceID) }
        do {
            let answer = try await client.fetchGroupSeries(sourceID: sourceID, groups: filled)
            // The answer has no volumes. A book the store lacks would be a tile that opens on nothing,
            // so it waits for the refresh that brings its volume.
            let books = answer.series.filter { $0.itemKind == .book }
            let stored = try catalogStore.fetchSourceIDs(forVolumeIDs: books.compactMap(\.standaloneVolumeID))
            let unopenable = Set(books.filter { $0.standaloneVolumeID.flatMap { stored[$0] } == nil }.map(\.id))
            let memberships = answer.memberships.filter { !unopenable.contains($0.seriesID) }
            try await catalogStore.replaceGroupSeries(
                sourceID: sourceID,
                groupIDs: changed,
                series: answer.series.filter { !unopenable.contains($0.id) },
                memberships: memberships,
                // Not over the series that a refresh has stored since.
                shouldWrite: isCurrent
            )
            guard isCurrent() else { return }
            libraryArrangements.groupsAwaitingSeries[sourceID]?.subtract(changed)
            try? recountUnsentReading(in: memberships, sourceID: sourceID)
            reloadFromStore()
        } catch {
            // The save itself is stored, so there is nothing to tell the reader.
        }
    }

    /// Corrects the tiles in `memberships` for reading and marks the server has not been sent. The
    /// series' other tiles keep the server's counts, which can be newer than the stored volumes.
    private func recountUnsentReading(in memberships: [TaiyakuGroupSeriesMembership], sourceID: String) throws {
        let unsentVolumeIDs = try progressStore.fetchUnsyncedStoredProgress().map(\.progress.volumeID)
        let unsentSeriesIDs = try catalogStore.fetchSeriesIDsWithPendingLibraryMarks(sourceID: sourceID)
            .union(catalogStore.fetchVolumesWithSeries(volumeIDs: unsentVolumeIDs).values.map(\.volume.seriesID))
        for membership in memberships where unsentSeriesIDs.contains(membership.seriesID) {
            try catalogStore.recalculateGroupUnreadCounts(
                seriesID: membership.seriesID, groupID: membership.groupID
            )
        }
    }
}

#if canImport(UIKit)
/// A source's section of the sidebar. Its name opens everything in the source, and the chevron collapses the section.
struct SidebarSourceSection<Rows: View>: View {
    let source: Source
    @ViewBuilder let rows: Rows

    @Environment(AppEnvironment.self) private var environment

    var body: some View {
        let destination = SidebarDestination.library(.source(sourceID: source.id))
        let isExpanded = environment.isSidebarSectionExpanded(for: source.id)
        let isMarked = environment.sidebarMarksName(of: source)

        // The list's own collapsible section is one element to VoiceOver, which says neither what a tap collapses nor
        // whether it is collapsed.
        Section {
            if isExpanded {
                rows
            }
        } header: {
            HStack(spacing: 0) {
                Button {
                    environment.selectedDestination = destination
                } label: {
                    Group {
                        if isMarked {
                            Text(source.name).foregroundStyle(TaiyakuTheme.accent)
                        } else {
                            Text(source.name)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, SidebarCollapseButton.overhang)
                    .contentShape(Rectangle())
                }
                // Leaves the name in the color of the list's other headings.
                .buttonStyle(.plain)
                .padding(.vertical, -SidebarCollapseButton.overhang)
                .accessibilityAddTraits(isMarked ? [.isHeader, .isSelected] : .isHeader)

                SidebarCollapseButton(label: "\(source.name) libraries", isCollapsed: !isExpanded) {
                    environment.setSidebarSectionExpanded(!isExpanded, for: source.id)
                }
            }
            // The list ends a heading 8 points before its rows, which would leave this chevron out of line with those of
            // the groups.
            .padding(.trailing, -8)
        }
    }
}

/// The chevron after a name in the sidebar, which collapses what stands under the name.
private struct SidebarCollapseButton: View {
    /// How far its target reaches past the name's line, above it and below.
    static let overhang: CGFloat = 12
    private static let target: CGFloat = 44

    let label: String
    let isCollapsed: Bool
    let toggle: () -> Void

    var body: some View {
        Button {
            withAnimation { toggle() }
        } label: {
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                // The accent is for the name of what holds the open library while collapsed. `.secondary` alone would
                // be a shade of it here, as a button tints its label.
                .foregroundStyle(Color.secondary)
                .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                .frame(minWidth: Self.target, minHeight: Self.target)
                .contentShape(Rectangle())
        }
        // The default style would let a tap anywhere on the row press the button.
        .buttonStyle(.borderless)
        // The target would otherwise make the row taller than one without a chevron.
        .padding(.vertical, -Self.overhang)
        .accessibilityLabel(label)
        .accessibilityValue(isCollapsed ? "Collapsed" : "Expanded")
    }
}

/// One server's libraries and groups as rows of the sidebar.
struct TaiyakuLibraryRows: View {
    let entries: [TaiyakuLibraryEntry]

    @Environment(AppEnvironment.self) private var environment

    private static let indent: CGFloat = 10

    var body: some View {
        ForEach(entries) { entry in
            switch entry {
            case .library(let library):
                libraryRow(library, in: nil)
            case .group(let group, let libraries):
                groupRow(group)
                if !environment.isLibraryGroupCollapsed(group) {
                    ForEach(libraries) { library in
                        libraryRow(library, in: group)
                    }
                }
            }
        }
    }

    private func libraryRow(_ library: TaiyakuLibrary, in group: TaiyakuLibraryGroup?) -> some View {
        NavigationLink(
            value: SidebarDestination.library(
                .taiyakuLibrary(sourceID: library.sourceID, libraryID: library.id)
            )
        ) {
            Label(library.name, systemImage: "tray.full")
                .lineLimit(1)
                .truncationMode(.tail)
                .padding(.leading, group == nil ? 0 : Self.indent)
        }
        .accessibilityLabel(LibraryGroupName.spoken(library: library.name, in: group?.name))
        // Voice Control takes what is seen.
        .accessibilityInputLabels([library.name])
    }

    private func groupRow(_ group: TaiyakuLibraryGroup) -> some View {
        let isCollapsed = environment.isLibraryGroupCollapsed(group)
        let isMarked = environment.hidesOpenLibrary(group)
        let destination = SidebarDestination.library(
            .taiyakuGroup(sourceID: group.sourceID, groupID: group.id)
        )

        return HStack(spacing: 0) {
            NavigationLink(value: destination) {
                Label {
                    if isMarked {
                        Text(group.name).foregroundStyle(TaiyakuTheme.accent)
                    } else {
                        Text(group.name)
                    }
                } icon: {
                    Image(systemName: "tray.2")
                }
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityAddTraits(isMarked ? .isSelected : [])

            SidebarCollapseButton(label: "\(group.name) libraries", isCollapsed: isCollapsed) {
                environment.setLibraryGroupCollapsed(!isCollapsed, for: group)
            }
        }
        // The link is not the whole row, so without this the list loses the open group's highlight
        // whenever rows come or go.
        .tag(destination)
    }
}
#endif
