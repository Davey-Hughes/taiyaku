#if canImport(UIKit)
import Testing
import UIKit

/// Has SwiftUI build its accessibility tree, as it does for VoiceOver or a UI test. No public call asks for it.
@MainActor
public struct AccessibilityAutomation {
    private typealias Get = @convention(c) () -> Int32
    private typealias Set = @convention(c) (Int32) -> Void

    /// Tests of several suites can need the tree at once. The first turns it on, and the last puts the switch back.
    private static var users = 0
    private static var before: Int32 = 0

    private let set: Set

    public init() throws {
        let library = try #require(dlopen("/usr/lib/libAccessibility.dylib", RTLD_NOW))
        let get = try unsafeBitCast(#require(dlsym(library, "_AXSAutomationEnabled")), to: Get.self)
        set = try unsafeBitCast(#require(dlsym(library, "_AXSSetAutomationEnabled")), to: Set.self)
        if Self.users == 0 {
            Self.before = get()
        }
        Self.users += 1
        set(1)
    }

    /// The switch belongs to the simulator, and outlives the test.
    public func end() {
        Self.users -= 1
        if Self.users == 0 {
            set(Self.before)
        }
    }

    /// The elements that VoiceOver can reach from `object`.
    public static func elements(in object: NSObject) -> [NSObject] {
        guard !object.isAccessibilityElement else { return [object] }
        let children = object.accessibilityElements ?? (object as? UIView)?.subviews ?? []
        return children.compactMap { $0 as? NSObject }.flatMap(elements)
    }
}
#elseif canImport(AppKit)
import AppKit

/// Has SwiftUI build its accessibility tree, as VoiceOver asks an app to. No public call asks for it.
@MainActor
public struct AccessibilityAutomation {
    /// Tests of several suites can need the tree at once. The first turns it on, and the last turns it off.
    private static var users = 0

    public init() {
        if Self.users == 0 {
            Self.buildTree(true)
        }
        Self.users += 1
    }

    /// The switch belongs to the process, and outlives the test.
    public func end() {
        Self.users -= 1
        if Self.users == 0 {
            Self.buildTree(false)
        }
    }

    private static func buildTree(_ isOn: Bool) {
        NSApplication.shared.perform(
            NSSelectorFromString("accessibilitySetValue:forAttribute:"),
            with: NSNumber(value: isOn), with: "AXEnhancedUserInterface" as NSString
        )
    }
}
#endif
