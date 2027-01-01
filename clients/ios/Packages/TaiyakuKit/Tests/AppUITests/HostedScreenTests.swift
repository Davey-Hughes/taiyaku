#if canImport(UIKit)
import Observation
import SwiftUI
import Testing
import TestSupport
import UIKit

/// What the tests of the app's screens rely on: `HostedScreen` presses, types and answers as a person does, and says so
/// when it cannot.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct HostedScreenTests {
    @Test("A button in a list, a scroll view and a sheet can be pressed", arguments: Place.allCases)
    func buttonsCanBePressed(place: Place) async throws {
        let model = Model()
        let screen = open(ButtonsView(model: model, place: place))
        defer { screen.close() }
        try await screen.press("Open")
        #expect(model.presses == ["Open"])
        try await screen.press("Open")
        #expect(model.presses == ["Open", "Open"])
    }

    @Test("The buttons of the navigation bar can be pressed, and not a row that has the same name")
    func barButtonsCanBePressed() async throws {
        let model = Model()
        let screen = open(BarView(model: model))
        defer { screen.close() }
        for label in ["Cancel", "Select", "Add", "Sort"] {
            model.presses = []
            await #expect(throws: Never.self) { try await screen.pressBarButton(label) }
            #expect(model.presses == ["\(label) in the bar"])
        }
    }

    @Test("A sheet's Done closes it, and the screen below can be used again")
    func doneClosesTheSheet() async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        defer { screen.close() }
        let below = screen.front
        for _ in 1...2 {
            model.presses = []
            model.isSheetUp = true
            #expect(await comes { screen.labels().contains("Row of the sheet") })
            #expect(!screen.labels().contains("Row"))
            try await screen.pressBarButton("Done")
            #expect(await comes { !model.isSheetUp && screen.front === below })
            #expect(model.presses == ["Done"])
            #expect(await comes { model.trail == ["Sheet is dismissed"] })
            model.trail = []
        }
        try await screen.press("Row")
        #expect(model.presses == ["Done", "Row"])
    }

    @Test("A disabled button is refused, in the page and in the bar")
    func disabledButtonIsRefused() async throws {
        let model = Model()
        let screen = open(BarView(model: model))
        defer { screen.close() }
        try await screen.waitFor("Delete")
        screen.patience = .milliseconds(100)
        await #expect(throws: HostedScreen.Failure.disabled("Delete")) { try await screen.press("Delete") }
        await #expect(throws: HostedScreen.Failure.disabled("Save")) { try await screen.pressBarButton("Save") }
        #expect(model.presses.isEmpty)
    }

    @Test("A button that is enabled a moment later is waited for")
    func lateButtonIsWaitedFor() async throws {
        let model = Model()
        model.isShown = true
        let screen = open(LateButton(model: model))
        defer { screen.close() }
        try await screen.waitFor("Go")
        // Runs only once the press has seen the button disabled and waits.
        Task { model.isReady = true }
        await #expect(throws: Never.self) { try await screen.press("Go") }
        #expect(model.presses == ["Go"])
    }

    @Test("What is not there is an error that names what is")
    func missingLabelIsAnError() async throws {
        let screen = open(Button("Here") {})
        defer { screen.close() }
        try await screen.waitFor("Here")
        screen.patience = .milliseconds(100)
        let missing = HostedScreen.Failure.missing("There", among: ["Here"])
        await #expect(throws: missing) { try await screen.press("There") }
        await #expect(throws: missing) { _ = try await screen.waitFor("There") }
        await #expect(throws: missing) { try await screen.answer("There") }
        let nothing = HostedScreen.Failure.missing("Here", among: [])
        await #expect(throws: nothing) { try await screen.pressBarButton("Here") }
        await #expect(throws: nothing) { try await screen.type("text", into: "Here") }
    }

    @Test("What cannot be pressed is an error")
    func textDoesNotRespond() async throws {
        let screen = open(Text("Here"))
        defer { screen.close() }
        await #expect(throws: HostedScreen.Failure.notTaken("Here")) { try await screen.press("Here") }
    }

    @Test("A whole name goes before a longer one, and a button before a text")
    func theBestMatchIsPressed() async throws {
        let model = Model()
        let screen = open(VStack {
            Button("Delete All") { model.presses.append("Delete All") }
            Text("Delete")
            Button("Delete") { model.presses.append("Delete") }
        })
        defer { screen.close() }
        await #expect(throws: Never.self) { try await screen.press("Delete") }
        #expect(model.presses == ["Delete"])
        try await screen.press("Delete A")
        #expect(model.presses == ["Delete", "Delete All"])
    }

    @Test("Each button of an alert and of a confirmation dialog does its own thing, time after time",
          arguments: Question.allCases, [false, true])
    func alertButtonsDoTheirOwnThing(question: Question, isOverSheet: Bool) async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        defer { screen.close() }
        if isOverSheet {
            model.isSheetUp = true
            try await screen.waitFor("Row of the sheet")
        }
        let page = screen.front
        for button in ["Delete", "Cancel", "Delete", "Cancel"] {
            model.presses = []
            model.ask(question, overSheet: isOverSheet)
            #expect(await comes { screen.alert != nil })
            #expect(screen.alert?.title == question.rawValue)
            #expect(screen.alert?.message == "It cannot be undone")
            #expect(screen.labels() == [question.rawValue, "It cannot be undone", "Delete", "Cancel"])
            try await screen.answer(button)
            #expect(model.presses == [button])
            #expect(screen.front === page)
            #expect(!model.isAsking)
        }
    }

    @Test("An alert without the button is an error, and stays up")
    func missingAnswerIsAnError() async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        defer { screen.close() }
        model.ask(.alert, overSheet: false)
        #expect(await comes { screen.alert != nil })
        screen.patience = .milliseconds(100)
        await #expect(throws: HostedScreen.Failure.missing("Keep", among: ["Delete", "Cancel"])) {
            try await screen.answer("Keep")
        }
        #expect(screen.alert != nil)
        #expect(model.presses.isEmpty)
    }

    @Test("Something counts as gone only beside something that is there")
    func goneNeedsAnAnchor() async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        defer { screen.close() }
        await #expect(throws: Never.self) { try await screen.waitUntilGone("Row of the sheet", beside: "Row") }
        screen.patience = .milliseconds(100)
        await #expect(throws: HostedScreen.Failure.stillThere("Ro")) { try await screen.waitUntilGone("Ro", beside: "Row") }
        await #expect(throws: HostedScreen.Failure.missing("Page 1", among: ["Row"])) {
            try await screen.waitUntilGone("Page 2", beside: "Page 1")
        }
        model.ask(.alert, overSheet: false)
        #expect(await comes { screen.alert != nil })
        await #expect(throws: HostedScreen.Failure.missing("Row", among: screen.labels())) {
            try await screen.waitUntilGone("Row of the sheet", beside: "Row")
        }
    }

    @Test("What goes a moment later is waited for")
    func lateLeaveIsWaitedFor() async throws {
        let model = Model()
        let screen = open(VStack {
            Text("Here")
            LateButton(model: model)
        })
        defer { screen.close() }
        model.isShown = true
        try await screen.waitFor("Go")
        // Runs only once the wait has seen the button and goes on.
        Task { model.isShown = false }
        await #expect(throws: Never.self) { try await screen.waitUntilGone("Go", beside: "Here") }
        #expect(screen.labels() == ["Here"])
    }

    @Test("A screen that could not be read is an issue")
    func unreadScreenIsAnIssue() {
        let empty = open(EmptyView())
        #expect(empty.labels().isEmpty)
        withKnownIssue { empty.close() } matching: { "\($0)".contains("has seen nothing of the screen") }

        let partly = open(VStack {
            Text("Here")
            UnreadableView()
        })
        #expect(partly.labels() == ["Here"])
        withKnownIssue { partly.close() } matching: { "\($0)".contains("The node UnreadableNode has no list") }
    }

    @Test("What is hidden from accessibility is neither read nor pressed, and is once it is shown")
    func hiddenContentIsNotThere() async throws {
        let model = Model()
        let screen = open(HalfHiddenView(model: model), height: 1200)
        defer { screen.close() }
        let names = ["Button", "Button in a scroll view", "Row", "UIKit button", "UIKit button in a scroll view", "Row in a stack"]
        // A page that is not built yet does not give it away either.
        #expect(Set(screen.labels()).isSubset(of: ["Shown"]))
        #expect(await comes { screen.labels() == ["Shown"] })
        screen.patience = .milliseconds(100)
        for name in names {
            await #expect(throws: HostedScreen.Failure.missing(name, among: ["Shown"])) { try await screen.press(name) }
        }
        await #expect(throws: HostedScreen.Failure.missing("Bar", among: [])) { try await screen.pressBarButton("Bar") }
        await #expect(throws: HostedScreen.Failure.missing("Name", among: [])) { try await screen.type("Attic", into: "Name") }
        #expect(model.presses.isEmpty && model.texts["Name"] == "")

        model.isShown = true
        screen.patience = .seconds(10)
        #expect(await comes { Set(screen.labels()).isSuperset(of: names + ["Shown", "Bar"]) }, "\(screen.labels())")
        // Its own view hides it, whatever SwiftUI does.
        #expect(!screen.labels().contains("Hidden by UIKit"))
        try await screen.pressBarButton("Bar")
        try await screen.press("Row in a stack")
        #expect(model.presses == ["Bar", "Row in a stack"])
    }

    @Test("A hidden page that is drawn anew stays hidden, and its button does not stand in for one that is shown")
    func hiddenPageStaysHidden() async throws {
        let model = Model()
        let screen = open(StagedPageView(model: model))
        defer { screen.close() }
        #expect(await comes { screen.labels() == ["Page 1"] })
        model.step = 1
        #expect(await comes { screen.labels().contains("Step 1") })
        #expect(screen.labels() == ["Page 1", "Step 1"])
        model.isShown = true
        #expect(await comes { screen.labels().contains("Opening Page 2…") })
        #expect(screen.labels() == ["Page 1", "Step 1", "Opening Page 2…", "Cancel"])
        try await screen.press("Cancel")
        #expect(model.presses == ["Cancel the opening"])
    }

    @Test("The buttons of a hidden bar are not there, and neither is a hidden button")
    func hiddenBarHasNoButtons() async throws {
        let model = Model()
        let hidden = open(BarView(model: model, isHidden: true))
        defer { hidden.close() }
        try await hidden.waitFor("Delete")
        hidden.patience = .milliseconds(100)
        for label in ["Cancel", "Sort"] {
            await #expect(throws: HostedScreen.Failure.missing(label, among: [])) { try await hidden.pressBarButton(label) }
        }

        let shown = open(BarView(model: model))
        defer { shown.close() }
        let add = try #require(try await shown.waitFor("Add") as? UIBarButtonItem)
        add.isHidden = true
        shown.patience = .milliseconds(100)
        await #expect(throws: HostedScreen.Failure.missing("Add", among: ["Cancel", "Select", "Save", "Sort"])) {
            try await shown.pressBarButton("Add")
        }
        #expect(model.presses.isEmpty)
    }

    @Test("Typed text reaches the search field, and the page stays in front")
    func searchCanBeTyped() async throws {
        let model = Model()
        let screen = open(SearchView(model: model))
        defer { screen.close() }
        let page = screen.front
        try await screen.type("Attic", into: "Search library")
        #expect(await comes { model.texts["Name"] == "Attic" && screen.labels().contains("Found Attic") })
        #expect(screen.front === page)
    }

    @Test("Typed text reaches the field that has the label or the placeholder, after what is there",
          arguments: ["Name", "Server URL", "https://", "Password"])
    func typedTextReachesTheBinding(field: String) async throws {
        let model = Model()
        let screen = open(FormView(model: model))
        defer { screen.close() }
        model.texts = ["Name": "Home", "Server URL": "", "Password": ""]
        #expect(await comes { screen.labels().contains("Server URL") })
        var texts = model.texts
        let name = field == "https://" ? "Server URL" : field
        texts[name]? += " Library"
        try await screen.type(" Library", into: field)
        #expect(model.texts == texts)
        #expect(screen.text(in: field) == texts[name])
    }

    @Test("A button that typing enables can be pressed right after it")
    func typingEnablesAButton() async throws {
        let model = Model()
        let screen = open(FormView(model: model))
        defer { screen.close() }
        try await screen.type("Attic", into: "Name")
        await #expect(throws: Never.self) { try await screen.pressBarButton("Save") }
        #expect(model.presses == ["Save Attic"])
    }

    @Test("A full-screen cover shows its content in front, and can be left and opened again")
    func coverShowsItsContent() async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        defer { screen.close() }
        let below = screen.front
        for _ in 1...2 {
            model.isCoverUp = true
            #expect(await comes { screen.labels() == ["Page 1", "Close"] })
            #expect(screen.front !== below)
            try await screen.press("Close")
            #expect(await comes { screen.front === below && screen.labels().contains("Row") })
            #expect(await comes { model.trail == ["Cover is dismissed"] })
            model.trail = []
        }
    }

    /// The order is that of an app on an iPhone with iOS 26.5. The page hears nothing there either, because SwiftUI
    /// presents a cover as `.overFullScreen`, and UIKit tells who stands below only about `.fullScreen`.
    @Test("A cover and what stands on it come and go as in an app, and the page below hears nothing")
    func coverComesAndGoesAsInAnApp() async throws {
        let model = Model()
        let screen = open(TrailView(model: model))
        defer { screen.close() }
        func expect(_ trail: [String], after step: String, _ change: () -> Void = {}) async {
            change()
            #expect(await comes { model.trail == trail }, "\(step): \(model.trail)")
            model.trail = []
        }
        let coverComes = ["Cover appears", "Cover starts", "Cover's controller will appear", "Cover's controller did appear"]
        await expect(["Page appears", "Page starts", "Page's controller will appear", "Page's controller did appear"], after: "Start")
        await expect(coverComes, after: "Cover") { model.isCoverUp = true }
        await expect(["Top appears", "Top starts"], after: "Top") { model.isTopUp = true }
        await expect(["Top is dismissed", "Top disappears", "Top is cancelled"], after: "Top goes") { model.isTopUp = false }
        await expect(["Top appears", "Top starts"], after: "Top again") { model.isTopUp = true }
        await expect(
            [
                "Cover's controller will disappear", "Top is dismissed", "Cover is dismissed", "Cover's controller did disappear",
                "Cover disappears", "Top disappears", "Cover is cancelled", "Top is cancelled",
            ],
            after: "Both go"
        ) { model.isCoverUp = false }
        model.isTopUp = false
        #expect(await comes { screen.labels().contains("Page") })
        await expect(coverComes, after: "Cover again") { model.isCoverUp = true }
    }

    @Test("A controller can present as soon as it appears, and go")
    func appearingControllerCanPresent() {
        let screen = open(Text("Here"))
        defer { screen.close() }
        let (page, first, second) = (screen.front, EagerController(), EagerController())
        first.onAppear = { $0.present(second, animated: true) }
        page.present(first, animated: true)
        #expect(screen.front === second)
        #expect(first.presentedViewController === second && second.presentingViewController === first)
        #expect(second.view.window?.isKeyWindow == true)
        first.dismiss(animated: true)
        #expect(screen.front === first)

        second.onAppear = { $0.dismiss(animated: true) }
        first.present(second, animated: true)
        #expect(screen.front === first)
        #expect(second.presentingViewController == nil)
    }

    @Test("A controller that goes takes nothing else with it, and presents nothing")
    func leavingControllerPresentsNothing() {
        let screen = open(Text("Here"))
        defer { screen.close() }
        let (page, first, second) = (screen.front, UIViewController(), EagerController())
        page.present(first, animated: true)
        first.present(second, animated: true)
        var completions = 0
        second.onDisappear = { $0.dismiss(animated: true) { completions += 1 } }
        second.dismiss(animated: true) { completions += 1 }
        #expect(screen.front === first)
        #expect(completions == 2)

        second.onDisappear = { leaving in withKnownIssue { leaving.present(UIViewController(), animated: true) } }
        first.present(second, animated: true)
        second.dismiss(animated: true)
        #expect(screen.front === first)
    }

    @Test("A second sheet where one is up is an issue, as UIKit refuses it, and the first goes with the screen")
    func secondSheetIsRefused() {
        let screen = open(Text("Here"))
        defer { screen.close() }
        let (page, first, second) = (screen.front, UIViewController(), UIViewController())
        page.present(first, animated: true)
        #expect(screen.front === first)
        withKnownIssue { page.present(second, animated: true) }
        #expect(screen.front === first)
        let sheet = first.view.window
        #expect(sheet?.isHidden == false)
        screen.close()
        #expect(sheet?.isHidden == true)
    }

    @Test("The window of another test still presents and dismisses by UIKit")
    func otherWindowsAreLeftAlone() {
        let screen = open(Text("Here"))
        defer { screen.close() }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let (page, sheet) = (UIViewController(), UIViewController())
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        // With nothing up UIKit has only the completion to call.
        var isDismissed = false
        page.dismiss(animated: false) { isDismissed = true }
        #expect(isDismissed)
        page.present(sheet, animated: false)
        #expect(page.presentedViewController === sheet)
        #expect(sheet.presentingViewController === page)
        #expect(screen.front !== sheet)
    }

    @Test("A closed screen leaves no window behind, and neither does any test of this suite before")
    func closedScreenIsGone() async throws {
        let model = Model()
        let screen = open(PresentingView(model: model))
        let page = try #require(screen.front.view.window)
        model.isSheetUp = true
        try await screen.waitFor("Row of the sheet")
        let sheet = try #require(screen.front.view.window)
        model.ask(.alert, overSheet: true)
        #expect(await comes { screen.alert != nil })
        #expect(page !== sheet && !page.isHidden && !sheet.isHidden)
        screen.close()
        #expect(page.isHidden && page.rootViewController == nil)
        #expect(sheet.isHidden)
        let windows = WindowSeen.all.allObjects
        let left = windows.filter { !$0.isHidden }
        #expect(windows.contains(page) && windows.contains(sheet) && left.isEmpty)
    }

    // MARK: -

    enum Place: CaseIterable { case list, scrollView, sheet }

    enum Question: String, CaseIterable { case alert = "Delete it?", dialog = "Delete them?" }

    private func open(_ root: some View, height: CGFloat = 874) -> HostedScreen {
        let screen = HostedScreen(root, size: CGSize(width: 402, height: height))
        WindowSeen.all.add(screen.front.view.window)
        return screen
    }
}

@Observable
@MainActor
private final class Model {
    var presses: [String] = []
    var texts = ["Name": "", "Server URL": "", "Password": ""]
    var isSheetUp = false
    var isCoverUp = false
    var isTopUp = false
    var isReady = false
    var isShown = false
    var step = 0
    /// What came and went, in order.
    var trail: [String] = []
    var questionBelow: HostedScreenTests.Question?
    var questionOnSheet: HostedScreenTests.Question?

    var isAsking: Bool { questionBelow != nil || questionOnSheet != nil }

    func ask(_ question: HostedScreenTests.Question, overSheet: Bool) {
        if overSheet { questionOnSheet = question } else { questionBelow = question }
    }
}

private struct ButtonsView: View {
    let model: Model
    let place: HostedScreenTests.Place

    var body: some View {
        switch place {
        case .list: List { button }
        case .scrollView: ScrollView { LazyVStack { button } }
        case .sheet: Text("Below").sheet(isPresented: .constant(true)) { button.background(WindowSeen()) }
        }
    }

    private var button: some View { Button("Open") { model.presses.append("Open") } }
}

private struct BarView: View {
    let model: Model
    var isHidden = false

    var body: some View {
        NavigationStack {
            List {
                Button("Select") { model.presses.append("Select in the list") }
                Button("Delete") { model.presses.append("Delete") }.disabled(true)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { button("Cancel") }
                ToolbarItem(placement: .topBarTrailing) { button("Select") }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.presses.append("Add in the bar") } label: { Label("Add", systemImage: "plus") }
                }
                ToolbarItem(placement: .topBarTrailing) { button("Save").disabled(true) }
                ToolbarItem(placement: .bottomBar) { button("Sort") }
            }
            .toolbar(isHidden ? .hidden : .automatic, for: .navigationBar, .bottomBar)
        }
    }

    private func button(_ label: String) -> some View {
        Button(label) { model.presses.append("\(label) in the bar") }
    }
}

private struct LateButton: View {
    let model: Model

    var body: some View {
        if model.isShown {
            Button("Go") { model.presses.append("Go") }.disabled(!model.isReady)
        }
    }
}

private struct FormView: View {
    let model: Model

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: text("Name"))
                TextField("Address", text: text("Server URL"), prompt: Text(verbatim: "https://example.com"))
                    .accessibilityLabel("Server URL")
                SecureField("Password", text: text("Password"))
            }
            .toolbar {
                Button("Save") { model.presses.append("Save \(model.texts["Name"] ?? "")") }
                    .disabled(model.texts["Name"]?.isEmpty != false)
            }
        }
    }

    private func text(_ field: String) -> Binding<String> {
        Binding { model.texts[field] ?? "" } set: { model.texts[field] = $0 }
    }
}

private struct PresentingView: View {
    @Bindable var model: Model

    var body: some View {
        Questions(model: model, question: $model.questionBelow) {
            List { Button("Row") { model.presses.append("Row") } }
        }
        .sheet(isPresented: $model.isSheetUp) {
            model.trail.append("Sheet is dismissed")
        } content: {
            Questions(model: model, question: $model.questionOnSheet) { SheetView(model: model) }
                .background(WindowSeen())
        }
        .fullScreenCover(isPresented: $model.isCoverUp) {
            model.trail.append("Cover is dismissed")
        } content: {
            VStack {
                Text("Page 1")
                Button("Close") { model.isCoverUp = false }
            }
            .background(WindowSeen())
        }
    }
}

/// Keeps the windows that it has stood in.
private struct WindowSeen: UIViewRepresentable {
    static let all = NSHashTable<UIWindow>.weakObjects()

    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ view: UIView, context: Context) {}

    private final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            WindowSeen.all.add(window)
        }
    }
}

/// A page, a cover and a cover on that, each of which notes what it is told.
private struct TrailView: View {
    @Bindable var model: Model

    var body: some View {
        noted("Page")
            .fullScreenCover(isPresented: $model.isCoverUp) {
                model.trail.append("Cover is dismissed")
            } content: {
                noted("Cover")
                    .fullScreenCover(isPresented: $model.isTopUp) {
                        model.trail.append("Top is dismissed")
                    } content: {
                        Text("Top").modifier(Noted(name: "Top", model: model))
                    }
            }
    }

    private func noted(_ name: String) -> some View {
        VStack {
            Text(name)
            NotedController(name: name, model: model)
        }
        .modifier(Noted(name: name, model: model))
    }

    private struct Noted: ViewModifier {
        let name: String
        let model: Model

        func body(content: Self.Content) -> some View {
            content
                .background(WindowSeen())
                .onAppear { model.trail.append("\(name) appears") }
                .onDisappear { model.trail.append("\(name) disappears") }
                .task {
                    model.trail.append("\(name) starts")
                    while !Task.isCancelled { try? await Task.sleep(for: .seconds(60)) }
                    model.trail.append("\(name) is cancelled")
                }
        }
    }

    private struct NotedController: UIViewControllerRepresentable {
        let name: String
        let model: Model

        func makeUIViewController(context: Context) -> UIViewController {
            let controller = EagerController()
            controller.onChange = { model.trail.append("\(name)'s controller \($0)") }
            return controller
        }

        func updateUIViewController(_ controller: UIViewController, context: Context) {}
    }
}

private final class EagerController: UIViewController {
    var onAppear: ((UIViewController) -> Void)?
    var onDisappear: ((UIViewController) -> Void)?
    var onChange: ((String) -> Void)?

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        onChange?("will appear")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        WindowSeen.all.add(view.window)
        onChange?("did appear")
        onAppear?(self)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        onChange?("will disappear")
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onChange?("did disappear")
        onDisappear?(self)
    }
}

/// All kinds of content that SwiftUI hides in different ways, as the reader hides a volume that it has made ready.
private struct HalfHiddenView: View {
    @Bindable var model: Model

    var body: some View {
        ZStack {
            VStack {
                button("Button")
                ScrollView {
                    button("Button in a scroll view")
                    UIKitButton(name: "UIKit button in a scroll view")
                }
                List { button("Row") }
                TextField("Name", text: Binding { model.texts["Name"] ?? "" } set: { model.texts["Name"] = $0 })
                UIKitButton(name: "UIKit button").frame(height: 40)
                NavigationStack {
                    List { button("Row in a stack") }.toolbar { ToolbarItem { button("Bar") } }
                }
            }
            .accessibilityHidden(!model.isShown)
            VStack {
                Text("Shown")
                UIKitButton(name: "Hidden by UIKit", isHidden: true).frame(height: 40)
            }
        }
    }

    private func button(_ label: String) -> some View { Button(label) { model.presses.append(label) } }

    private struct UIKitButton: UIViewRepresentable {
        let name: String
        var isHidden = false

        func makeUIView(context: Context) -> UIView {
            let button = UIButton(type: .system)
            button.setTitle(name, for: .normal)
            // A control of UIKit's does not say so by itself in a test without an app.
            button.isAccessibilityElement = true
            button.accessibilityLabel = name
            let box = UIStackView(arrangedSubviews: [button])
            box.accessibilityElementsHidden = isHidden
            return box
        }

        func updateUIView(_ view: UIView, context: Context) {}
    }
}

/// Hides a page that still loads, as the reader does while it makes the next volume ready, and draws it anew at each step.
private struct StagedPageView: View {
    let model: Model

    var body: some View {
        ZStack {
            Text("Page 1").zIndex(1)
            LoadingPage(step: model.step) { model.presses.append("Cancel the loading") }
                .accessibilityHidden(true)
            VStack {
                if model.step > 0 { Text("Step \(model.step)") }
                if model.isShown {
                    Text("Opening Page 2…")
                    Button("Cancel") { model.presses.append("Cancel the opening") }
                }
            }
            .zIndex(2)
        }
    }

    private struct LoadingPage: View {
        let step: Int
        let onCancel: () -> Void

        var body: some View {
            VStack {
                Text("Loading Page 2…")
                Button("Cancel") { onCancel() }
            }
        }
    }
}

private struct SearchView: View {
    @Bindable var model: Model
    @State private var text = ""

    var body: some View {
        NavigationStack {
            List { Text("Found \(text)") }
                .searchable(text: $text, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search library")
                .onChange(of: text) { model.texts["Name"] = text }
        }
    }
}

/// Holds a node that keeps its content where the helper does not look.
private struct UnreadableView: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.automationElements = [UnreadableNode()]
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

private final class UnreadableNode: NSObject {}

private struct SheetView: View {
    let model: Model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List { Text("Row of the sheet") }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") {
                            model.presses.append("Done")
                            dismiss()
                        }
                    }
                }
        }
    }
}

private struct Questions<Page: View>: View {
    let model: Model
    @Binding var question: HostedScreenTests.Question?
    @ViewBuilder let page: Page

    var body: some View {
        page
            .alert(HostedScreenTests.Question.alert.rawValue, isPresented: isUp(.alert)) { buttons } message: { message }
            .confirmationDialog(
                HostedScreenTests.Question.dialog.rawValue, isPresented: isUp(.dialog), titleVisibility: .visible
            ) { buttons } message: { message }
    }

    @ViewBuilder private var buttons: some View {
        Button("Delete", role: .destructive) { model.presses.append("Delete") }
        Button("Cancel", role: .cancel) { model.presses.append("Cancel") }
    }

    private var message: some View { Text("It cannot be undone") }

    private func isUp(_ own: HostedScreenTests.Question) -> Binding<Bool> {
        Binding { question == own } set: { if !$0, question == own { question = nil } }
    }
}
#endif
