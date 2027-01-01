#if canImport(UIKit)
import SwiftUI
import Testing
import UIKit

/// A SwiftUI screen in a window of its own, worked by the words on it, as a person works it.
///
/// A control may take a moment to appear or to be enabled. What does not come within `patience` is an error, and so is
/// a control that does not respond. A list makes only the rows that fit, so more of them take a higher `size`.
/// Close the screen when the test ends, also when it fails.
///
/// Sheets, covers and alerts do not go through UIKit here (see `Presentations`). So a test must not conclude
/// - that something is gone because `labels()` lacks it: a page that is not built yet lacks everything, and with an alert
///   up only the alert is read. `waitUntilGone` asks for something that must be there as well.
/// - that a control of UIKit's is missing: a `UIButton` or a `UILabel` is among the labels only if the app itself makes it
///   an accessibility element with a label.
/// - that a sheet has the right height, can be swiped away or moves well: there are no detents, gestures or animations.
/// - that a sheet that goes and one that comes do not clash: each comes and goes at once.
/// - that a controller below is told what covers it. In an app on an iPhone with iOS 26.5 the page below a
///   `fullScreenCover` hears nothing either: no `onDisappear`, no `onAppear` after it, and its tasks go on. But UIKit
///   tells the controller below one that is presented as `.fullScreen`, and this does not.
/// - that a search can be cancelled or cleared: `type` finds a `.searchable` field by its prompt, but the field's own
///   buttons are not among the labels.
@MainActor
public final class HostedScreen {
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case missing(String, among: [String])
        case disabled(String)
        case notTaken(String)
        case stillThere(String)

        public var description: String {
            switch self {
            case let .missing(label, seen): "There is no \"\(label)\" among \(seen)"
            case let .disabled(label): "\"\(label)\" is disabled"
            case let .notTaken(label): "\"\(label)\" does not respond"
            case let .stillThere(label): "\"\(label)\" is still there"
            }
        }
    }

    /// How long to look for something before it counts as missing or disabled.
    public var patience: Duration = .seconds(10)

    private let window: UIWindow
    private let root: UIViewController
    private let presentations: Presentations
    private var automation: AccessibilityAutomation?
    /// The kinds of SwiftUI's nodes that could not be read.
    private var unreadNodes = Set<String>()
    private var hasAskedForElements = false
    private var hasReadTree = false

    public init(_ root: some View, size: CGSize = CGSize(width: 402, height: 874)) {
        // It records an issue itself when it cannot.
        automation = try? AccessibilityAutomation()
        window = UIWindow(frame: CGRect(origin: .zero, size: size))
        self.root = UIHostingController(rootView: root)
        window.rootViewController = self.root
        presentations = Presentations(over: window)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    /// Records an issue when SwiftUI's accessibility tree could not be read, because another SwiftUI can keep it elsewhere,
    /// and what a test does not want to see is not in an empty tree.
    public func close() {
        if hasAskedForElements, !hasReadTree {
            Issue.record("SwiftUI's accessibility nodes gave no elements, so this test has seen nothing of the screen")
        }
        for name in unreadNodes.sorted() {
            Issue.record("The node \(name) has no list \"children\" to read, so this test does not see what is in it")
        }
        hasAskedForElements = false
        unreadNodes = []
        presentations.end()
        window.isHidden = true
        window.rootViewController = nil
        automation?.end()
        automation = nil
    }

    /// The controller on top: the last sheet, cover or alert that is up, or else the screen itself.
    public var front: UIViewController {
        presentations.front ?? root
    }

    /// What VoiceOver can read in front, the contents of scroll views included. Of an alert: its title, its message and
    /// its buttons.
    public func labels() -> [String] {
        // The labels of an alert are not in a window, so it is read from its controller.
        guard let alert else { return elements().compactMap(\.accessibilityLabel) }
        return [alert.title, alert.message].compactMap { $0 } + alert.actions.compactMap(\.title)
    }

    /// The first element in front with this label, or else the first whose label starts with it. An alert has none: it is
    /// read by `alert` and worked by `answer`.
    public func element(_ label: String) -> NSObject? {
        matches(label, among: elements()).first
    }

    @discardableResult
    public func waitFor(_ label: String) async throws -> NSObject {
        try await find { element(label).map { .success($0) } ?? .failure(.missing(label, among: labels())) }
    }

    /// Waits until nothing in front has a label that is or starts with `label`, while `anchor` is there. Both are looked
    /// for in the same reading, since a page that is not built yet, or is not in front, lacks everything.
    public func waitUntilGone(_ label: String, beside anchor: String) async throws {
        try await find { () -> Result<Void, Failure> in
            let labels = labels()
            guard labels.contains(where: { $0.hasPrefix(anchor) }) else { return .failure(.missing(anchor, among: labels)) }
            return labels.contains { $0.hasPrefix(label) } ? .failure(.stillThere(label)) : .success(())
        }
    }

    /// Presses what `element` finds, but rather a button than a text with the same words.
    public func press(_ label: String) async throws {
        try await press(label, among: elements)
    }

    /// Presses a button of the navigation bar or the toolbar, and nothing else that has its label.
    public func pressBarButton(_ label: String) async throws {
        try await press(label) { barButtons(in: read().views) }
    }

    /// Types at the end of the field, which is known by its label or its placeholder.
    public func type(_ text: String, into label: String) async throws {
        let field = try await find { () -> Result<UITextField, Failure> in
            let fields = fields()
            guard let field = field(label, among: fields) else {
                return .failure(.missing(label, among: fields.flatMap(\.names)))
            }
            return field.isEnabled ? .success(field) : .failure(.disabled(label))
        }
        guard field.becomeFirstResponder() else { throw Failure.notTaken(label) }
        field.insertText(text)
        // A control sends its actions through the app, and a package's tests have none.
        var isHeard = false
        for target in field.allTargets {
            for action in field.actions(forTarget: target.base, forControlEvent: .editingChanged) ?? [] {
                _ = (target.base as? NSObject)?.perform(NSSelectorFromString(action), with: field)
                isHeard = true
            }
        }
        guard isHeard else { throw Failure.notTaken(label) }
    }

    /// What is in the field that `type` would type into, a password included. It is `nil` when there is no such field.
    public func text(in label: String) -> String? {
        field(label, among: fields())?.text
    }

    /// The alert or confirmation dialog in front.
    public var alert: UIAlertController? { front as? UIAlertController }

    /// Takes the alert down and then does what its button does, in the order that UIKit has for a tap.
    public func answer(_ button: String) async throws {
        let (alert, action) = try await find { () -> Result<(UIAlertController, UIAlertAction), Failure> in
            guard let alert else { return .failure(.missing(button, among: labels())) }
            guard let action = alert.actions.first(where: { $0.title == button }) else {
                return .failure(.missing(button, among: alert.actions.compactMap(\.title)))
            }
            return action.isEnabled ? .success((alert, action)) : .failure(.disabled(button))
        }
        // UIKit runs an action for a touch alone, and offers no call for it.
        typealias Handler = @convention(block) (UIAlertAction) -> Void
        let handler = action.value(forKey: "handler").map { unsafeBitCast($0 as AnyObject, to: Handler.self) }
        alert.dismiss(animated: false)
        handler?(action)
        // SwiftUI takes back what brought the alert up in the main queue's next turn. A change before that would bring the
        // alert up again.
        await withCheckedContinuation { turn in DispatchQueue.main.async { turn.resume() } }
    }

    /// Looks until it finds, and throws what was wrong the last time when `patience` is over.
    private func find<Found>(_ look: () -> Result<Found, Failure>) async throws -> Found {
        let deadline = ContinuousClock.now + patience
        while true {
            window.layoutIfNeeded()
            let result = look()
            if case let .success(found) = result { return found }
            guard ContinuousClock.now < deadline else { return try result.get() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func press(_ label: String, among controls: () -> [NSObject]) async throws {
        let control = try await find { () -> Result<NSObject, Failure> in
            let matches = matches(label, among: controls())
            guard let control = matches.first(where: { $0.accessibilityTraits.contains(.button) }) ?? matches.first else {
                return .failure(.missing(label, among: alert == nil ? controls().compactMap(\.accessibilityLabel) : labels()))
            }
            let isEnabled = (control as? UIBarButtonItem)?.isEnabled ?? !control.accessibilityTraits.contains(.notEnabled)
            return isEnabled ? .success(control) : .failure(.disabled(label))
        }
        guard activate(control) else { throw Failure.notTaken(label) }
    }

    private func activate(_ control: NSObject) -> Bool {
        guard let item = control as? UIBarButtonItem else { return control.accessibilityActivate() }
        guard let target = item.target as? NSObject, let action = item.action else { return false }
        _ = target.perform(action, with: item)
        return true
    }

    private func matches(_ label: String, among elements: [NSObject]) -> [NSObject] {
        let exact = elements.filter { $0.accessibilityLabel == label }
        return exact.isEmpty ? elements.filter { $0.accessibilityLabel?.hasPrefix(label) == true } : exact
    }

    private func field(_ label: String, among fields: [(view: UITextField, names: [String])]) -> UITextField? {
        (fields.first { $0.names.contains(label) } ?? fields.first { $0.names.contains { $0.hasPrefix(label) } })?.view
    }

    /// The text fields in front. SwiftUI gives a field's label to the node that stands in the field's place, and only the
    /// placeholder to the field.
    private func fields() -> [(view: UITextField, names: [String])] {
        let (views, elements) = read()
        let nodes = elements.filter { $0.accessibilityLabel != nil }
        return views.compactMap { $0 as? UITextField }.map { field in
            let frame = field.convert(field.bounds, to: nil)
            let label = nodes.first {
                $0.accessibilityFrame.insetBy(dx: -1, dy: -1).contains(frame) && $0.accessibilityFrame.height < frame.height + 2
            }?.accessibilityLabel
            return (field, [label, field.placeholder].compactMap { $0 })
        }
    }

    private func elements() -> [NSObject] {
        let (views, onPage) = read()
        // UIKit draws a button that is only a symbol, and names it nowhere but in its item.
        let labels = Set(onPage.compactMap(\.accessibilityLabel))
        return onPage + barButtons(in: views).filter { !labels.contains($0.accessibilityLabel ?? "") }
    }

    /// The views and elements in front that VoiceOver can reach.
    ///
    /// SwiftUI's nodes are read by the lists that they hold themselves. To UIKit the node of a `ScrollView` names a view in
    /// place of its content, and in a test without an app that view names nothing.
    private func read() -> (views: [UIView], elements: [NSObject]) {
        var views: [UIView] = []
        var elements: [NSObject] = []

        /// Adds what is in the node, and the views that the nodes name to UIKit. Without a tree of SwiftUI's there are none.
        func visit(_ node: NSObject, named: inout [UIView]?) {
            // The node of a lazy stack has its list from a superclass.
            let mirrors = sequence(first: Mirror(reflecting: node), next: \.superclassMirror)
            let children = mirrors.lazy.compactMap { $0.descendant("children") as? [NSObject] }.first
            if let children {
                hasReadTree = hasReadTree || !children.isEmpty
                named = (named ?? []) + (node.accessibilityElements ?? []).compactMap { $0 as? UIView }
            }
            // What is in a hidden node is hidden with it, but is not always marked: once a hidden button is drawn anew, its
            // text is a node of its own that says nothing of it.
            guard !node.accessibilityElementsHidden else { return }
            if node.isAccessibilityElement {
                elements.append(node)
            } else if let children {
                for child in children { visit(child, named: &named) }
            } else if !(node is UIView) {
                // A view is visited by itself.
                unreadNodes.insert("\(Swift.type(of: node))")
            }
        }

        /// `named` holds what the tree names in which SwiftUI has placed the view.
        func visit(_ view: UIView, named: [UIView]?) {
            guard !view.isHidden, view.alpha >= 0.01, !view.accessibilityElementsHidden else { return }
            var named = named
            // SwiftUI does not mark a list, a stack or a view of UIKit's that is hidden from accessibility. Its tree just
            // does not name what stands in the host.
            if let inTree = named, "\(Swift.type(of: view))".contains("PlatformViewHost") {
                guard inTree.contains(where: { $0.isDescendant(of: view) }) else { return }
                named = nil
            }
            views.append(view)
            if view.isAccessibilityElement { elements.append(view) }
            var ownNamed: [UIView]?
            for node in view.automationElements ?? [] {
                if let node = node as? NSObject { visit(node, named: &ownNamed) }
            }
            for subview in view.subviews { visit(subview, named: ownNamed ?? named) }
        }

        window.layoutIfNeeded()
        hasAskedForElements = true
        visit(front.view, named: nil)
        var seen = Set<ObjectIdentifier>()
        return (views, elements.filter { seen.insert(ObjectIdentifier($0)).inserted })
    }

    private func barButtons(in views: [UIView]) -> [NSObject] {
        func navigations(in controller: UIViewController) -> [UINavigationController] {
            guard let view = controller.viewIfLoaded, view.window != nil else { return [] }
            let own = (controller as? UINavigationController).flatMap { views.contains(view) ? $0 : nil }
            return (own.map { [$0] } ?? []) + controller.children.flatMap(navigations)
        }
        return navigations(in: front).flatMap { navigation -> [UIBarButtonItem] in
            guard let page = navigation.topViewController else { return [] }
            let groups = page.navigationItem.leadingItemGroups + page.navigationItem.trailingItemGroups
            let inBar = navigation.isNavigationBarHidden ? [] : groups.flatMap(\.barButtonItems)
            let inToolbar = navigation.isToolbarHidden ? [] : page.toolbarItems ?? []
            return (inBar + inToolbar).filter { !$0.isHidden }
        }
    }
}

/// What a hosted screen presents. In a test without an app UIKit does not finish a presentation: the controller stays on
/// its way, its view does not get into the window, and the completion is not called. So the sheets, covers and alerts of
/// a hosted screen do not go to UIKit. Each stands in a window of its own, above the last one.
@MainActor
private final class Presentations {
    private struct Presented {
        let controller: UIViewController
        /// An alert has none. Its words and actions are read from the controller.
        let window: UIWindow?
    }

    private static let all = NSHashTable<Presentations>.weakObjects()
    private let base: UIWindow
    private var stack: [Presented] = []
    /// SwiftUI asks a controller that goes whether it is dismissed, and presents nothing in its place before it is.
    private var leaving: [UIViewController] = []

    static func isLeaving(_ controller: UIViewController) -> Bool {
        all.allObjects.contains { $0.leaving.contains { $0 === controller } }
    }

    init(over base: UIWindow) {
        _ = Self.exchange
        self.base = base
        Self.all.add(self)
    }

    var front: UIViewController? { stack.last?.controller }

    func end() {
        takeDown(from: 0)
        Self.all.remove(self)
    }

    /// The presentations that this controller is part of, and how many of them it stands on.
    static func containing(_ controller: UIViewController) -> (Presentations, level: Int)? {
        let top = top(of: controller)
        for presentations in all.allObjects {
            if presentations.base.rootViewController === top { return (presentations, 0) }
            if let index = presentations.stack.firstIndex(where: { $0.controller === top }) { return (presentations, index + 1) }
        }
        return nil
    }

    static func top(of controller: UIViewController) -> UIViewController {
        controller.parent.map(top) ?? controller
    }

    /// The controller that stands on so many others, the screen itself being on none.
    func controller(at level: Int) -> UIViewController? {
        level == 0 ? base.rootViewController : level <= stack.count ? stack[level - 1].controller : nil
    }

    func present(_ controller: UIViewController, at level: Int, completion: (() -> Void)?) {
        guard level == stack.count else {
            // UIKit refuses it too, but only the log says so.
            Issue.record("\(type(of: controller)) is presented where \(stack[level].controller) is still up")
            return
        }
        // It is known before it appears, since it can present or go as soon as it does.
        if controller is UIAlertController {
            stack.append(Presented(controller: controller, window: nil))
            // Without a window it has to be told, and SwiftUI waits to hear that it came and went.
            controller.beginAppearanceTransition(true, animated: false)
            controller.endAppearanceTransition()
        } else {
            let window = UIWindow(frame: base.frame)
            stack.append(Presented(controller: controller, window: window))
            window.windowLevel = base.windowLevel + CGFloat(level + 1)
            window.rootViewController = controller
            window.isHidden = false
            makeFrontKey()
        }
        completion?()
    }

    /// As UIKit does it: what stands on the controller goes, or else the controller itself.
    func dismiss(at level: Int, completion: (() -> Void)?) {
        takeDown(from: level < stack.count ? level : max(level - 1, 0))
        makeFrontKey()
        completion?()
    }

    private func makeFrontKey() {
        (stack.last { $0.window != nil }?.window ?? base).makeKey()
    }

    /// In the order of an app: a controller hears that it goes, and with that SwiftUI calls `onDismiss`, before its view
    /// leaves the window and `onDisappear` is called. Here its `presentingViewController` is nil from the start of this.
    private func takeDown(from level: Int) {
        guard level < stack.count else { return }
        let gone = Array(stack[level...])
        stack.removeSubrange(level...)
        leaving += gone.map(\.controller)
        for presented in gone { presented.controller.beginAppearanceTransition(false, animated: false) }
        for presented in gone.reversed() { presented.controller.endAppearanceTransition() }
        // The window keeps its controller, which would hear a second time that it goes if it were taken out.
        for presented in gone { presented.window?.isHidden = true }
        leaving.removeAll { left in gone.contains { $0.controller === left } }
    }

    private static let exchange: Void = {
        for (original, replacement) in [
            (#selector(UIViewController.present(_:animated:completion:)), #selector(UIViewController.hostedPresent(_:animated:completion:))),
            (#selector(UIViewController.dismiss(animated:completion:)), #selector(UIViewController.hostedDismiss(animated:completion:))),
            (#selector(getter: UIViewController.presentedViewController), #selector(getter: UIViewController.hostedPresented)),
            (#selector(getter: UIViewController.presentingViewController), #selector(getter: UIViewController.hostedPresenting)),
            (#selector(getter: UIViewController.isBeingDismissed), #selector(getter: UIViewController.hostedIsBeingDismissed)),
        ] {
            guard let first = class_getInstanceMethod(UIViewController.self, original),
                  let second = class_getInstanceMethod(UIViewController.self, replacement)
            else { preconditionFailure("UIViewController has no \(original)") }
            method_exchangeImplementations(first, second)
        }
    }()
}

extension UIViewController {
    // Once exchanged, each of the two names calls UIKit's own method.
    @objc fileprivate func hostedPresent(_ controller: UIViewController, animated: Bool, completion: (() -> Void)?) {
        if Presentations.isLeaving(Presentations.top(of: self)) {
            Issue.record("\(Swift.type(of: controller)) is presented by \(self), which is on its way out")
        } else if let (presentations, level) = Presentations.containing(self) {
            presentations.present(controller, at: level, completion: completion)
        } else {
            hostedPresent(controller, animated: animated, completion: completion)
        }
    }

    @objc fileprivate func hostedDismiss(animated: Bool, completion: (() -> Void)?) {
        if Presentations.isLeaving(Presentations.top(of: self)) {
            completion?()
        } else if let (presentations, level) = Presentations.containing(self) {
            presentations.dismiss(at: level, completion: completion)
        } else {
            hostedDismiss(animated: animated, completion: completion)
        }
    }

    // SwiftUI takes down a cover that has something on it only if the two are known to stand on each other.
    @objc fileprivate var hostedPresented: UIViewController? {
        guard let (presentations, level) = Presentations.containing(self) else { return self.hostedPresented }
        return presentations.controller(at: level + 1)
    }

    @objc fileprivate var hostedPresenting: UIViewController? {
        guard let (presentations, level) = Presentations.containing(self) else { return self.hostedPresenting }
        return level == 0 ? nil : presentations.controller(at: level - 1)
    }

    @objc fileprivate var hostedIsBeingDismissed: Bool {
        Presentations.isLeaving(self) || self.hostedIsBeingDismissed
    }
}
#endif
