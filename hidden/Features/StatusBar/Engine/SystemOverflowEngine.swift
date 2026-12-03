import AppKit
import OSLog

// Experimental macOS 27 path. Reserves space using our own status item only;
// Invisible spacers reserve space independently of the standard arrow.
// macOS decides which items enter its native overflow. No visibility assertion
// is created, so system controls retain their normal activity-based policy.
// A requested collapse is not proof that every intended icon is in overflow.
final class SystemOverflowEngine: MenuBarEngine {
    private weak var items: MenuBarItemProvider?
    private let screenWidths: () -> [CGFloat]
    private let preferredFraction: () -> CGFloat
    private let schedule: (TimeInterval, @escaping () -> Void) -> Void
    private var generation = 0
    private var companionSpacer: NSStatusItem?
    private var measuredLimit: (width: CGFloat, screenWidths: [CGFloat])?
    private var pendingCompletion: ((CollapseResult) -> Void)?
    private(set) var state: MenuBarEngineState = .expanded

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "MenuHider", category: "SystemOverflow")
    static let expandedLength: CGFloat = 1
    static let widthFractionPreferenceKey = "overflowReservationFraction"
    static let compactFraction: CGFloat = 2.0 / 3.0
    // Give the native spacer a valid image without drawing a visible divider.
    static let invisibleSpacerImage = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { _ in true }

    static let boundaryImage = NSImage(named: NSImage.Name("ic_line"))

    init(items: MenuBarItemProvider,
         screenWidths: @escaping () -> [CGFloat] = { NSScreen.screens.map { $0.frame.width } },
         preferredFraction: @escaping () -> CGFloat = {
             let stored = UserDefaults.standard.object(forKey: widthFractionPreferenceKey) as? NSNumber
             return stored.map { CGFloat($0.doubleValue) } ?? 1
         },
         schedule: @escaping (TimeInterval, @escaping () -> Void) -> Void = { delay, action in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: action)
         }) {
        self.items = items
        self.screenWidths = screenWidths
        self.preferredFraction = preferredFraction
        self.schedule = schedule
        showBoundary(items.separatorItem)
    }

    // NSScreen.frame is in logical points. Mirrored displays share a logical layout.
    // Apply the configured proportion to the current reservation limit.
    static func reservationLength(screenWidths: [CGFloat], fraction: CGFloat = 1) -> CGFloat? {
        guard let maximum = fallbackLimit(screenWidths: screenWidths) else { return nil }
        return scaledReservation(limit: maximum, fraction: fraction)
    }

    private static func fallbackLimit(screenWidths: [CGFloat]) -> CGFloat? {
        guard let narrowest = screenWidths.filter({ $0.isFinite && $0 > 0 }).min(),
              narrowest / 2 - 64 > expandedLength else { return nil }
        return min(narrowest / 2 - 64, 10_000)
    }

    private static func scaledReservation(limit: CGFloat, fraction: CGFloat) -> CGFloat {
        let requestedFraction = fraction.isFinite && fraction > 0 ? min(fraction, 1) : 1
        return min(limit, max(40, (limit * requestedFraction).rounded()))
    }

    static func measuredReservationLimit(menuFrames: [CGRect], arrow: CGRect,
                                         isLTR: Bool, clearance: CGFloat) -> CGFloat? {
        guard !arrow.isEmpty, arrow.minX.isFinite, arrow.maxX.isFinite,
              clearance.isFinite, clearance >= 0 else { return nil }
        let menus = menuFrames.filter { !$0.isEmpty && $0.minX.isFinite && $0.maxX.isFinite }
        let edge = isLTR ? menus.map(\.maxX).max() : menus.map(\.minX).min()
        guard let edge else { return nil }
        let gap = isLTR ? arrow.minX - edge : edge - arrow.maxX
        let limit = (gap - clearance).rounded(.down)
        return limit >= 40 ? min(limit, 10_000) : nil
    }

    func updateMeasuredReservationLimit(_ width: CGFloat?, for screenWidths: [CGFloat]) {
        measuredLimit = width.map { ($0, screenWidths) }
    }

    var maximumWidth: CGFloat? {
        let widths = screenWidths()
        guard let singleLimit = Self.fallbackLimit(screenWidths: widths) else { return nil }
        if let measuredLimit, measuredLimit.screenWidths == widths {
            return companionSpacer == nil ? measuredLimit.width : min(measuredLimit.width, 2 * singleLimit)
        }
        guard companionSpacer != nil else { return singleLimit }
        // Keep each item within the narrow display's budget, while accounting
        // for the extra space that would otherwise leave icons on the wide bar.
        let validWidths = widths.filter { $0.isFinite && $0 > 0 }
        let extraWidth = (validWidths.max() ?? 0) - (validWidths.min() ?? 0)
        return min(2 * singleLimit, singleLimit + extraWidth)
    }

    var requestedWidth: CGFloat? {
        maximumWidth.map { Self.scaledReservation(limit: $0, fraction: preferredFraction()) }
    }

    func setCompanionSpacer(_ item: NSStatusItem?) {
        companionSpacer?.isVisible = false
        companionSpacer = item
        companionSpacer?.isVisible = false
    }

    private func spacerLengths(for target: CGFloat) -> (primary: CGFloat, companion: CGFloat) {
        guard companionSpacer != nil, let singleLimit = Self.fallbackLimit(screenWidths: screenWidths()),
              target > singleLimit else { return (target, 0) }
        let primary = min(singleLimit, (target / 2).rounded(.up))
        return (primary, min(singleLimit, target - primary))
    }

    private func applyReservation(_ length: CGFloat, to item: NSStatusItem) {
        if length == 0 {
            if item.isVisible { item.isVisible = false }
            return
        }
        item.button?.image = Self.invisibleSpacerImage
        item.button?.toolTip = nil
        if item.length != length { item.length = length }
        if !item.isVisible { item.isVisible = true }
    }

    func collapse(completion: @escaping (CollapseResult) -> Void) {
        if state == .reservationRequested { return completion(.reservationRequested) }
        if state == .calibrating { return }
        guard let target = requestedWidth,
              items != nil else {
            state = .unavailable
            return completion(.unavailable)
        }
        reserve(target, completion: completion)
    }

    private func reserve(_ target: CGFloat, completion: ((CollapseResult) -> Void)?) {
        guard let separator = items?.separatorItem else {
            generation += 1
            pendingCompletion = nil
            state = .unavailable
            completion?(.unavailable)
            return
        }
        generation += 1
        let current = generation
        state = completion == nil ? .reservationRequested : .calibrating
        pendingCompletion = completion
        let lengths = spacerLengths(for: target)
        applyReservation(lengths.primary, to: separator)
        if let companionSpacer { applyReservation(lengths.companion, to: companionSpacer) }
        schedule(0.15) { [weak self] in
            guard let self = self, self.generation == current else { return }
            self.state = .reservationRequested
            let widths = self.screenWidths().map { String(describing: $0) }.joined(separator: ", ")
            let source = self.reservationSource
            Self.logger.notice("Requested menu bar reservation of \(target, privacy: .public) pt (\(lengths.primary, privacy: .public) + \(lengths.companion, privacy: .public)); source: \(source, privacy: .public); logical display widths: \(widths, privacy: .public) pt")
            self.recordLayoutDiagnostic()
            self.finish(.reservationRequested)
        }
    }

    private func finish(_ result: CollapseResult) {
        let completion = pendingCompletion
        pendingCompletion = nil
        completion?(result)
    }

    private var reservationSource: String {
        measuredLimit?.screenWidths == screenWidths() ? "measured menu geometry" : "display-width fallback"
    }

    // AppKit proxy frames describe our own items, not the system overflow contents.
    var layoutDiagnostic: String {
        let screens = NSScreen.screens.map { screen in
            "frame=\(NSStringFromRect(screen.frame)) visible=\(NSStringFromRect(screen.visibleFrame)) safeTop=\(screen.safeAreaInsets.top)"
        }.joined(separator: "; ")
        let requested = requestedWidth
        let target = requested.map { String(describing: $0) } ?? "unavailable"
        let applied = items.map { String(describing: $0.separatorItem.length) } ?? "unavailable"
        let spacer = items?.separatorItem.button?.window.map { NSStringFromRect($0.frame) } ?? "unavailable"
        let arrow = items?.toggleItem.button?.window.map { NSStringFromRect($0.frame) } ?? "unavailable"
        return """
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)
        Separate Spaces: \(NSScreen.screensHaveSeparateSpaces)
        Displays: \(screens)
        State: \(state)
        Reservation source: \(reservationSource)
        Requested width: \(target) pt
        Applied item length: \(applied) pt
        Companion length: \(companionSpacer?.isVisible == true ? companionSpacer?.length ?? 0 : 0) pt
        Spacer proxy: \(spacer)
        Arrow proxy: \(arrow)
        Boundary order: \(isArrangementValid ? "valid" : "unavailable or reversed")
        """
    }

    private func recordLayoutDiagnostic() {
        #if DEBUG
        NSLog("SystemOverflow layout: %@", layoutDiagnostic)
        #endif
    }

    func expand() {
        generation += 1
        pendingCompletion = nil
        companionSpacer?.isVisible = false
        if let separator = items?.separatorItem {
            showBoundary(separator)
        }
        state = .expanded
    }

    private func showBoundary(_ separator: NSStatusItem) {
        if separator.length != Self.expandedLength { separator.length = Self.expandedLength }
        separator.button?.image = Self.boundaryImage
        separator.button?.toolTip = NSLocalizedString("Move icons to hide to the left of this line using ⌘.", comment: "Visible hiding boundary tooltip")
        separator.isVisible = true
    }

    var supportsAlwaysHiddenSection: Bool { false }

    func updateAlwaysHiddenSection(enabled: Bool, separatorHidden: Bool) {
        // Native overflow remains accessible. It cannot implement a private,
        // always-hidden section, and must never silently use assessment instead.
        items?.alwaysHiddenItem?.length = 0
    }

    var isArrangementValid: Bool {
        // Keep the boundary in its native slot in both states. Expanded mode
        // displays the line so the user can arrange it with Command-drag.
        MenuBarOrder.isItem(items?.separatorItem, onHiddenSideOf: items?.toggleItem)
    }

    var isAlwaysHiddenSeparatorPlaced: Bool { false }

    func invalidateLayout() {
        guard state == .reservationRequested || state == .calibrating else { return }
        let completion = pendingCompletion
        guard items != nil, let target = requestedWidth else {
            expand()
            state = .unavailable
            completion?(.unavailable)
            return
        }
        // Skip updates when both allocations already match the active layout.
        let lengths = spacerLengths(for: target)
        let companionMatches = lengths.companion == 0
            ? companionSpacer?.isVisible != true
            : companionSpacer?.isVisible == true && companionSpacer?.length == lengths.companion
        guard items?.separatorItem.length != lengths.primary || items?.separatorItem.isVisible == false
                || !companionMatches else {
            if state == .reservationRequested { recordLayoutDiagnostic() }
            return
        }
        reserve(target, completion: completion)
    }
}
