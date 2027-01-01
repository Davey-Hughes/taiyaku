import CoreModels
import SwiftUI
import UniformTypeIdentifiers

/// Supported `UTType` values accepted by the local archive file importer (`.cbz`, `.zip`, and `.epub`).
public enum LocalImportTypes: Sendable {
    public static var allowedContentTypes: [UTType] {
        var types: [UTType] = [.zip]
        let candidates: [UTType?] = [
            UTType(filenameExtension: "cbz"),
            UTType("org.idpf.epub-container"),
            UTType(filenameExtension: "epub"),
        ]
        for candidate in candidates.compactMap({ $0 }) where !types.contains(candidate) {
            types.append(candidate)
        }
        return types
    }
}

extension Source {
    /// What the source's row shows for its address: the server and its port. The rest can hold a password or a key, also
    /// the path, as in the addresses that Kavita gives out.
    var addressLine: String {
        guard let baseURL else { return "Stored locally on this device" }
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true)
        components?.user = nil
        components?.password = nil
        components?.path = ""
        components?.query = nil
        components?.fragment = nil
        return components?.string ?? ""
    }
}

/// What came of the last refresh or connection test of a source.
enum SourceResult: Equatable {
    case synced(Date, OPDSRefreshRecord.Extent = .everything)
    case message(String)

    /// The row can show it for days, also after a new start of the app, so it names the time, and the day unless that is
    /// today.
    func text(
        now: Date = .now, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent
    ) -> String {
        switch self {
        case .message(let message):
            return message
        case .synced(let date, let extent):
            let (time, day) = date.timeAndDay(now: now, calendar: calendar, locale: locale)
            let synced = if let day { "Synced on \(day) at \(time)" } else { "Synced at \(time)" }
            return switch extent {
            case .everything: synced
            case .quick: "\(synced) · Quick refresh"
            case .some: "\(synced) · Checked some series"
            }
        }
    }
}

extension Date {
    /// The time as its reader writes it, and the day unless that is today.
    func timeAndDay(now: Date, calendar: Calendar, locale: Locale) -> (time: String, day: String?) {
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        return (
            formatted(style.hour().minute()),
            calendar.isDate(self, inSameDayAs: now) ? nil : formatted(style.day().month())
        )
    }
}

/// What the row of a source says about its catalog and its connection.
enum SourceRowState: Equatable {
    /// `SourceReadProgressLine` says how far the read is.
    case beingRead
    case connectionTested(name: String)
    /// `result` is what came of the last refresh or connection test, `problem` what was wrong with the last refresh, and
    /// `remark` what else to know of it.
    case idle(result: SourceResult?, problem: String?, remark: String?)

    init(
        source: Source, isBeingRead: Bool, isTested: Bool, result: SourceResult?, problem: SourceRefreshNotice?,
        remark: String?
    ) {
        if isBeingRead {
            self = .beingRead
        } else if isTested {
            self = .connectionTested(name: source.name)
        } else {
            self = .idle(result: result, problem: problem.map { "\($0.title). \($0.message)" }, remark: remark)
        }
    }

    /// What came of the last refresh or connection test, unless the source is being read.
    var text: String? {
        if case .idle(let result, _, _) = self { result?.text() } else { nil }
    }

    /// The time of the last sync and the remark as one line. A message can be a sentence, so it keeps a line of its own.
    var line: String? {
        guard case .idle(.synced?, _, let remark?) = self, let text else { return nil }
        return "\(text) · \(remark)"
    }

    var problem: String? {
        if case .idle(_, let problem, _) = self { problem } else { nil }
    }

    var remark: String? {
        if case .idle(_, _, let remark) = self { remark } else { nil }
    }

    var showsSpinner: Bool {
        if case .idle = self { false } else { true }
    }

    /// What VoiceOver says for the spinner. It is `nil` when a line says it already.
    var spinnerLabel: String? {
        if case .connectionTested(let name) = self { "Testing the connection to \(name)" } else { nil }
    }
}

/// What the row of a source and its menu offer.
struct SourceRowActions: Equatable {
    /// A refresh of the catalog, and so also its cancel.
    let refreshes: Bool
    let readsEverything: Bool
    let showsInfo: Bool

    init(source: Source) {
        refreshes = source.isReadByRefresh
        readsEverything = source.kind == .opds && !source.browsesLive
        showsInfo = source.kind == .opds
    }
}

extension AppEnvironment {
    /// What the row of a source says.
    func rowState(of source: Source, isTested: Bool = false) -> SourceRowState {
        SourceRowState(
            source: source,
            isBeingRead: isRefreshing(source),
            isTested: isTested,
            result: rowResult(of: source),
            problem: refreshProblem(of: source),
            remark: opdsRefreshRecords[source.id]?.remark()
        )
    }

    /// What Info says of the last refresh below its button, while the source is not being read. A problem stands in place
    /// of the time, not below it, because only the first line is sure to be in view. It is `nil` when there is nothing to
    /// say, as before the first refresh.
    func lastRefreshState(of source: Source) -> SourceRowState? {
        let row = rowState(of: source)
        let time = row.problem == nil ? lastSync(of: source) : nil
        guard time != nil || row.problem != nil || row.remark != nil else { return nil }
        return .idle(result: time, problem: row.problem, remark: row.remark)
    }
}

extension AppEnvironment {
    /// For every button that cancels a refresh. The button goes away with the refresh, so VoiceOver would say nothing of the
    /// cancel by itself.
    func cancelRefreshAndAnnounce(of source: Source) {
        guard cancelRefresh(of: source) else { return }
        announce("Refresh cancelled")
    }
}

/// Has VoiceOver say something that the screen shows without words, or no longer has a place for.
@MainActor
func announce(_ message: String) {
    var announcement = AttributedString(message)
    // VoiceOver also speaks when the file picker closes or a button gets another name, which would cut off anything of
    // lower priority.
    announcement.accessibilitySpeechAnnouncementPriority = .high
    AccessibilityNotification.Announcement(announcement).post()
}

#if canImport(UIKit)
import TaiyakuAPI
import TaiyakuDesign

/// What a source says of its last refresh. The time and the remark share a line where they fit, so that what stands below
/// does not move when a read is cancelled. Whoever shows it chooses its font.
struct SourceRefreshLines: View {
    let state: SourceRowState
    /// Whether the time gives way to a remark that does not fit beside it, instead of standing above it.
    var remarkReplacesTime = false

    var body: some View {
        Group {
            if let line = state.line {
                ViewThatFits(in: .horizontal) {
                    Text(line)
                    VStack(alignment: .leading, spacing: 8) {
                        if !remarkReplacesTime { time }
                        remark
                    }
                }
            } else {
                time
                remark
            }
        }
        // The footer of a section is gray already, and would make `.secondary` fainter still.
        .foregroundStyle(Color.secondary)
        if let problem = state.problem {
            Text(problem)
                .foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var time: some View {
        if let text = state.text { Text(text) }
    }

    @ViewBuilder private var remark: some View {
        if let remark = state.remark { Text(remark) }
    }
}

/// Manages configured Taiyaku servers, Komga/Stump OPDS catalogs, and local CBZ & EPUB imports.
@MainActor
public struct SourcesView: View {
    private enum SheetPresentation: Identifiable {
        case add(SourceKind)
        case edit(Source)
        case info(Source)

        var id: String {
            switch self {
            case .add(let kind): return "add:\(kind.rawValue)"
            case .edit(let source): return "edit:\(source.id)"
            case .info(let source): return "info:\(source.id)"
            }
        }
    }

    @Environment(AppEnvironment.self) private var environment

    @State private var sheetPresentation: SheetPresentation?
    @State private var activeModalID: UUID?
    @State private var fileImporterModalID: UUID?
    @State private var deleteAlertModalID: UUID?
    @State private var isImportingArchives = false
    /// The source whose connection is being tested. The environment knows which are being read.
    @State private var testedSourceID: String?
    @State private var sourcePendingDelete: Source?

    public init() {}

    public var body: some View {
        List {
            if environment.sources.isEmpty {
                ReadingLockIntroduction(isInList: true)

                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No Sources Configured")
                            .font(.headline)
                        Text("Add your Taiyaku server, connect a Komga or Stump OPDS catalog, or import local CBZ or EPUB archives.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            } else {
                Section("Configured Sources") {
                    ForEach(environment.sources) { source in
                        sourceRow(source)
                    }
                }
            }

            Section("Add Content") {
                Button {
                    sheetPresentation = .add(.taiyaku)
                } label: {
                    Label {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Add Taiyaku Server")
                                    .foregroundStyle(.primary)
                                Text("Native library, multi-edition switching & progress sync")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if environment.hasSourceEditorDraft(for: .taiyaku) {
                                Spacer()
                                draftBadge
                            }
                        }
                    } icon: {
                        Image(systemName: "books.vertical.fill")
                            .foregroundStyle(TaiyakuTheme.accent)
                    }
                }
                .tint(.primary)

                Button {
                    sheetPresentation = .add(.opds)
                } label: {
                    Label {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Add OPDS Server")
                                    .foregroundStyle(.primary)
                                Text("Komga, Stump, or any OPDS 2.0 / 1.2 feed")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if environment.hasSourceEditorDraft(for: .opds) {
                                Spacer()
                                draftBadge
                            }
                        }
                    } icon: {
                        Image(systemName: "globe")
                            .foregroundStyle(.blue)
                    }
                }
                .tint(.primary)

                Button {
                    isImportingArchives = true
                } label: {
                    Label {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import Local Books & Comics")
                                    .foregroundStyle(.primary)
                                Text("Copy and index .cbz, .zip, or .epub files on device")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if environment.isImportingLocalArchives {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    } icon: {
                        Image(systemName: "doc.badge.plus")
                            .foregroundStyle(.orange)
                    }
                }
                .tint(.primary)
                .disabled(environment.isImportingLocalArchives)
            }

            if let report = environment.localImportReport {
                Section {
                    LocalImportReportRow(report: report, onClose: environment.dismissLocalImportReport)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Sources")
        .navigationDestination(for: Source.self) { source in
            if source.kind == .local {
                LocalImportsManagementView(source: source)
            } else if let baseURL = source.baseURL {
                OPDSCatalogBrowserView(source: source, feedURL: baseURL, title: source.name)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        sheetPresentation = .add(.taiyaku)
                    } label: {
                        Label("Taiyaku Server", systemImage: "books.vertical.fill")
                    }
                    Button {
                        sheetPresentation = .add(.opds)
                    } label: {
                        Label("OPDS Server", systemImage: "globe")
                    }
                    Button {
                        isImportingArchives = true
                    } label: {
                        Label("Import Local Books & Comics", systemImage: "doc.badge.plus")
                    }
                    .disabled(environment.isImportingLocalArchives)
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Source")
            }
        }
        .coordinatedChildSheet(
            item: $sheetPresentation,
            activeModalID: $activeModalID,
            environment: environment
        ) { presentation in
            switch presentation {
            case .add(let kind):
                SourceEditorSheet(
                    kind: kind,
                    existingSource: nil,
                    initialDraft: environment.sourceEditorDraft(for: kind)
                )
            case .edit(let source):
                SourceEditorSheet(kind: source.kind, existingSource: source, initialDraft: nil)
            case .info(let source):
                OPDSSourceInfoView(source: source)
            }
        }
        .fileImporter(
            isPresented: $isImportingArchives,
            allowedContentTypes: LocalImportTypes.allowedContentTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
        .coordinatedChildModal(
            isPresented: $isImportingArchives,
            activeModalID: $fileImporterModalID,
            environment: environment
        )
        .alert(
            "Delete Source?",
            isPresented: Binding(
                get: { sourcePendingDelete != nil },
                set: { if !$0 { sourcePendingDelete = nil } }
            ),
            presenting: sourcePendingDelete
        ) { source in
            Button("Delete", role: .destructive) {
                do {
                    try environment.deleteSource(source)
                } catch {
                    environment.lastErrorMessage = error.localizedDescription
                }
                sourcePendingDelete = nil
            }
            Button("Cancel", role: .cancel) {
                sourcePendingDelete = nil
            }
        } message: { source in
            if source.kind == .local {
                Text("Removes all of Taiyaku’s imported copies and their reading progress. The original files stay untouched.")
            } else {
                Text("Removing “\(source.name)” deletes its cached catalog entries, reading progress, and offline downloads.")
            }
        }
        .coordinatedChildModal(
            isPresented: Binding(
                get: { sourcePendingDelete != nil },
                set: { if !$0 { sourcePendingDelete = nil } }
            ),
            activeModalID: $deleteAlertModalID,
            environment: environment
        )
    }

    // MARK: - Source Row

    private func sourceRow(_ source: Source) -> some View {
        let state = environment.rowState(of: source, isTested: testedSourceID == source.id)
        let actions = SourceRowActions(source: source)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: Self.icon(for: source.kind))
                    .font(.title3)
                    .foregroundStyle(Self.tint(for: source.kind))
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.body.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            // The list aligns the separator with the leftmost text, unless one says where it belongs.
                            // The name and the link do, because the lines between them come and go.
                            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                        Text(Self.badgeTitle(for: source.kind))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Self.tint(for: source.kind))
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Self.tint(for: source.kind).opacity(0.14), in: Capsule())
                    }

                    Text(source.addressLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                if state.showsSpinner {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(state.spinnerLabel ?? "")
                        .accessibilityHidden(state.spinnerLabel == nil)
                } else if actions.refreshes {
                    Button {
                        Task { await environment.refreshForRow(of: source) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Refresh \(source.name)")
                }
            }

            if let progress = environment.readProgress(of: source) {
                SourceReadProgressLine(progress: progress, sourceName: source.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                SourceRefreshLines(state: state)
                    .font(.caption)
            }

            if source.kind == .opds, source.baseURL != nil {
                let label = HStack(spacing: 6) {
                    Image(systemName: "list.bullet.indent")
                        .accessibilityHidden(true)
                    Text("Browse OPDS Catalog")
                        .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.blue)
                Group {
                    if source.browsesLive {
                        // Its page is in Library, and a second one here would have a list and a place of its own.
                        Button { environment.showInLibrary(source) } label: { label }
                            .buttonStyle(.borderless)
                    } else {
                        NavigationLink(value: source) { label }
                    }
                }
                .padding(.top, 2)
            }

            if source.kind == .local {
                let itemCount = environment.localImportItemCount(forSourceID: source.id)
                NavigationLink(value: source) {
                    HStack(spacing: 6) {
                        Image(systemName: "list.bullet.rectangle")
                            .accessibilityHidden(true)
                        Text("Manage Local Imports")
                            .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
                        if itemCount > 0 {
                            Text("· \(itemCount) \(itemCount == 1 ? "item" : "items")")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Self.tint(for: .local))
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if source.kind != .local {
                if actions.refreshes {
                    Button {
                        Task { await environment.refreshForRow(of: source) }
                    } label: {
                        Label("Refresh Catalog", systemImage: "arrow.clockwise")
                    }
                }

                if actions.readsEverything {
                    Button {
                        Task { await environment.refreshForRow(of: source, everything: true) }
                    } label: {
                        Label("Read Everything Again", systemImage: "arrow.triangle.2.circlepath")
                    }
                }

                if actions.refreshes, environment.canCancelRefresh(of: source) {
                    Button {
                        environment.cancelRefreshAndAnnounce(of: source)
                    } label: {
                        Label("Cancel Refresh", systemImage: "xmark.circle")
                    }
                }

                Button {
                    Task { await testConnection(for: source) }
                } label: {
                    Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                }
                // The result is dropped if the read outlasts the test, or another one begins during it.
                .disabled(environment.isRefreshing(source))

                if actions.showsInfo {
                    Button {
                        sheetPresentation = .info(source)
                    } label: {
                        Label("Info", systemImage: "info.circle")
                    }
                }

                Button {
                    sheetPresentation = .edit(source)
                } label: {
                    Label("Edit Source", systemImage: "pencil")
                }
            }

            Divider()

            Button(role: .destructive) {
                sourcePendingDelete = source
            } label: {
                Label("Delete Source", systemImage: "trash")
            }
            .disabled(source.kind == .local && environment.isImportingLocalArchives)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                sourcePendingDelete = source
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .disabled(source.kind == .local && environment.isImportingLocalArchives)

            if source.kind != .local {
                Button {
                    sheetPresentation = .edit(source)
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .tint(.indigo)
            }
        }
    }

    // MARK: - Actions

    private func testConnection(for source: Source) async {
        guard let baseURL = source.baseURL else { return }
        testedSourceID = source.id
        defer {
            // The person can have started the test of another source since.
            if testedSourceID == source.id { testedSourceID = nil }
        }

        let mark = environment.connectionTestMark(of: source)
        let result: String
        do {
            result = try await environment.testConnection(
                kind: source.kind,
                baseURL: baseURL,
                sourceCredentials: environment.credentials(for: source)
            )
        } catch {
            result = "Connection failed: \(error.localizedDescription)"
        }
        environment.noteResult(.message(result), of: source, testedSince: mark)
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task {
                do {
                    let report = try await environment.importLocalArchives(urls)
                    if let announcement = report.announcement {
                        announce(announcement)
                    } else {
                        environment.presentRootAlert(title: report.title, message: report.summary)
                    }
                } catch {
                    guard !AppEnvironment.isCancellationError(error) else { return }
                    environment.lastErrorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private static func icon(for kind: SourceKind) -> String {
        switch kind {
        case .taiyaku: return "books.vertical.fill"
        case .opds: return "globe"
        case .local: return "folder.fill"
        }
    }

    private static func tint(for kind: SourceKind) -> Color {
        switch kind {
        case .taiyaku: return TaiyakuTheme.accent
        case .opds: return .blue
        case .local: return .orange
        }
    }

    private var draftBadge: some View {
        Text("Draft")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(TaiyakuTheme.accent.opacity(0.16), in: Capsule())
            .foregroundStyle(TaiyakuTheme.accent)
    }

    private static func badgeTitle(for kind: SourceKind) -> String {
        switch kind {
        case .taiyaku: return "Taiyaku"
        case .opds: return "OPDS"
        case .local: return "Local"
        }
    }
}

// MARK: - Import Result

/// What became of the last import. It stays after the alert is dismissed, with the names to look for.
struct LocalImportReportRow: View {
    let report: LocalImportReport
    let onClose: () -> Void

    var body: some View {
        // The list of files can be longer than the screen, so the close button stays at its start.
        HStack(alignment: .top, spacing: 10) {
            icon
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(report.title)
                    .font(.subheadline.weight(.semibold))
                Text(report.summary)
                    .font(.subheadline)
            }
            // VoiceOver goes from top to bottom, and would reach the close button before the list of files.
            .accessibilitySortPriority(1)
            Spacer()
            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch report.outcome {
        case .complete:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .nothingNew:
            Image(systemName: "info.circle.fill").foregroundStyle(.secondary)
        case .someFailed, .nothingImported:
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

// MARK: - Add / Edit Source Sheet

@MainActor
struct SourceEditorSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let kind: SourceKind
    let existingSource: Source?
    let persistsDraft: Bool
    private let scanner: @MainActor (@escaping (String) -> Void) -> AnyView
    private let shouldPrefillExistingCredentials: Bool

    private enum FocusedField: Hashable {
        case name
        case url
    }

    @FocusState private var focusedField: FocusedField?
    @State private var name: String
    @State private var urlText: String
    @State private var authMode: SourceAuthMode
    @State private var apiKey: String
    @State private var username: String
    @State private var password: String
    @State private var deviceKeyName: String
    @State private var browsesLive: Bool
    /// What the switch said when the sheet was opened. A save hands over only a change from that, so that it does not undo
    /// a switch that was made elsewhere meanwhile.
    @State private var browsesLiveAtFirst: Bool
    @State private var shouldAutoTestOnAppear: Bool
    @State private var isShowingQRScanner = false
    @State private var didPrefillExisting = false
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var didSave = false
    @State private var isDisappeared = false
    @State private var testStatus: (isSuccess: Bool, message: String)?
    @State private var connectionTestTask: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var connectionTestID = UUID()
    /// Asked by Save, and saves only when the person says so.
    @State private var liveQuestion: LiveSwitchQuestion?
    @State private var liveQuestionModalID: UUID?

    init(
        kind: SourceKind,
        existingSource: Source?,
        initialDraft: SourceEditorDraft?,
        incomingConnectPayload: TaiyakuConnectPayload? = nil,
        persistsDraft: Bool = true,
        scanner: @escaping @MainActor (@escaping (String) -> Void) -> AnyView = { AnyView(QRScannerSheet(onScanned: $0)) }
    ) {
        self.kind = kind
        self.existingSource = existingSource
        self.persistsDraft = persistsDraft
        self.scanner = scanner
        let initial = SourceEditorInitialState.resolve(
            kind: kind,
            existingSource: existingSource,
            initialDraft: initialDraft,
            incomingConnectPayload: incomingConnectPayload
        )
        self.shouldPrefillExistingCredentials = initial.shouldPrefillExistingCredentials
        _name = State(initialValue: initial.name)
        _urlText = State(initialValue: initial.urlText)
        _authMode = State(initialValue: initial.authMode)
        _apiKey = State(initialValue: initial.apiKey)
        _username = State(initialValue: initial.username)
        _password = State(initialValue: initial.password)
        _deviceKeyName = State(initialValue: initial.deviceKeyName)
        _browsesLive = State(initialValue: initial.browsesLive)
        _browsesLiveAtFirst = State(initialValue: initial.browsesLive)
        _shouldAutoTestOnAppear = State(initialValue: initial.shouldAutoTestOnAppear)
    }

    var body: some View {
        NavigationStack {
            Form {
                if kind == .taiyaku {
                    Section {
                        Button {
                            isShowingQRScanner = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "qrcode.viewfinder")
                                    .font(.title2)
                                    .foregroundStyle(TaiyakuTheme.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Scan QR Code")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text("Scan from Taiyaku → Account → API Keys")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .disabled(isSaving || isTesting)
                    }
                }

                Section("Server") {
                    clearableTextFieldRow(
                        text: $name,
                        clearAccessibilityLabel: "Clear Server Name",
                        focusTarget: .name
                    ) {
                        TextField(
                            kind == .taiyaku ? "Name (e.g. Home Taiyaku)" : "Name (e.g. Komga)",
                            text: $name
                        )
                        .focused($focusedField, equals: .name)
                        .accessibilityLabel("Server Name")
                        .accessibilityInputLabels(["Name", "Server Name"])
                    }
                    clearableTextFieldRow(
                        text: $urlText,
                        clearAccessibilityLabel: "Clear Server URL",
                        focusTarget: .url,
                        onClear: {
                            cancelConnectionTest()
                            testStatus = nil
                        }
                    ) {
                        TextField(
                            "Server URL",
                            text: $urlText,
                            // Verbatim, because SwiftUI shows an address in a literal as a link.
                            prompt: Text(verbatim: kind == .taiyaku
                                ? "https://taiyaku.example.com"
                                : "https://opds.example.com/opds/v2/catalog")
                        )
                        .focused($focusedField, equals: .url)
                        .accessibilityLabel("Server URL")
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    }
                }

                Section {
                    Picker("Authentication", selection: $authMode) {
                        ForEach(availableAuthModes, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }

                    switch authMode {
                    case .apiKey:
                        SecureField("API Key (tyk_…)", text: $apiKey)
                            .accessibilityLabel("API Key")
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .steadyTextFieldHeight()
                    case .basic:
                        TextField("Username", text: $username)
                            .accessibilityLabel("Username")
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .steadyTextFieldHeight()
                        SecureField("Password", text: $password)
                            .accessibilityLabel("Password")
                            .textContentType(.password)
                            .steadyTextFieldHeight()
                        if kind == .taiyaku {
                            TextField(
                                "Device Key Name (e.g. \(AppEnvironment.defaultDeviceKeyName))",
                                text: $deviceKeyName
                            )
                            .accessibilityLabel("Device Key Name")
                            .steadyTextFieldHeight()
                        }
                    case .none:
                        EmptyView()
                    }
                } header: {
                    Text("Credentials")
                } footer: {
                    if let footer = credentialsFooterText {
                        Text(footer)
                    }
                }

                if liveChoice.showsSwitch {
                    Section {
                        Toggle("Browse Live", isOn: $browsesLive)
                            .disabled(isSaving)
                    } footer: {
                        Text("Shows the server's own lists and keeps no copy of the catalog. Library has only the series you read or download.")
                    }
                }

                Section {
                    Button {
                        startConnectionTest()
                    } label: {
                        HStack {
                            Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                            Spacer()
                            if isTesting {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(parsedURL == nil || isTesting || isSaving)

                    if let testStatus {
                        Label(
                            testStatus.message,
                            systemImage: testStatus.isSuccess ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(testStatus.isSuccess ? .green : .red)
                    }
                }

                if existingSource == nil && currentDraft.hasContent(for: kind) {
                    Section {
                        Button(role: .destructive) {
                            clearForm()
                        } label: {
                            Label("Clear Form", systemImage: "trash")
                        }
                        .disabled(isSaving || isTesting)
                    }
                }
            }
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        cancelConnectionTest()
                        persistDraftIfNeeded()
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save") {
                        if let question = liveSwitchQuestion() {
                            liveQuestion = question
                        } else {
                            startSave()
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(parsedURL == nil || isSaving)
                }
            }
            .onAppear {
                isDisappeared = false
                if shouldPrefillExistingCredentials {
                    prefillExistingCredentialsIfPresent()
                }
                if shouldAutoTestOnAppear {
                    shouldAutoTestOnAppear = false
                    startConnectionTest()
                }
            }
            .onDisappear {
                isDisappeared = true
                saveTask?.cancel()
                saveTask = nil
                cancelConnectionTest()
                persistDraftIfNeeded()
            }
            .sheet(isPresented: $isShowingQRScanner) {
                scanner { rawPayload in
                    handleScannedQR(rawPayload)
                }
            }
            .alert(
                liveQuestion?.title ?? "",
                isPresented: isAskingAboutLive,
                presenting: liveQuestion
            ) { _ in
                Button("Browse Live") { startSave() }
                Button("Cancel", role: .cancel) {}
            } message: { question in
                Text(question.message)
            }
            .coordinatedChildModal(
                isPresented: isAskingAboutLive,
                activeModalID: $liveQuestionModalID,
                environment: environment
            )
        }
        .interactiveDismissDisabled(isSaving)
    }

    @ViewBuilder
    private func clearableTextFieldRow<Field: View>(
        text: Binding<String>,
        clearAccessibilityLabel: String,
        focusTarget: FocusedField,
        onClear: (() -> Void)? = nil,
        @ViewBuilder field: () -> Field
    ) -> some View {
        HStack(spacing: 8) {
            field()
            if !text.wrappedValue.isEmpty {
                Button {
                    text.wrappedValue = ""
                    onClear?()
                    focusedField = focusTarget
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(isSaving)
                .accessibilityLabel(clearAccessibilityLabel)
            }
        }
        .steadyTextFieldHeight()
    }

    private var credentialsFooterText: String? {
        if kind == .taiyaku && authMode == .basic {
            if existingSource != nil {
                return "Signing in mints a revocable API key; your password is never stored. Leave fields empty to keep existing saved credentials."
            }
            return "Signing in mints a revocable API key; your password is never stored."
        }
        if existingSource != nil {
            return "Leave credential fields empty to keep existing saved credentials."
        }
        return nil
    }

    private var navigationTitle: String {
        let label = kind == .taiyaku ? "Taiyaku Server" : "OPDS Server"
        return existingSource == nil ? "Add \(label)" : "Edit \(label)"
    }

    private var availableAuthModes: [SourceAuthMode] {
        switch kind {
        case .taiyaku:
            return [.apiKey, .basic, .none]
        case .opds:
            return [.none, .basic]
        case .local:
            return [.none]
        }
    }

    private var parsedURL: URL? {
        SourceEditorDraft.serverURL(from: urlText)
    }

    private func resolvedInputCredentials() -> SourceCredentialResolver.Resolution {
        let existing = existingSource.flatMap { environment.credentials(for: $0) }
        return SourceCredentialResolver.resolve(
            mode: authMode,
            apiKey: apiKey,
            username: username,
            password: password,
            existing: existing
        )
    }

    private func prefillExistingCredentialsIfPresent() {
        guard !didPrefillExisting, let existingSource else {
            return
        }
        didPrefillExisting = true
        guard let creds = environment.credentials(for: existingSource) else {
            authMode = .none
            return
        }
        switch creds {
        case .apiKey:
            authMode = .apiKey
        case .basic(let savedUser, _):
            authMode = .basic
            username = savedUser
        }
    }

    private func handleScannedQR(_ raw: String) {
        cancelConnectionTest()
        do {
            let payload = try TaiyakuConnectPayload.parse(raw)
            let updated = currentDraft.applyingConnectPayload(payload)
            name = updated.name
            urlText = updated.urlText
            authMode = updated.authMode
            apiKey = updated.apiKey
            password = ""
            testStatus = nil
            if parsedURL != nil {
                startConnectionTest()
            } else {
                testStatus = (true, "API key filled. Enter your server URL to test connection.")
            }
        } catch {
            testStatus = (false, displayErrorMessage(for: error))
        }
    }

    private func cancelConnectionTest() {
        connectionTestTask?.cancel()
        connectionTestTask = nil
        connectionTestID = UUID()
        isTesting = false
    }

    private func startConnectionTest() {
        cancelConnectionTest()
        guard let url = parsedURL else { return }
        let testID = UUID()
        connectionTestID = testID
        isTesting = true
        testStatus = nil
        let resolution = resolvedInputCredentials()

        connectionTestTask = Task {
            await runConnectionTest(
                id: testID,
                url: url,
                credentials: resolution.effectiveCredentials
            )
        }
    }

    private func runConnectionTest(
        id: UUID,
        url: URL,
        credentials: SourceCredentials?
    ) async {
        defer {
            if connectionTestID == id {
                isTesting = false
                connectionTestTask = nil
            }
        }

        do {
            let summary = try await environment.testConnection(
                kind: kind,
                baseURL: url,
                sourceCredentials: credentials
            )
            guard !Task.isCancelled, connectionTestID == id else { return }
            testStatus = (true, summary)
        } catch {
            guard !Task.isCancelled, connectionTestID == id else { return }
            testStatus = (false, displayErrorMessage(for: error))
        }
    }

    private var currentDraft: SourceEditorDraft {
        SourceEditorDraft(
            name: name,
            urlText: urlText,
            authMode: authMode,
            apiKey: apiKey,
            username: username,
            password: password,
            deviceKeyName: deviceKeyName,
            browsesLive: browsesLive
        )
    }

    private func persistDraftIfNeeded() {
        guard persistsDraft, existingSource == nil, !didSave else { return }
        environment.saveSourceEditorDraft(currentDraft, for: kind)
    }

    private func clearForm() {
        cancelConnectionTest()
        let empty = SourceEditorDraft.empty(for: kind)
        name = empty.name
        urlText = empty.urlText
        authMode = empty.authMode
        apiKey = empty.apiKey
        username = empty.username
        password = empty.password
        deviceKeyName = empty.deviceKeyName
        browsesLive = empty.browsesLive
        testStatus = nil
        if persistsDraft {
            environment.clearSourceEditorDraft(for: kind)
        }
    }

    private var liveChoice: LiveBrowsingChoice {
        LiveBrowsingChoice(
            kind: kind, existing: storedSource, isOn: browsesLive, isOnAtFirst: browsesLiveAtFirst
        )
    }

    /// The source as it is stored now, which can have changed since the sheet was opened.
    private var storedSource: Source? {
        existingSource.map { environment.source(id: $0.id) ?? $0 }
    }

    private var isAskingAboutLive: Binding<Bool> {
        Binding(
            get: { liveQuestion != nil },
            set: { if !$0 { liveQuestion = nil } }
        )
    }

    /// What to ask before this save. It counts for the stored source, since the save lets go of what that one has.
    private func liveSwitchQuestion() -> LiveSwitchQuestion? {
        guard liveChoice.turnsLive, let stored = storedSource else { return nil }
        return LiveSwitchQuestion(
            typedName: name, storedName: stored.name, seriesLeaving: environment.seriesLeaving(whenLive: stored)
        )
    }

    private func startSave() {
        saveTask?.cancel()
        saveTask = Task { await save() }
    }

    private func save() async {
        cancelConnectionTest()
        guard let url = parsedURL else { return }
        isSaving = true
        defer {
            isSaving = false
            saveTask = nil
        }

        do {
            try await environment.saveAndRefresh {
                if kind == .taiyaku {
                    return try await environment.saveTaiyakuSourceWithAutoMint(
                        existingID: existingSource?.id,
                        name: name,
                        baseURL: url,
                        authMode: authMode,
                        apiKey: apiKey,
                        username: username,
                        password: password,
                        deviceKeyName: deviceKeyName
                    )
                }
                let resolution = resolvedInputCredentials()
                return try await environment.saveSource(
                    existingID: existingSource?.id,
                    kind: kind,
                    name: name,
                    baseURL: url,
                    sourceCredentials: resolution.effectiveCredentials,
                    replaceCredentials: resolution.shouldReplace,
                    browsesLive: liveChoice.valueToSave
                )
            }
            didSave = true
            if persistsDraft && existingSource == nil {
                environment.clearSourceEditorDraft(for: kind)
            }
            guard !Task.isCancelled, !isDisappeared else { return }
            dismiss()
        } catch {
            guard !Task.isCancelled, !isDisappeared else { return }
            testStatus = (false, displayErrorMessage(for: error))
        }
    }

    private func displayErrorMessage(for error: Error) -> String {
        if let apiError = error as? TaiyakuAPIError {
            switch apiError {
            case .unauthorized:
                return "Authentication failed. Check your credentials."
            case .httpStatus(let code, let body):
                let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? "Server returned HTTP \(code)." : "HTTP \(code): \(trimmed)"
            case .invalidResponse:
                return "Unexpected response from server."
            case .invalidURL:
                return "Invalid server URL."
            case .pageOutOfBounds:
                return "Requested page is out of bounds."
            case .unmappedPosition:
                return apiError.localizedDescription
            }
        }
        return error.localizedDescription
    }
}
#endif
