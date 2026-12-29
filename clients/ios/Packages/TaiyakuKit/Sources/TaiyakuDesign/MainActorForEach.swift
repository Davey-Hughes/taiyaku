import SwiftUI

/// One row of a `ForEach(mainActor:)`, whose content is made in `body`, on the main actor.
public struct MainActorRow<Content: View>: View {
    private let content: @MainActor () -> Content

    nonisolated init(content: @escaping @MainActor () -> Content) {
        self.content = content
    }

    public var body: some View {
        content()
    }
}

extension ForEach {
    /// Rows for a lazy stack or grid that may use what belongs to the main actor.
    ///
    /// While something is animated, SwiftUI can make the rows of a lazy container on its render thread. A closure
    /// written in a view belongs to the main actor, even if it uses nothing of it, and Swift ends the app when such a
    /// closure runs elsewhere (O995). Here only this initialiser's closure runs there, and it belongs to no actor.
    public nonisolated init<Row: View>(
        mainActor data: Data,
        id: KeyPath<Data.Element, ID>,
        @ViewBuilder row: @escaping @MainActor (Data.Element) -> Row
    ) where Data.Element: Sendable, Content == MainActorRow<Row> {
        self.init(data, id: id) { element in
            MainActorRow { row(element) }
        }
    }

    /// The same, for elements that name themselves.
    public nonisolated init<Row: View>(
        mainActor data: Data,
        @ViewBuilder row: @escaping @MainActor (Data.Element) -> Row
    ) where Data.Element: Identifiable & Sendable, ID == Data.Element.ID, Content == MainActorRow<Row> {
        self.init(mainActor: data, id: \.id, row: row)
    }
}
