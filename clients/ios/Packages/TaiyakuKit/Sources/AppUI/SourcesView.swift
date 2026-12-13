#if canImport(UIKit)
import CoreModels
import SwiftUI
import UniformTypeIdentifiers

/// Manages configured Taiyaku servers, Komga/Stump OPDS catalogs, and local CBZ imports.
@MainActor
public struct SourcesView: View {
    private enum EditorPresentation: Identifiable {
        case add(SourceKind)
        case edit(Source)

        var id: String {
            switch self {
            case .add(let kind): return "add:\(kind.rawValue)"
            case .edit(let source): return "edit:\(source.id)"
            }
        }
    }

    @Environment(AppEnvironment.self) private var environment

    @State private var editorPresentation: EditorPresentation?
    @State private var isImportingCBZ = false
    @State private var isImportingInProgress = false
    @State private var refreshingSourceID: String?
    @State private var connectionResultByID: [String: String] = [:]
    @State private var sourcePendingDelete: Source?
    @State private var importFeedback: String?

    public init() {}

    public var body: some View {
        List {
            if let importFeedback {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(importFeedback)
                            .font(.subheadline)
                        Spacer()
                        Button {
                            self.importFeedback = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if environment.sources.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No Sources Configured")
                            .font(.headline)
                        Text("Add your Taiyaku server, connect a Komga or Stump OPDS catalog, or import local CBZ archives.")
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
                    editorPresentation = .add(.taiyaku)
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

                Button {
                    editorPresentation = .add(.opds)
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

                Button {
                    isImportingCBZ = true
                } label: {
                    Label {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Import Local CBZ")
                                    .foregroundStyle(.primary)
                                Text("Copy and index .cbz or .zip manga archives on device")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if isImportingInProgress {
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    } icon: {
                        Image(systemName: "doc.badge.plus")
                            .foregroundStyle(.orange)
                    }
                }
                .disabled(isImportingInProgress)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Sources")
        .navigationDestination(for: Source.self) { source in
            if let baseURL = source.baseURL {
                OPDSCatalogBrowserView(source: source, feedURL: baseURL, title: source.name)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        editorPresentation = .add(.taiyaku)
                    } label: {
                        Label("Taiyaku Server", systemImage: "books.vertical.fill")
                    }
                    Button {
                        editorPresentation = .add(.opds)
                    } label: {
                        Label("OPDS Server", systemImage: "globe")
                    }
                    Button {
                        isImportingCBZ = true
                    } label: {
                        Label("Import Local CBZ", systemImage: "doc.badge.plus")
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Add Source")
            }
        }
        .sheet(item: $editorPresentation) { presentation in
            switch presentation {
            case .add(let kind):
                SourceEditorSheet(
                    kind: kind,
                    existingSource: nil,
                    initialDraft: environment.sourceEditorDraft(for: kind)
                )
            case .edit(let source):
                SourceEditorSheet(kind: source.kind, existingSource: source, initialDraft: nil)
            }
        }
        .fileImporter(
            isPresented: $isImportingCBZ,
            allowedContentTypes: Self.importableComicTypes,
            allowsMultipleSelection: true
        ) { result in
            handleFileImport(result)
        }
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
            Text("Removing “\(source.name)” deletes its cached catalog entries, reading progress, and offline downloads.")
        }
    }

    // MARK: - Source Row

    private func sourceRow(_ source: Source) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: Self.icon(for: source.kind))
                    .font(.title3)
                    .foregroundStyle(Self.tint(for: source.kind))
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(source.name)
                            .font(.body.weight(.semibold))
                        Text(Self.badgeTitle(for: source.kind))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Self.tint(for: source.kind))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Self.tint(for: source.kind).opacity(0.14), in: Capsule())
                    }

                    Text(source.baseURL?.absoluteString ?? "Stored locally on this device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                Spacer(minLength: 6)

                if refreshingSourceID == source.id {
                    ProgressView()
                        .controlSize(.small)
                } else if source.kind != .local {
                    Button {
                        Task { await refresh(source) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.subheadline)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Refresh \(source.name)")
                }
            }

            if let status = connectionResultByID[source.id] {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if source.kind == .opds, source.baseURL != nil {
                NavigationLink(value: source) {
                    Label("Browse OPDS Catalog", systemImage: "list.bullet.indent")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.blue)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            if source.kind != .local {
                Button {
                    Task { await refresh(source) }
                } label: {
                    Label("Refresh Catalog", systemImage: "arrow.clockwise")
                }

                Button {
                    Task { await testConnection(for: source) }
                } label: {
                    Label("Test Connection", systemImage: "antenna.radiowaves.left.and.right")
                }

                Button {
                    editorPresentation = .edit(source)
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
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                sourcePendingDelete = source
            } label: {
                Label("Delete", systemImage: "trash")
            }

            if source.kind != .local {
                Button {
                    editorPresentation = .edit(source)
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                .tint(.indigo)
            }
        }
    }

    // MARK: - Actions

    private func refresh(_ source: Source) async {
        refreshingSourceID = source.id
        defer { refreshingSourceID = nil }

        do {
            try await environment.refreshSource(source)
            connectionResultByID[source.id] = "Synced just now"
        } catch {
            connectionResultByID[source.id] = "Sync failed: \(error.localizedDescription)"
        }
    }

    private func testConnection(for source: Source) async {
        guard let baseURL = source.baseURL else { return }
        refreshingSourceID = source.id
        defer { refreshingSourceID = nil }

        do {
            let summary = try await environment.testConnection(
                kind: source.kind,
                baseURL: baseURL,
                sourceCredentials: environment.credentials(for: source)
            )
            connectionResultByID[source.id] = summary
        } catch {
            connectionResultByID[source.id] = "Connection failed: \(error.localizedDescription)"
        }
    }

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            isImportingInProgress = true
            Task {
                defer { isImportingInProgress = false }
                do {
                    let count = try await environment.importLocalCBZFiles(urls)
                    importFeedback = "Imported \(count) \(count == 1 ? "archive" : "archives") into Local Imports."
                } catch {
                    environment.lastErrorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            environment.lastErrorMessage = error.localizedDescription
        }
    }

    // MARK: - Helpers

    private static var importableComicTypes: [UTType] {
        var types: [UTType] = [.zip]
        if let cbz = UTType(filenameExtension: "cbz") {
            types.append(cbz)
        }
        return types
    }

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

// MARK: - Add / Edit Source Sheet

@MainActor
private struct SourceEditorSheet: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.dismiss) private var dismiss

    let kind: SourceKind
    let existingSource: Source?

    @State private var name: String
    @State private var urlText: String
    @State private var authMode: SourceAuthMode
    @State private var apiKey: String
    @State private var username: String
    @State private var password: String
    @State private var isTesting = false
    @State private var isSaving = false
    @State private var didSave = false
    @State private var testStatus: (isSuccess: Bool, message: String)?

    init(kind: SourceKind, existingSource: Source?, initialDraft: SourceEditorDraft?) {
        self.kind = kind
        self.existingSource = existingSource
        if let existingSource {
            _name = State(initialValue: existingSource.name)
            _urlText = State(initialValue: existingSource.baseURL?.absoluteString ?? "")
            _authMode = State(initialValue: SourceEditorDraft.defaultAuthMode(for: kind))
            _apiKey = State(initialValue: "")
            _username = State(initialValue: "")
            _password = State(initialValue: "")
        } else {
            let draft = initialDraft ?? .empty(for: kind)
            _name = State(initialValue: draft.name)
            _urlText = State(initialValue: draft.urlText)
            _authMode = State(initialValue: draft.authMode)
            _apiKey = State(initialValue: draft.apiKey)
            _username = State(initialValue: draft.username)
            _password = State(initialValue: draft.password)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Server") {
                    TextField(
                        kind == .taiyaku ? "Name (e.g. Home Taiyaku)" : "Name (e.g. Komga)",
                        text: $name
                    )
                    TextField(
                        kind == .taiyaku ? "https://taiyaku.example.com" : "https://opds.example.com/opds/v2/catalog",
                        text: $urlText
                    )
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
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
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    case .basic:
                        TextField("Username", text: $username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Password", text: $password)
                    case .none:
                        EmptyView()
                    }
                } header: {
                    Text("Credentials")
                } footer: {
                    if existingSource != nil {
                        Text("Leave credential fields empty to keep existing saved credentials.")
                    }
                }

                Section {
                    Button {
                        Task { await runConnectionTest() }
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
                        persistDraftIfNeeded()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "Saving…" : "Save") {
                        Task { await save() }
                    }
                    .fontWeight(.semibold)
                    .disabled(parsedURL == nil || isSaving)
                }
            }
            .onAppear {
                prefillExistingCredentialsIfPresent()
            }
            .onDisappear {
                persistDraftIfNeeded()
            }
        }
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
        let trimmed = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else {
            return nil
        }
        return url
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
        guard let existingSource else {
            return
        }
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

    private func runConnectionTest() async {
        guard let url = parsedURL else { return }
        isTesting = true
        testStatus = nil
        defer { isTesting = false }

        let resolution = resolvedInputCredentials()

        do {
            let summary = try await environment.testConnection(
                kind: kind,
                baseURL: url,
                sourceCredentials: resolution.effectiveCredentials
            )
            testStatus = (true, summary)
        } catch {
            testStatus = (false, error.localizedDescription)
        }
    }

    private var currentDraft: SourceEditorDraft {
        SourceEditorDraft(
            name: name,
            urlText: urlText,
            authMode: authMode,
            apiKey: apiKey,
            username: username,
            password: password
        )
    }

    private func persistDraftIfNeeded() {
        guard existingSource == nil, !didSave else { return }
        environment.saveSourceEditorDraft(currentDraft, for: kind)
    }

    private func clearForm() {
        let empty = SourceEditorDraft.empty(for: kind)
        name = empty.name
        urlText = empty.urlText
        authMode = empty.authMode
        apiKey = empty.apiKey
        username = empty.username
        password = empty.password
        testStatus = nil
        environment.clearSourceEditorDraft(for: kind)
    }

    private func save() async {
        guard let url = parsedURL else { return }
        isSaving = true
        defer { isSaving = false }

        let resolution = resolvedInputCredentials()
        do {
            let saved = try environment.saveSource(
                existingID: existingSource?.id,
                kind: kind,
                name: name,
                baseURL: url,
                sourceCredentials: resolution.effectiveCredentials,
                replaceCredentials: resolution.shouldReplace
            )
            didSave = true
            if existingSource == nil {
                environment.clearSourceEditorDraft(for: kind)
            }
            dismiss()
            // Sync catalog immediately in the background after closing the sheet.
            Task { @MainActor in
                await environment.refreshSourceReportingError(saved)
            }
        } catch {
            testStatus = (false, error.localizedDescription)
        }
    }
}
#endif
