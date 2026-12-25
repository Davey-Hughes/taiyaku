import CoreModels
import Foundation

/// What the Arrange Libraries screen draws, outside the UIKit guard so that macOS can test it.
@MainActor
struct ArrangeLibrariesSnapshot {
    /// One server's account.
    struct Server: Identifiable {
        let source: Source
        /// `nil` when no other server stands on the screen.
        let heading: String?
        let editor: LibraryArrangementEditor
        let draft: LibraryArrangementDraft
        /// That of `draft`, for the edits made from the rows it draws.
        let version: Int
        /// By remote id. A library added on the server since the last refresh has none.
        let libraryNames: [Int: String]
        let access: LibraryArrangementEditor.Access
        let status: LibraryArrangementEditor.Status
        let statusSetAt: ContinuousClock.Instant

        var id: String { source.id }

        var isEditable: Bool { access == .editable }

        /// `status` in words, for a place that tells those of every server.
        var statusSentence: String? { status.sentence.map(named) }

        /// `sentence` with the server's heading before it, if it has one.
        func named(_ sentence: String) -> String {
            heading.map { "\($0): \(sentence)" } ?? sentence
        }

        /// Drawn while the arrangement is still read too, so that the read's answer moves no row.
        var offersNewGroup: Bool { access == .editable || access == .loading }
    }

    let servers: [Server]

    /// The one status the screen shows, as it has a single place for them: that of the server whose status
    /// changed last. A lost edit goes before the others until the next edit on its own server, as another
    /// server's "Saved." would pass for its end.
    var statusSentence: String? {
        let lost = servers.filter(\.status.isLostEdit)
        return (lost.isEmpty ? servers.filter { $0.status != .none } : lost)
            .max { $0.statusSetAt < $1.statusSetAt }?
            .statusSentence
    }

    /// The sentences that take the same room whichever of them is shown.
    var fixedStatusSentences: [String] {
        servers.flatMap { LibraryArrangementEditor.Status.fixedSentences.map($0.named) }
    }

    /// What VoiceOver is told of the statuses set since those of `earlier`. The start of a save is not
    /// told, as its end follows.
    func announcements(since earlier: [ContinuousClock.Instant]) -> [String] {
        servers
            .filter { $0.status != .saving && !earlier.contains($0.statusSetAt) }
            .compactMap(\.statusSentence)
    }

    static func isOffered(in environment: AppEnvironment) -> Bool {
        !sources(in: environment).isEmpty
    }

    static func build(environment: AppEnvironment) -> Self {
        let sources = sources(in: environment)
        return Self(servers: sources.map { source in
            let editor = environment.libraryArrangementEditor(for: source)
            let libraries = environment.taiyakuLibraries(for: source.id)
            return Server(
                source: source,
                heading: sources.count > 1 ? source.name : nil,
                editor: editor,
                draft: editor.draft,
                version: editor.version,
                libraryNames: Dictionary(libraries.map { ($0.remoteID, $0.name) }, uniquingKeysWith: { first, _ in first }),
                access: editor.access,
                status: editor.status,
                statusSetAt: editor.statusSetAt
            )
        })
    }

    private static func sources(in environment: AppEnvironment) -> [Source] {
        environment.sources.filter { $0.kind == .taiyaku }
    }
}

extension LibraryArrangementEditor.Access {
    static let description = "The order and groups of this account's libraries, here and on the web."
    private static let offlineSentence = "This server can't be reached, so its libraries can't be arranged now."
    private static let unsupportedSentence = "This server is too old to arrange libraries. Update it first."

    /// What stands over a server's rows: what they are, or why they cannot be arranged.
    var sentence: String {
        switch self {
        case .loading, .editable: Self.description
        case .offline: Self.offlineSentence
        case .unsupported: Self.unsupportedSentence
        case .failed(let reason): "The arrangement was not loaded: \(reason)"
        }
    }

    /// The sentences that take the same room whichever of them is drawn.
    static let fixedSentences = [description, offlineSentence, unsupportedSentence]
}

extension LibraryArrangementEditor.Status {
    /// Whether it tells of an edit that the rows do not have.
    var isLostEdit: Bool {
        switch self {
        case .changedElsewhere, .notSaved: true
        case .none, .saving, .saved: false
        }
    }

    /// What stands at the bottom of the screen.
    var sentence: String? {
        switch self {
        case .none: nil
        case .saving: "Saving…"
        case .saved: "Saved."
        case .changedElsewhere: "These libraries were changed elsewhere, so this shows them as they are now."
        case .notSaved(nil): "This change was not saved."
        case .notSaved(let words?): "This change was not saved: \(words)."
        }
    }

    /// The sentences that take the same room whichever of them is drawn.
    static let fixedSentences = [Self.saving, .saved, .changedElsewhere, .notSaved(nil)].compactMap(\.sentence)
}

/// A name being typed for a group of the rows that `version` names.
struct GroupNaming: Identifiable {
    let id = UUID()
    let editor: LibraryArrangementEditor
    let version: Int
    /// `nil` for a new one.
    let group: LibraryArrangementDraft.GroupName?

    /// Why the group cannot be called `name`, or `nil` when it can.
    @MainActor
    func refusal(of name: String) -> String? {
        LibraryGroupName.refusal(name, among: editor.draft.groups(besides: group?.key).map(\.name))
    }

    /// The refusal that stands under `field`. None before it is changed, as a refusal answers a name that
    /// was typed, and the sheet opened with this one.
    @MainActor
    func refusalShown(under field: GroupNameField) -> String? {
        field.isChanged ? refusal(of: field.text) : nil
    }

    /// Never while the arrangement cannot be edited: the editor would drop the name without a word.
    @MainActor
    func canSave(_ name: String) -> Bool {
        editor.access == .editable && refusal(of: name) == nil
    }
}

/// The field a group's name is typed into.
struct GroupNameField {
    var text: String {
        // A text field can set what it already holds, as when it gets the focus.
        didSet { if text != oldValue { isChanged = true } }
    }
    /// Stays when the text is as it was again.
    private(set) var isChanged = false
}

#if canImport(UIKit)
import SwiftUI

/// Arranges each Taiyaku account's libraries: their order, and the groups they stand in.
struct ArrangeLibrariesView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.scenePhase) private var scenePhase
    @State private var naming: GroupNaming?
    @State private var namingModalID: UUID?
    @State private var barHeight: CGFloat = 0

    var body: some View {
        let snapshot = ArrangeLibrariesSnapshot.build(environment: environment)
        let servers = snapshot.servers

        ArrangeLibrariesList(servers: servers, barHeight: barHeight, askName: { naming = $0 }, refresh: loadForPull)
            // The rows go on under the bars, which is also what makes the large title shrink.
            .ignoresSafeArea()
            .safeAreaInset(edge: .bottom, spacing: 0) {
                StatusBar(sentence: snapshot.statusSentence, fixedSentences: snapshot.fixedStatusSentences)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { barHeight = $0 }
            }
            .navigationTitle("Arrange Libraries")
            // Here and not on a row, which the list builds only when it is in view.
            .onChange(of: servers.map(\.statusSetAt)) { earlier, _ in
                for sentence in snapshot.announcements(since: earlier) {
                    AccessibilityNotification.Announcement(sentence).post()
                }
            }
            .onAppear {
                for server in servers {
                    server.editor.beginVisit()
                }
            }
            .task(id: Editors(all: servers.map(\.editor))) { await load() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    Task { await load() }
                }
            }
            .coordinatedChildSheet(
                item: $naming,
                activeModalID: $namingModalID,
                environment: environment
            ) { naming in
                GroupNameSheet(naming: naming)
            }
    }

    /// Reads every server at once, so that one that does not answer holds up no other.
    private func load() async {
        await withTaskGroup(of: Void.self) { tasks in
            for server in ArrangeLibrariesSnapshot.build(environment: environment).servers {
                tasks.addTask { await server.editor.load() }
            }
        }
    }

    /// The read of a pull. Returns when it has ended or the app leaves, and then the read goes on.
    private func loadForPull() async {
        await environment.waitForPull(Task { await load() })
    }
}

/// The editors on the screen. It holds them, so that no new editor is taken for one it follows.
private struct Editors: Equatable {
    let all: [LibraryArrangementEditor]

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.all.elementsEqual(rhs.all, by: ===)
    }
}

/// `text` in the room of the longest of `sentences`, so that a change from one to another moves
/// nothing around it.
struct SteadyText: View {
    let text: String?
    let sentences: [String]

    init(text: String?, roomFor sentences: [String]) {
        self.text = text
        self.sentences = sentences
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            // By place, as two servers of one name have the same sentences.
            ForEach(sentences.indices, id: \.self) { index in
                Text(sentences[index]).hidden()
            }
            if let text {
                Text(text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// How the last save went, at the bottom edge of the screen, where it is in view however far the list
/// is scrolled. It keeps the room of the longest fixed sentence, drawn or not, so that no message
/// moves a row. The server's own words may be longer, and then stand over the list.
private struct StatusBar: View {
    let sentence: String?
    let fixedSentences: [String]

    var body: some View {
        padded(SteadyText(text: nil, roomFor: fixedSentences))
            // The rows in the room can be used while no message covers them.
            .allowsHitTesting(false)
            .overlay(alignment: .bottom) {
                if let sentence {
                    padded(
                        Text(sentence)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    )
                    .background(.bar)
                }
            }
            .font(.footnote)
    }

    private func padded(_ text: some View) -> some View {
        text
            .padding(.horizontal)
            .padding(.vertical, 8)
    }
}

// MARK: - Naming a group

private struct GroupNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var field: GroupNameField
    @FocusState private var isNameFocused: Bool

    private let naming: GroupNaming

    init(naming: GroupNaming) {
        self.naming = naming
        _field = State(initialValue: GroupNameField(text: naming.group?.name ?? ""))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $field.text)
                        .accessibilityLabel("Name")
                        .focused($isNameFocused)
                        .submitLabel(.done)
                        .onSubmit(save)
                } footer: {
                    if let refusal = naming.refusalShown(under: field) {
                        Text(refusal)
                    }
                }
            }
            .navigationTitle(naming.group == nil ? "New Group" : "Rename Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(!naming.canSave(field.text))
                }
            }
            .onAppear { isNameFocused = true }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        let name = field.text
        guard naming.canSave(name) else { return }
        let draft = naming.editor.draft
        let next = if let group = naming.group {
            draft.renamingGroup(group.key, to: name)
        } else {
            draft.addingGroup(named: name)
        }
        naming.editor.apply(next, madeFrom: naming.version)
        dismiss()
    }
}
#endif
