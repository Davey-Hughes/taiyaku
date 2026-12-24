#if canImport(UIKit)
import CoreModels
import Storage
import SwiftUI
import Testing
import UIKit
@testable import AppUI

/// The end of a pull. The package's test windows run no scroll animation, so these look at where a list is sent.
@MainActor
struct PullReturnTests {
    @Test("A list that a change of height left below its top is sent back to it")
    func changeOfHeightBeginsTheWayBack() {
        let list = PulledList()
        defer { list.close() }
        list.contentSize.height += 1
        #expect(list.targets == [-100])
    }

    @Test("The same height set again does not begin the way back anew")
    func sameHeightChangesNothing() {
        let list = PulledList()
        defer { list.close() }
        let size = list.contentSize
        list.contentSize = size
        #expect(list.targets.isEmpty)
    }

    @Test("A list at its top or further down stays there when its height changes", arguments: [-100, 250] as [CGFloat])
    func listInPlaceStays(offset: CGFloat) {
        let list = PulledList()
        defer { list.close() }
        list.contentOffset.y = offset
        list.contentSize.height += 1
        #expect(list.targets.isEmpty)
    }

    @Test("A list that a finger holds or that still swings is left alone", arguments: PulledList.Motion.allCases)
    func movingListIsLeftAlone(motion: PulledList.Motion) {
        let list = PulledList()
        defer { list.close() }
        list.motion = motion
        list.contentSize.height += 1
        #expect(list.targets.isEmpty)
    }

    @Test("The Library's list has it")
    func libraryListReturns() async throws {
        let defaults = EphemeralUserDefaults()
        let environment = try AppEnvironment(database: .inMemory(), userDefaults: defaults.defaults)
        await environment.storedPathRewrite?.value
        try environment.catalogStore.upsertSources([Source(id: "local", kind: .local, name: "On this device")])
        try environment.catalogStore.upsertCatalog(
            sourceID: "local",
            series: [Series(id: "a", sourceID: "local", title: "A", volumeCount: 1, unreadCount: 1)],
            volumes: [Volume(id: "a1", sourceID: "local", seriesID: "a", title: "A 1", editions: [])]
        )
        environment.reloadFromStore()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { LibraryView() }.environment(environment)
        )
        window.isHidden = false
        window.layoutIfNeeded()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let watcher = try #require(Self.first(PullReturn.Watcher.self, in: window))
        #expect(watcher.enclosingScrollView?.refreshControl != nil)
    }

    private static func first<V: UIView>(_ type: V.Type, in view: UIView) -> V? {
        (view as? V) ?? view.subviews.lazy.compactMap { first(type, in: $0) }.first
    }
}

/// A list that a pull has left 60 pt below its top, which is at -100.
final class PulledList: UIScrollView {
    enum Motion: CaseIterable { case tracking, dragging, decelerating }

    var motion: Motion?
    override var isTracking: Bool { motion == .tracking }
    override var isDragging: Bool { motion == .dragging }
    override var isDecelerating: Bool { motion == .decelerating }

    /// Where it was told to scroll with an animation.
    var targets: [CGFloat] = []
    private let stage = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
    private let content: UIViewController = UIHostingController(rootView: Color.clear.returnsToTopAfterPull())

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        contentInsetAdjustmentBehavior = .never
        contentInset.top = 100
        contentSize = CGSize(width: 400, height: 5000)
        content.view.frame = CGRect(x: 0, y: 0, width: 400, height: 5000)
        addSubview(content.view)
        stage.addSubview(self)
        stage.isHidden = false
        stage.layoutIfNeeded()
        contentOffset.y = -160
        targets = []
    }

    /// The window and the list hold each other until then.
    func close() {
        stage.isHidden = true
        removeFromSuperview()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// Leaves the list where it stands, as UIKit does at the end of a pull. At other times it would put it at its top.
    override dynamic var contentSize: CGSize {
        get { super.contentSize }
        set {
            let place = contentOffset
            super.contentSize = newValue
            contentOffset = place
        }
    }

    override func setContentOffset(_ contentOffset: CGPoint, animated: Bool) {
        if animated { targets.append(contentOffset.y) }
        super.setContentOffset(contentOffset, animated: animated)
    }
}
#endif
