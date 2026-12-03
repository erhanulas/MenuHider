//
//  MenuBarEngineTests.swift
//  HiddenBarTests
//
//  Copyright © 2026 Dwarves Foundation. All rights reserved.
//

import AppKit
import XCTest

// The engine sources are compiled straight into this bundle (no host app), so
// the tests never put items in the real menu bar, never need Accessibility, and
// never touch the private visibility API.

// MARK: - Fakes

private final class FakeItems: MenuBarItemProvider {
    private let bar = NSStatusBar()
    let toggleItem: NSStatusItem
    let separatorItem: NSStatusItem
    var alwaysHiddenItem: NSStatusItem?

    init() {
        toggleItem = bar.statusItem(withLength: NSStatusItem.variableLength)
        separatorItem = bar.statusItem(withLength: 1)
        alwaysHiddenItem = bar.statusItem(withLength: 20)
    }
}

private final class FakeInventory: MenuBarInventoryProviding {
    var isAuthorized = true
    var items: [MenuBarInventoryItem] = []
    var authorizationRequests = 0
    var snapshots = 0

    func requestAuthorization() {
        authorizationRequests += 1
    }

    func snapshot(completion: @escaping ([MenuBarInventoryItem]) -> Void) {
        snapshots += 1
        completion(items)
    }
}

private final class FakeAssertion: NativeVisibilityAssertion {
    let allowed: [String]
    private(set) var isInvalidated = false
    var onInvalidate: (() -> Void)?

    init(allowed: [String]) {
        self.allowed = allowed
    }

    func invalidate() {
        isInvalidated = true
        onInvalidate?()
    }
}

// Hands every activation to the test, which decides when and how it completes.
private final class FakeVisibility: NativeVisibilityProviding {
    struct Request {
        let systemItems: [Int]
        let bundles: [String]
        let completion: (Result<NativeVisibilityAssertion, Error>) -> Void
    }

    var isAvailable = true
    var requests: [Request] = []

    func activate(allowedSystemItems: [Int],
                  allowedBundleIdentifiers: [String],
                  completion: @escaping (Result<NativeVisibilityAssertion, Error>) -> Void) {
        requests.append(Request(systemItems: allowedSystemItems, bundles: allowedBundleIdentifiers, completion: completion))
    }

    @discardableResult
    func succeed(_ index: Int) -> FakeAssertion {
        let assertion = FakeAssertion(allowed: requests[index].bundles)
        requests[index].completion(.success(assertion))
        return assertion
    }

    func fail(_ index: Int) {
        requests[index].completion(.failure(NSError(domain: "test", code: 1)))
    }
}

private func item(_ bundle: String?, x: CGFloat, width: CGFloat = 24) -> MenuBarInventoryItem {
    return MenuBarInventoryItem(bundleIdentifier: bundle, frame: CGRect(x: x, y: 0, width: width, height: 24))
}

// LTR bar used throughout: always-hidden separator at 1000, the boundary at 1300
// (the regular separator for both the resolver and native engine).
private let alwaysHiddenSeparator = CGRect(x: 1000, y: 0, width: 20, height: 24)
private let separator = CGRect(x: 1300, y: 0, width: 20, height: 24)

// Explicit fixture: system hosts must remain allowed even with no AX items.
private let systemOwners = ["com.apple.MenuBarAgent", "com.apple.controlcenter", "com.apple.systemuiserver"]
private func allowedBundles(_ apps: [String]) -> [String] {
    return (systemOwners + apps).sorted()
}

// MARK: - Layout resolver

final class MenuBarLayoutResolverTests: XCTestCase {
    func testLTRSectionsFollowSeparators() {
        let layout = MenuBarLayoutResolver.resolve(
            inventory: [item("com.always", x: 900), item("com.hidden", x: 1100), item("com.visible", x: 1400)],
            separatorFrame: separator, alwaysHiddenSeparatorFrame: alwaysHiddenSeparator,
            isLTR: true, excludingBundle: nil)
        XCTAssertEqual(layout.sections, ["com.always": .alwaysHidden, "com.hidden": .hidden, "com.visible": .visible])
    }

    func testRTLSectionsAreMirrored() {
        // RTL: arrow on the left, separator just right of it, hidden further right.
        let rtlSeparator = CGRect(x: 300, y: 0, width: 20, height: 24)
        let rtlAlwaysHidden = CGRect(x: 600, y: 0, width: 20, height: 24)
        let layout = MenuBarLayoutResolver.resolve(
            inventory: [item("com.visible", x: 200), item("com.hidden", x: 450), item("com.always", x: 700)],
            separatorFrame: rtlSeparator, alwaysHiddenSeparatorFrame: rtlAlwaysHidden,
            isLTR: false, excludingBundle: nil)
        XCTAssertEqual(layout.sections, ["com.always": .alwaysHidden, "com.hidden": .hidden, "com.visible": .visible])
    }

    func testWithoutAlwaysHiddenSeparatorEverythingLeftIsHidden() {
        let layout = MenuBarLayoutResolver.resolve(
            inventory: [item("com.far", x: 100), item("com.near", x: 1200)],
            separatorFrame: separator, alwaysHiddenSeparatorFrame: nil,
            isLTR: true, excludingBundle: nil)
        XCTAssertEqual(layout.sections, ["com.far": .hidden, "com.near": .hidden])
    }

    func testMostVisibleItemWinsForABundle() {
        let layout = MenuBarLayoutResolver.resolve(
            inventory: [item("com.split", x: 1100), item("com.split", x: 1400),
                        item("com.pair", x: 900), item("com.pair", x: 1100)],
            separatorFrame: separator, alwaysHiddenSeparatorFrame: alwaysHiddenSeparator,
            isLTR: true, excludingBundle: nil)
        XCTAssertEqual(layout.sections["com.split"], .visible)
        XCTAssertEqual(layout.sections["com.pair"], .hidden)
    }

    func testSkipsOwnSystemAndUnidentifiedItems() {
        let layout = MenuBarLayoutResolver.resolve(
            inventory: [item("com.dwarvesv.minimalbar", x: 1100), item("com.apple.MenuBarAgent", x: 1100),
                        item(nil, x: 1100), item("com.app", x: 1100)],
            separatorFrame: separator, alwaysHiddenSeparatorFrame: nil,
            isLTR: true, excludingBundle: "com.dwarvesv.minimalbar")
        XCTAssertEqual(layout.sections, ["com.app": .hidden])
    }

    func testBundlesAreFilteredAndSorted() {
        let layout = MenuBarLayout(sections: ["b": .visible, "a": .visible, "c": .hidden, "d": .alwaysHidden])
        XCTAssertEqual(layout.bundles(in: [.visible]), ["a", "b"])
        XCTAssertEqual(layout.bundles(in: [.visible, .hidden]), ["a", "b", "c"])
    }
}

// MARK: - Native engine

final class NativeVisibilityEngineTests: XCTestCase {
    private var items: FakeItems!
    private var inventory: FakeInventory!
    private var visibility: FakeVisibility!

    override func setUp() {
        super.setUp()
        items = FakeItems()
        inventory = FakeInventory()
        inventory.items = [item("com.always", x: 900), item("com.hidden", x: 1100), item("com.visible", x: 1400)]
        visibility = FakeVisibility()
    }

    private func makeEngine(allowsActivation: @escaping () -> Bool = { true }) -> NativeVisibilityEngine {
        let items = self.items!
        return NativeVisibilityEngine(items: items, inventory: inventory, visibility: visibility,
                                      ownBundleIdentifier: "com.dwarvesv.minimalbar",
                                      itemFrame: {
                                          if $0 === items.separatorItem { return separator }
                                          if $0 === items.toggleItem { return CGRect(x: 1500, y: 0, width: 20, height: 24) }
                                          return alwaysHiddenSeparator
                                      },
                                      isLTR: { true }, allowsActivation: allowsActivation)
    }

    func testCollapseKeepsOnlyVisibleAppsAndSystemItems() {
        let engine = makeEngine()
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }

        XCTAssertEqual(engine.state, .calibrating)
        XCTAssertEqual(visibility.requests.first?.bundles, allowedBundles(["com.dwarvesv.minimalbar", "com.visible"]))
        XCTAssertEqual(visibility.requests.first?.systemItems, NativeVisibilityEngine.systemItemsToKeep)
        XCTAssertTrue(items.separatorItem.isVisible, "the visible line is the hiding boundary")

        visibility.succeed(0)
        XCTAssertEqual(engine.state, .collapsed)
        XCTAssertEqual(results, [.collapsed])

        XCTAssertTrue(items.separatorItem.isVisible, "retain the registered slot and its saved order")
        XCTAssertEqual(items.separatorItem.length, 0)
        XCTAssertNil(items.separatorItem.button?.image, "no line remains inside the status-item padding")
        XCTAssertEqual(items.separatorItem.button?.isEnabled, false)
        engine.expand()
        XCTAssertTrue(items.separatorItem.isVisible)
        XCTAssertEqual(items.separatorItem.length, 20)
        XCTAssertEqual(items.separatorItem.button?.isEnabled, true)
    }

    func testAppsBetweenDividerAndArrowStayVisibleAndMovesAcrossDividerAreReRead() {
        let engine = makeEngine()
        // The visible app at x=1400 sits left of the arrow (1500), but right
        // of the divider (1300). Arrow-based classification would hide it.
        engine.collapse { _ in }
        XCTAssertTrue(visibility.requests[0].bundles.contains("com.visible"))
        XCTAssertFalse(visibility.requests[0].bundles.contains("com.hidden"))
        visibility.succeed(0)
        engine.expand()

        inventory.items = [item("com.hidden", x: 1350), item("com.visible", x: 1200)]
        engine.collapse { _ in }
        XCTAssertTrue(visibility.requests[1].bundles.contains("com.hidden"))
        XCTAssertFalse(visibility.requests[1].bundles.contains("com.visible"))
    }

    func testMissingDividerDoesNotFallBackToArrowOrHideApps() {
        let items = self.items!
        let engine = NativeVisibilityEngine(items: items, inventory: inventory, visibility: visibility,
                                          itemFrame: { $0 === items.separatorItem ? nil : separator })
        var result: CollapseResult?
        engine.collapse { result = $0 }
        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(visibility.requests.isEmpty)
        XCTAssertTrue(items.separatorItem.isVisible)
    }

    func testRTLUsesDividerRatherThanArrow() {
        let items = self.items!
        inventory.items = [item("com.visible", x: 1200), item("com.hidden", x: 1400)]
        let engine = NativeVisibilityEngine(items: items, inventory: inventory, visibility: visibility,
                                          itemFrame: { $0 === items.separatorItem ? separator : alwaysHiddenSeparator },
                                          isLTR: { false })
        engine.collapse { _ in }
        XCTAssertTrue(visibility.requests[0].bundles.contains("com.visible"))
        XCTAssertFalse(visibility.requests[0].bundles.contains("com.hidden"))
    }

    func testSystemHostsRemainAllowedWithoutInventoryAndItemsAbove63AreKept() {
        inventory.items = []
        let engine = makeEngine()
        engine.collapse { _ in }

        let request = visibility.requests[0]
        XCTAssertEqual(request.bundles, allowedBundles(["com.dwarvesv.minimalbar"]))
        XCTAssertTrue(Set(64...255).isSubset(of: Set(request.systemItems)))
        XCTAssertFalse(request.bundles.contains("com.hidden"))
        XCTAssertFalse(request.bundles.contains("com.always"))
    }

    func testAlwaysHiddenSeparatorFollowsTheSectionSetting() {
        let engine = makeEngine()
        engine.updateAlwaysHiddenSection(enabled: false, separatorHidden: false)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 0)

        engine.updateAlwaysHiddenSection(enabled: true, separatorHidden: false)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 20)

        engine.collapse { _ in }
        visibility.succeed(visibility.requests.count - 1)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 0)

        engine.expand()
        XCTAssertEqual(items.alwaysHiddenItem?.length, 20)
    }

    func testUnavailableAPIFailsOpen() {
        visibility.isAvailable = false
        let engine = makeEngine()
        var result: CollapseResult?
        engine.collapse { result = $0 }

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(engine.state, .unavailable)
        XCTAssertTrue(visibility.requests.isEmpty)
    }

    func testMissingAccessibilityAsksAndRetriesLater() {
        inventory.isAuthorized = false
        let engine = makeEngine()
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }

        XCTAssertEqual(results, [.unavailable])
        XCTAssertEqual(inventory.authorizationRequests, 1)
        XCTAssertTrue(visibility.requests.isEmpty, "never guess which icons to hide")

        inventory.isAuthorized = true
        engine.collapse { results.append($0) }
        XCTAssertEqual(visibility.requests.count, 1, "works once the permission is granted")
    }

    func testDirectHidingRefusesActivationWhenAudioInputIsActive() {
        let engine = makeEngine(allowsActivation: { false })
        var result: CollapseResult?
        engine.collapse { result = $0 }

        XCTAssertEqual(result, .unavailable)
        XCTAssertTrue(visibility.requests.isEmpty)
        XCTAssertEqual(inventory.snapshots, 0)
    }

    func testDirectHidingInvalidatesAssertionIfInputStartsDuringActivation() {
        var canHide = true
        let engine = makeEngine(allowsActivation: { canHide })
        var result: CollapseResult?
        engine.collapse { result = $0 }
        XCTAssertEqual(visibility.requests.count, 1)

        canHide = false
        let assertion = visibility.succeed(0)
        XCTAssertTrue(assertion.isInvalidated)
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(result, .unavailable)
    }

    func testActivationFailureReportsUnavailable() {
        let engine = makeEngine()
        var result: CollapseResult?
        engine.collapse { result = $0 }
        visibility.fail(0)

        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 0, "the always-hidden separator only shows when enabled")
    }

    func testExpandDropsTheRestriction() {
        let engine = makeEngine()
        engine.collapse { _ in }
        let collapsed = visibility.succeed(0)

        engine.expand()
        XCTAssertTrue(collapsed.isInvalidated)
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(visibility.requests.count, 1)
    }

    func testExpandKeepsAlwaysHiddenSectionHiddenAndSwapsWithoutFlashing() {
        let engine = makeEngine()
        engine.updateAlwaysHiddenSection(enabled: true, separatorHidden: true)
        // Expanded with separators hidden: everything but always-hidden is shown.
        XCTAssertEqual(visibility.requests.last?.bundles, allowedBundles(["com.dwarvesv.minimalbar", "com.hidden", "com.visible"]))
        visibility.succeed(visibility.requests.count - 1)

        engine.collapse { _ in }
        let collapseIndex = visibility.requests.count - 1
        XCTAssertEqual(visibility.requests[collapseIndex].bundles, allowedBundles(["com.dwarvesv.minimalbar", "com.visible"]))
        let collapsed = visibility.succeed(collapseIndex)

        var newIsActiveWhenOldDropped = false
        collapsed.onInvalidate = { newIsActiveWhenOldDropped = true }
        engine.expand()
        let expandIndex = visibility.requests.count - 1
        XCTAssertEqual(visibility.requests[expandIndex].bundles, allowedBundles(["com.dwarvesv.minimalbar", "com.hidden", "com.visible"]))
        XCTAssertFalse(collapsed.isInvalidated, "the old restriction stays until the new one is active")
        visibility.succeed(expandIndex)
        XCTAssertTrue(newIsActiveWhenOldDropped)
    }

    func testSectionsAreNotReadWhileSomethingIsHidden() {
        let engine = makeEngine()
        engine.updateAlwaysHiddenSection(enabled: true, separatorHidden: true)
        visibility.succeed(visibility.requests.count - 1)
        let snapshotsBefore = inventory.snapshots

        // Hidden items would report stale positions now; the cached layout is used.
        inventory.items = [item("com.visible", x: 100)]
        engine.collapse { _ in }
        XCTAssertEqual(inventory.snapshots, snapshotsBefore)
        XCTAssertEqual(visibility.requests.last?.bundles, allowedBundles(["com.dwarvesv.minimalbar", "com.visible"]))
    }

    func testExpandDuringActivationDropsTheLateResult() {
        let engine = makeEngine()
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }

        engine.expand()
        let late = visibility.succeed(0)

        XCTAssertTrue(late.isInvalidated, "a restriction nobody wants any more is released")
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(results, [])
    }

    func testDisplayChangeKeepsTheBarCollapsed() {
        let engine = makeEngine()
        engine.collapse { _ in }
        let collapsed = visibility.succeed(0)

        engine.invalidateLayout()
        XCTAssertEqual(engine.state, .collapsed)
        XCTAssertFalse(collapsed.isInvalidated)
    }
}

// MARK: - Legacy engine

final class LegacyLengthEngineTests: XCTestCase {
    func testCollapseAndExpandFlipSeparatorLength() {
        let items = FakeItems()
        let engine = LegacyLengthEngine(items: items)
        XCTAssertEqual(engine.state, .expanded)

        var result: CollapseResult?
        engine.collapse { result = $0 }
        XCTAssertEqual(result, .collapsed)
        XCTAssertEqual(engine.state, .collapsed)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 20, "collapse leaves the always-hidden item alone")

        engine.expand()
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(items.separatorItem.length, 20)
    }
}

// No status items are added to the system bar: FakeItems uses a private bar.
private final class OverflowScheduler {
    var actions: [() -> Void] = []
    func schedule(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        actions.append(action)
    }
    func drain() {
        var remaining = 1000
        while !actions.isEmpty && remaining > 0 {
            remaining -= 1
            actions.removeFirst()()
        }
        XCTAssertTrue(actions.isEmpty, "overflow transition must terminate")
    }
}

final class SystemOverflowEngineTests: XCTestCase {
    func testReservationFractionRetargetsWhenLogicalDisplayWidthChanges() {
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [1920], fraction: 0.5), 448)
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [2560], fraction: 0.5), 608)
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [2560], fraction: 2), 1216)
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [2560], fraction: .nan), 1216)

        let items = FakeItems()
        let scheduler = OverflowScheduler()
        var widths: [CGFloat] = [2056, 1920]
        let engine = SystemOverflowEngine(items: items, screenWidths: { widths },
                                          preferredFraction: { 0.5 }, schedule: scheduler.schedule)
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }
        scheduler.drain()
        XCTAssertEqual(items.separatorItem.length, 448)

        widths = [2560]
        engine.invalidateLayout()
        XCTAssertEqual(items.separatorItem.length, 608)
        XCTAssertEqual(engine.state, .reservationRequested)
        scheduler.drain()
        XCTAssertEqual(results, [.reservationRequested])
    }

    func testAdaptiveReservationUsesLogicalDisplayWidths() {
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [1920, 1280]), 576)
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [2056, 1920]), 896)
        XCTAssertEqual(SystemOverflowEngine.reservationLength(screenWidths: [2560]), 1216)
        XCTAssertNil(SystemOverflowEngine.reservationLength(screenWidths: []))
        XCTAssertNil(SystemOverflowEngine.reservationLength(screenWidths: [.nan, .infinity, 0]))
        XCTAssertNil(SystemOverflowEngine.reservationLength(screenWidths: [100]))
    }

    func testMeasuredGapUsesMenuAndArrowEdgesInBothDirections() {
        let arrow = CGRect(x: 2140, y: 0, width: 36, height: 30)
        let menus = [CGRect(x: 40, y: 0, width: 40, height: 30),
                     CGRect(x: 480, y: 0, width: 60, height: 30)]
        XCTAssertEqual(SystemOverflowEngine.measuredReservationLimit(menuFrames: menus, arrow: arrow,
                                                                       isLTR: true, clearance: 15), 1585)
        let rtlArrow = CGRect(x: 384, y: 0, width: 36, height: 30)
        let rtlMenus = [CGRect(x: 2020, y: 0, width: 60, height: 30)]
        XCTAssertEqual(SystemOverflowEngine.measuredReservationLimit(menuFrames: rtlMenus, arrow: rtlArrow,
                                                                       isLTR: false, clearance: 15), 1585)
        XCTAssertNil(SystemOverflowEngine.measuredReservationLimit(menuFrames: menus, arrow: .zero,
                                                                    isLTR: true, clearance: 15))
        XCTAssertNil(SystemOverflowEngine.measuredReservationLimit(menuFrames: [arrow], arrow: arrow,
                                                                    isLTR: true, clearance: 15))
    }

    func testMeasuredLimitIsDiscardedWhenGeometryChanges() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        var widths: [CGFloat] = [2560]
        let engine = SystemOverflowEngine(items: items, screenWidths: { widths }, schedule: scheduler.schedule)
        engine.updateMeasuredReservationLimit(1585, for: widths)
        engine.collapse { _ in }
        scheduler.drain()
        XCTAssertEqual(items.separatorItem.length, 1585)

        widths = [2056, 1920]
        engine.invalidateLayout()
        XCTAssertEqual(items.separatorItem.length, 896)
    }

    func testPairedSpacersSplitMeasuredWidthAndClearOnExpand() throws {
        let items = FakeItems()
        let companion = try XCTUnwrap(items.alwaysHiddenItem)
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [2560] }, schedule: scheduler.schedule)
        engine.setCompanionSpacer(companion)
        engine.updateMeasuredReservationLimit(1459, for: [2560])

        engine.collapse { _ in }
        scheduler.drain()
        XCTAssertEqual(items.separatorItem.length + companion.length, 1459)
        XCTAssertLessThanOrEqual(items.separatorItem.length, 1216)
        XCTAssertLessThanOrEqual(companion.length, 1216)
        XCTAssertTrue(companion.isVisible)
        XCTAssertEqual(engine.state, .reservationRequested)

        engine.expand()
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
        XCTAssertFalse(companion.isVisible)
    }

    func testPairedSpacersCoverWiderDisplayWithoutLiveMeasurement() throws {
        let items = FakeItems()
        let companion = try XCTUnwrap(items.alwaysHiddenItem)
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [2056, 2560] }, schedule: scheduler.schedule)
        engine.setCompanionSpacer(companion)

        engine.collapse { _ in }
        scheduler.drain()

        XCTAssertEqual(items.separatorItem.length + companion.length, 1468)
        XCTAssertLessThanOrEqual(items.separatorItem.length, 964)
        XCTAssertLessThanOrEqual(companion.length, 964)
        XCTAssertTrue(companion.isVisible)
    }

    func testPairedSpacersDropSecondReservationWhenDisplayNarrows() throws {
        let items = FakeItems()
        let companion = try XCTUnwrap(items.alwaysHiddenItem)
        let scheduler = OverflowScheduler()
        var widths: [CGFloat] = [2560]
        let engine = SystemOverflowEngine(items: items, screenWidths: { widths }, schedule: scheduler.schedule)
        engine.setCompanionSpacer(companion)
        engine.updateMeasuredReservationLimit(1459, for: widths)
        engine.collapse { _ in }
        scheduler.drain()
        XCTAssertTrue(companion.isVisible)

        widths = [1920]
        engine.invalidateLayout()
        scheduler.drain()
        XCTAssertFalse(companion.isVisible)
        XCTAssertEqual(items.separatorItem.length, 896)
    }

    func testInvisibleSpacerReservesSpaceWithoutRemovingTheArrow() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [1920] }, schedule: scheduler.schedule)
        XCTAssertTrue(items.separatorItem.isVisible, "expanded mode shows the arrangement boundary")
        XCTAssertTrue(items.separatorItem.button?.image === SystemOverflowEngine.boundaryImage)
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }
        XCTAssertEqual(engine.state, .calibrating)
        XCTAssertEqual(items.separatorItem.length, 896, "one target width, without intermediate layout steps")
        XCTAssertTrue(items.separatorItem.isVisible, "the invisible spacer must still reserve space")
        XCTAssertTrue(items.separatorItem.button?.image === SystemOverflowEngine.invisibleSpacerImage)
        XCTAssertTrue(items.toggleItem.isVisible, "the separate arrow must stay available")
        XCTAssertTrue(results.isEmpty)
        scheduler.drain()
        XCTAssertEqual(engine.state, .reservationRequested)
        XCTAssertEqual(results, [.reservationRequested])
        XCTAssertEqual(items.separatorItem.length, 896)
        engine.expand()
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
        XCTAssertTrue(items.separatorItem.isVisible)
        XCTAssertTrue(items.separatorItem.button?.image === SystemOverflowEngine.boundaryImage)
        XCTAssertEqual(engine.state, .expanded)
    }

    func testExpandCancelsPendingTransitionAndCompletion() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [1920] }, schedule: scheduler.schedule)
        var completed = false
        engine.collapse { _ in completed = true }
        engine.expand()
        scheduler.drain()
        XCTAssertFalse(completed)
        XCTAssertEqual(engine.state, .expanded)
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
    }

    func testDisplayChangeCancelsOldTargetAndCompletesNewReservationOnce() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        var widths: [CGFloat] = [1920]
        let engine = SystemOverflowEngine(items: items, screenWidths: { widths }, schedule: scheduler.schedule)
        var completions = 0
        engine.collapse { _ in completions += 1 }
        widths = [1280]
        engine.invalidateLayout()
        XCTAssertEqual(items.separatorItem.length, 576, "retarget without reopening the bar first")
        scheduler.drain()
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(items.separatorItem.length, 576)
    }

    func testUnchangedDisplayDoesNotRestartOrReopenTransition() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [1920] }, schedule: scheduler.schedule)
        var completions = 0
        engine.collapse { _ in completions += 1 }
        engine.invalidateLayout()
        XCTAssertEqual(scheduler.actions.count, 1)
        scheduler.drain()
        engine.invalidateLayout()
        XCTAssertTrue(scheduler.actions.isEmpty)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(engine.state, .reservationRequested)
        XCTAssertEqual(items.separatorItem.length, 896)
    }

    func testLayoutChangeRestoresRemovedSpacerAtTheSameWidth() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [1920] }, schedule: scheduler.schedule)
        engine.collapse { _ in }
        scheduler.drain()

        items.separatorItem.isVisible = false
        engine.invalidateLayout()
        XCTAssertEqual(engine.state, .reservationRequested)
        scheduler.drain()

        XCTAssertTrue(items.separatorItem.isVisible)
        XCTAssertEqual(items.separatorItem.length, 896)
        XCTAssertEqual(engine.state, .reservationRequested)
    }

    func testDisplayDisconnectDuringReservationRestoresBoundary() {
        let items = FakeItems()
        let scheduler = OverflowScheduler()
        var widths: [CGFloat] = [1920]
        let engine = SystemOverflowEngine(items: items, screenWidths: { widths }, schedule: scheduler.schedule)
        var results: [CollapseResult] = []
        engine.collapse { results.append($0) }

        widths = []
        engine.invalidateLayout()
        scheduler.drain()

        XCTAssertEqual(results, [.unavailable])
        XCTAssertEqual(engine.state, .unavailable)
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
    }

    func testMissingGeometryLeavesDividerExpandedAndReportsUnavailable() {
        let items = FakeItems()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [] })
        var result: CollapseResult?
        engine.collapse { result = $0 }
        XCTAssertEqual(result, .unavailable)
        XCTAssertEqual(engine.state, .unavailable)
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
    }

    func testAlwaysHiddenIsExplicitlyUnsupported() {
        let items = FakeItems()
        let engine = SystemOverflowEngine(items: items, screenWidths: { [1920] })
        XCTAssertFalse(engine.supportsAlwaysHiddenSection)
        engine.updateAlwaysHiddenSection(enabled: true, separatorHidden: true)
        XCTAssertEqual(items.alwaysHiddenItem?.length, 0)
    }
}

final class StatusMenuPlacementTests: XCTestCase {
    func testPointerRequiresAVisibleMenuBarBand() {
        let screen = NSRect(x: -1280, y: 80, width: 1280, height: 800)
        let visible = NSRect(x: -1280, y: 80, width: 1280, height: 770)
        let pointer = NSPoint(x: -400, y: 875)
        XCTAssertTrue(StatusMenuPlacement.containsPointer(pointer, screen: screen, visibleFrame: visible))
        XCTAssertFalse(StatusMenuPlacement.containsPointer(NSPoint(x: -400, y: 880), screen: screen, visibleFrame: screen))
        XCTAssertFalse(StatusMenuPlacement.containsPointer(NSPoint(x: 1, y: 875), screen: screen, visibleFrame: visible))
    }

    func testMenuOpensBelowBarEvenWhenVisibleFrameIncludesIt() {
        let frame = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let point = StatusMenuPlacement.anchor(mouse: NSPoint(x: 400, y: 1068), screen: frame,
                                              visibleFrame: frame, menuWidth: 300, buttonWidth: 24,
                                              menuBarHeight: 24, safeAreaTop: 0)
        XCTAssertEqual(point, NSPoint(x: 388, y: 1054))
    }

    func testNotchedDisplayAndRightEdgeKeepMenuWithinScreen() {
        let point = StatusMenuPlacement.anchor(mouse: NSPoint(x: 1500, y: 965),
                                              screen: NSRect(x: 0, y: 0, width: 1512, height: 982),
                                              visibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 944),
                                              menuWidth: 300, buttonWidth: 24, menuBarHeight: 24, safeAreaTop: 38)
        XCTAssertEqual(point, NSPoint(x: 1212, y: 942))
    }

    func testSecondaryDisplayUsesItsOwnNegativeOrigin() {
        let point = StatusMenuPlacement.anchor(mouse: NSPoint(x: -1900, y: 868),
                                              screen: NSRect(x: -1920, y: -200, width: 1920, height: 1080),
                                              visibleFrame: NSRect(x: -1920, y: -200, width: 1920, height: 1056),
                                              menuWidth: 300, buttonWidth: 24, menuBarHeight: 24, safeAreaTop: 0)
        XCTAssertEqual(point, NSPoint(x: -1912, y: 854))
    }
}

// MARK: - Engine selection

final class MenuBarEngineFactoryTests: XCTestCase {
    func testMacOS27UsesOverflowInEveryBuildToPreserveSystemControls() {
        let items = FakeItems()
        let engine = MenuBarEngineFactory.make(items: items, osMajorVersion: 27)
        XCTAssertTrue(MenuBarEngineFactory.usesSystemOverflow(on: 27))
        XCTAssertTrue(engine is SystemOverflowEngine)
        XCTAssertTrue(items.separatorItem.isVisible)
        XCTAssertEqual(items.separatorItem.length, SystemOverflowEngine.expandedLength)
    }

    func testOlderMacOSKeepsLegacyHiding() {
        let items = FakeItems()
        XCTAssertTrue(MenuBarEngineFactory.make(items: items, osMajorVersion: 26) is LegacyLengthEngine)
        XCTAssertFalse(MenuBarEngineFactory.usesSystemOverflow(on: 26))
    }
}
