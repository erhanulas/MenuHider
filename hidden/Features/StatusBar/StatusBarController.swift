//
//  StatusBarController.swift
//  vanillaClone
//
//  Created by Thanh Nguyen on 1/30/19.
//  Copyright © 2019 Dwarves Foundation. All rights reserved.
//

import AppKit

class StatusBarController: MenuBarItemProvider {
    
    //MARK: - Variables
    private var timer:Timer? = nil
    
    //MARK: - BarItems
        
    private let btnExpandCollapse = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let btnSeparate = NSStatusBar.system.statusItem(withLength: 1)
    private var btnAlwaysHidden:NSStatusItem? = nil
    private var statusMenu: NSMenu?
    private weak var overflowWidthMenuItem: NSMenuItem?
    private weak var companionPlacementMenuItem: NSMenuItem?
    private weak var directModeMenuItem: NSMenuItem?
    private var overflowOnlyMenuItems: [NSMenuItem] = []
    private var audioSafetyTimer: Timer?
    private static let directHidingKey = "usesDirectHiding"
    
    var toggleItem: NSStatusItem { btnExpandCollapse }
    var separatorItem: NSStatusItem { btnSeparate }
    var alwaysHiddenItem: NSStatusItem? { btnAlwaysHidden }
    
    // How hiding is achieved (separator lengths) lives in the engine; this class
    // owns the items, the UI, and when to collapse or expand.
    private lazy var menuBarEngine: MenuBarEngine = makeSelectedEngine()
    
    private let imgIconLine = NSImage(named:NSImage.Name("ic_line"))
    
    private var isHidingActive: Bool {
        menuBarEngine.state == .collapsed || menuBarEngine.state == .reservationRequested
    }
    
    private var isBtnAlwaysHiddenValidPosition: Bool {
        if !menuBarEngine.supportsAlwaysHiddenSection || !Preferences.alwaysHiddenSectionEnabled { return true }
        return menuBarEngine.isAlwaysHiddenSeparatorPlaced
    }
    
    private var isToggle = false
    private var isContextMenuOpen = false

    private var hoverMonitor: Any?
    private var hoverDwellTimer: Timer?
    private var layoutRefresh: DispatchWorkItem?
    private var geometryGeneration = 0
    private var companionSpacer: NSStatusItem?
    private var isPlacingCompanion = false
    private static let pairedSpacerKey = "usesPairedOverflowSpacer"
    #if HIDDENBAR_NATIVE_VISIBILITY
    private let menuGeometryAccess = AccessibilityMenuBarInventory()
    #endif

    // True while the pointer sits in any screen's menubar band (the strip between
    // visibleFrame.maxY and frame.maxY, which is the menubar's exact height there).
    // On fullscreen spaces the menubar is hidden and the band collapses to ~zero,
    // so this returns false there: intentional, no visible menubar = no deferral.
    private var isMouseInMenuBar: Bool {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.contains { screen in
            StatusMenuPlacement.containsPointer(mouse, screen: screen.frame, visibleFrame: screen.visibleFrame)
        }
    }

    // The preferences window is an ordinary app window, not in the menu bar, so
    // the mouse-in-menubar guard does not cover it. With "use full menu bar on
    // expanding" on, an auto-collapse deactivates the app and dismisses this
    // window mid-edit (#170, same family as #66/#151). Defer the collapse while
    // it is on screen. isWindowLoaded short-circuits without force-loading the
    // window when preferences were never opened.
    private var isPreferencesWindowVisible: Bool {
        let wc = PreferencesWindowController.shared
        return wc.isWindowLoaded && (wc.window?.isVisible ?? false)
    }
    
    //MARK: - Methods
    init() {
        setupUI()
        restoreRemovedStatusItems()
        setupAlwayHideStatusBar()
        setupHoverToExpandIfEnabled()
        NotificationCenter.default.addObserver(self, selector: #selector(handleScreenParametersChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(handleSpaceChanged),
            name: NSWorkspace.activeSpaceDidChangeNotification, object: nil
        )
        #if HIDDENBAR_NATIVE_VISIBILITY
        if MenuBarEngineFactory.usesSystemOverflow {
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(handleFrontmostApplicationChanged),
                name: NSWorkspace.didActivateApplicationNotification, object: nil
            )
            scheduleLayoutRefresh()
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            // Give the user time to place the visible divider on first trying
            // overflow; the regular auto-hide preference still applies.
            guard !MenuBarEngineFactory.usesSystemOverflow else { return }
            self?.collapseMenuBar()
        }
        
        if Preferences.areSeparatorsHidden {hideSeparators()}
        if let overflow = menuBarEngine as? SystemOverflowEngine, UserDefaults.standard.bool(forKey: Self.pairedSpacerKey) {
            overflow.setCompanionSpacer(makeCompanionSpacer())
        }
        autoCollapseIfNeeded()
    }
    
    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        timer?.invalidate()
        layoutRefresh?.cancel()
        audioSafetyTimer?.invalidate()
        hoverDwellTimer?.invalidate()
        if let monitor = hoverMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    // Opt-in via `defaults write com.dwarvesv.minimalbar hoverToExpand -bool true`.
    // No monitor is installed at all unless the pref is true at launch.
    private func setupHoverToExpandIfEnabled() {
        guard Preferences.hoverToExpand else { return }
        NSLog("HoverToExpand: enabled, installing global mouse monitor")
        hoverMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { [weak self] _ in
            guard let self = self else { return }
            guard self.isHidingActive && self.isMouseInMenuBar else {
                self.hoverDwellTimer?.invalidate()
                self.hoverDwellTimer = nil
                return
            }
            // Short dwell so a pointer merely passing through doesn't expand.
            guard self.hoverDwellTimer == nil else { return }
            self.hoverDwellTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { [weak self] _ in
                guard let self = self else { return }
                self.hoverDwellTimer = nil
                if self.isHidingActive && self.isMouseInMenuBar {
                    self.expandMenubar()
                }
            }
        }
    }
    
    @objc private func handleScreenParametersChanged() {
        if MenuBarEngineFactory.usesSystemOverflow {
            scheduleLayoutRefresh()
        } else {
            refreshLayout()
        }
    }

    @objc private func handleSpaceChanged() {
        guard MenuBarEngineFactory.usesSystemOverflow else { return }
        scheduleLayoutRefresh()
    }

    // Mode and Space changes can arrive together while AppKit replaces the layout.
    private func scheduleLayoutRefresh() {
        layoutRefresh?.cancel()
        geometryGeneration += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.layoutRefresh = nil
            #if HIDDENBAR_NATIVE_VISIBILITY
            self.measureMenuGeometry()
            #else
            self.refreshLayout()
            #endif
        }
        layoutRefresh = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    #if HIDDENBAR_NATIVE_VISIBILITY
    @objc private func handleFrontmostApplicationChanged() {
        guard menuGeometryAccess.isAuthorized else { return }
        scheduleLayoutRefresh()
    }

    @objc private func enableMenuGeometry() {
        menuGeometryAccess.requestAuthorization()
        scheduleLayoutRefresh()
    }

    private func measureMenuGeometry() {
        guard let overflow = menuBarEngine as? SystemOverflowEngine else { return }
        let screens = NSScreen.screens
        let widths = screens.map { $0.frame.width }
        let menuBarHeight = NSStatusBar.system.thickness
        guard menuGeometryAccess.isAuthorized,
              screens.count == 1, let screen = screens.first, screen.safeAreaInsets.top == 0,
              let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              let arrow = btnExpandCollapse.button?.window?.frame,
              !arrow.isEmpty, arrow.minX >= screen.frame.minX, arrow.maxX <= screen.frame.maxX else {
            overflow.updateMeasuredReservationLimit(nil, for: widths)
            refreshLayout()
            return
        }
        let generation = geometryGeneration
        let isLTR = Constant.isUsingLTRLanguage
        AccessibilityMenuBarInventory.applicationMenuFrames(pid: app.processIdentifier) { [weak self, weak overflow] frames in
            guard let self, let overflow, self.geometryGeneration == generation else { return }
            let menuFrames = frames.filter { $0.minY >= -menuBarHeight && $0.maxY <= 2 * menuBarHeight }
            let limit = SystemOverflowEngine.measuredReservationLimit(menuFrames: menuFrames, arrow: arrow,
                                                                     isLTR: isLTR, clearance: menuBarHeight / 2)
            overflow.updateMeasuredReservationLimit(limit, for: widths)
            self.refreshLayout()
        }
    }
    #endif

    private func refreshLayout() {
        hoverDwellTimer?.invalidate()
        hoverDwellTimer = nil
        let wasHiding = isHidingActive
        menuBarEngine.invalidateLayout()
        if menuBarEngine.state == .unavailable {
            if wasHiding { didFailToCollapseMenuBar() }
            autoCollapseIfNeeded()
        } else if wasHiding && Preferences.areSeparatorsHidden {
            menuBarEngine.updateAlwaysHiddenSection(enabled: Preferences.alwaysHiddenSectionEnabled, separatorHidden: true)
        }
    }

    private func makeSelectedEngine() -> MenuBarEngine {
        #if HIDDENBAR_NATIVE_VISIBILITY
        var useDirectHiding = MenuBarEngineFactory.usesSystemOverflow
        #if DEBUG
        if let savedMode = UserDefaults.standard.object(forKey: Self.directHidingKey) as? Bool {
            useDirectHiding = useDirectHiding && savedMode
        }
        #endif
        if useDirectHiding {
            let visibility = NativeVisibilityBridge()
            if visibility.isAvailable {
                return NativeVisibilityEngine(items: self, visibility: visibility,
                                              allowsActivation: DirectHidingAudioSafety.canHide,
                                              supportsAlwaysHiddenSection: false)
            }
        }
        #endif
        return MenuBarEngineFactory.make(items: self)
    }

    private func monitorAudioWhileDirectHiding() {
        guard menuBarEngine is NativeVisibilityEngine else { return }
        audioSafetyTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.menuBarEngine.state != .calibrating && !self.isHidingActive {
                self.stopMonitoringAudio()
            } else if !DirectHidingAudioSafety.canHide() {
                self.expandMenubar()
                NSLog("DirectHiding: released; audio input active or unavailable")
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        audioSafetyTimer = timer
    }

    private func stopMonitoringAudio() {
        audioSafetyTimer?.invalidate()
        audioSafetyTimer = nil
    }

    #if DEBUG && HIDDENBAR_NATIVE_VISIBILITY
    @objc private func toggleDirectHiding() {
        let useDirect = !(menuBarEngine is NativeVisibilityEngine)
        menuBarEngine.expand()
        stopMonitoringAudio()
        companionSpacer?.isVisible = false
        isPlacingCompanion = false
        UserDefaults.standard.set(useDirect, forKey: Self.directHidingKey)
        menuBarEngine = makeSelectedEngine()
        if let overflow = menuBarEngine as? SystemOverflowEngine, UserDefaults.standard.bool(forKey: Self.pairedSpacerKey) {
            overflow.setCompanionSpacer(makeCompanionSpacer())
            scheduleLayoutRefresh()
        }
        updateToggleAppearance(collapsed: false)
        collapseMenuBar()
    }
    #endif

    private func restoreRemovedStatusItems() {
        // Cmd-dragging a status item off the bar is persisted by macOS via
        // autosaveName, leaving the app running but unreachable. These items are
        // the app's only UI, so they self-restore at launch.
        btnExpandCollapse.isVisible = true
        btnSeparate.isVisible = true
        // Create the engine now so one that does not use the separator (macOS 27
        // native hiding) takes it back out before it is ever drawn.
        _ = menuBarEngine
    }

    private func setupUI() {
        if let button = btnSeparate.button {
            button.image = self.imgIconLine
        }
        let menu = self.getContextMenu()
        statusMenu = menu
        btnSeparate.menu = MenuBarEngineFactory.usesSystemOverflow ? nil : menu

        updateAutoHideMenuState()
        
        if let button = btnExpandCollapse.button {
            button.target = self
            
            button.action = #selector(self.btnExpandCollapsePressed(sender:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        updateToggleAppearance(collapsed: false)
        
        btnExpandCollapse.autosaveName = "hiddenbar_expandcollapse";
        btnSeparate.autosaveName = "hiddenbar_separate";
    }

    private func updateToggleAppearance(collapsed: Bool) {
        guard let button = btnExpandCollapse.button else { return }
        if MenuBarEngineFactory.usesSystemOverflow {
            if btnExpandCollapse.length != NSStatusItem.squareLength {
                btnExpandCollapse.length = NSStatusItem.squareLength
            }
            // The engine shows the boundary line only while expanded.
            // This helper must not own the popup: macOS highlights its empty
            // slot as a capsule while an attached status-item menu is open.
            btnSeparate.menu = nil
            btnSeparate.button?.isEnabled = false
            let label = collapsed ? "Expand Menu Bar Items".localized : "Collapse Menu Bar Items".localized
            let image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: label)
            image?.isTemplate = true
            button.image = image ?? Assets.expandImage
            button.toolTip = label
            button.setAccessibilityLabel(label)
        } else {
            // The engine owns the divider's image and enabled state. Restoring
            // them here would redraw the native divider just after collapse.
            btnSeparate.menu = statusMenu
            if btnExpandCollapse.length != NSStatusItem.variableLength {
                btnExpandCollapse.length = NSStatusItem.variableLength
            }
            button.image = collapsed ? Assets.expandImage : Assets.collapseImage
            button.toolTip = nil
            button.setAccessibilityLabel("Toggle Menu Bar Items".localized)
        }
    }

    @objc func btnExpandCollapsePressed(sender: NSButton) {
        // Accessibility activation has no mouse event but is still a toggle.
        guard let event = NSApp.currentEvent else {
            expandCollapseIfNeeded()
            return
        }

        let isOptionKeyPressed = event.modifierFlags.contains(NSEvent.ModifierFlags.option)

        if event.type == NSEvent.EventType.leftMouseUp && !isOptionKeyPressed{
            self.expandCollapseIfNeeded()
        } else if event.type == NSEvent.EventType.rightMouseUp && !isOptionKeyPressed {
            // Right-click opens the same context menu the separator has (#356),
            // making settings reachable from the control everyone clicks.
            // The separators/always-hidden toggle stays on option-click.
            showContextMenu(from: sender)
        } else if MenuBarEngineFactory.usesSystemOverflow {
            expandCollapseIfNeeded()
        } else {
            // Both option+left and option+right land here: separators toggle.
            self.showHideSeparatorsAndAlwayHideArea()
        }
    }

    private func showContextMenu(from button: NSButton) {
        guard let menu = statusMenu else { return }
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) })
            ?? button.window?.screen ?? NSScreen.main else { return }
        #if DEBUG
        if let overflow = menuBarEngine as? SystemOverflowEngine, let width = overflow.requestedWidth {
            overflowWidthMenuItem?.title = String(format: "Hiding Area (%ld pt)".localized, Int(width.rounded()))
        } else {
            overflowWidthMenuItem?.title = "Hiding Area".localized
        }
        let isDirect = menuBarEngine is NativeVisibilityEngine
        for item in overflowOnlyMenuItems { item.isHidden = isDirect }
        directModeMenuItem?.title = (isDirect ? "Use System Overflow" : "Use Direct Hiding (Experimental)").localized
        companionPlacementMenuItem?.title = (isPlacingCompanion
            ? "Save Hiding Boundaries" : "Place Second Hiding Boundary").localized
        #endif
        menu.update()
        let anchor = StatusMenuPlacement.anchor(mouse: mouse, screen: screen.frame,
                                               visibleFrame: screen.visibleFrame,
                                               menuWidth: menu.size.width,
                                               buttonWidth: button.bounds.width,
                                               menuBarHeight: NSStatusBar.system.thickness,
                                               safeAreaTop: screen.safeAreaInsets.top)
        timer?.invalidate()
        isContextMenuOpen = true
        defer {
            isContextMenuOpen = false
            autoCollapseIfNeeded()
        }
        menu.popUp(positioning: nil, at: anchor, in: nil)
    }
    
    func showHideSeparatorsAndAlwayHideArea() {
        Preferences.areSeparatorsHidden ? self.showSeparators() : self.hideSeparators()
        
        if self.isHidingActive {self.expandMenubar()}
    }
    
    private func showSeparators() {
        Preferences.areSeparatorsHidden = false
        
        if !self.isHidingActive {
            menuBarEngine.expand()
        }
        menuBarEngine.updateAlwaysHiddenSection(enabled: Preferences.alwaysHiddenSectionEnabled, separatorHidden: false)
    }
    
    private func hideSeparators() {
        guard self.isBtnAlwaysHiddenValidPosition else {return}
        
        Preferences.areSeparatorsHidden = true
        
        if !self.isHidingActive {
            menuBarEngine.expand()
        }
        menuBarEngine.updateAlwaysHiddenSection(enabled: Preferences.alwaysHiddenSectionEnabled, separatorHidden: true)
    }
    
    func expandCollapseIfNeeded() {
        if isPlacingCompanion {
            finishCompanionPlacement()
            return
        }
        //prevented rapid click cause icon show many in Dock
        if isToggle {return}
        isToggle = true
        (self.isHidingActive || menuBarEngine.state == .calibrating) ? self.expandMenubar() : self.collapseMenuBar()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.isToggle = false
        }
    }
    
    private func collapseMenuBar(allowAuthorizationRequest: Bool = true) {
        if !allowAuthorizationRequest, let direct = menuBarEngine as? NativeVisibilityEngine,
           !direct.accessibilityAuthorized { return }
        guard menuBarEngine.isArrangementValid && !self.isHidingActive else {
            autoCollapseIfNeeded()
            return
        }

        if menuBarEngine is NativeVisibilityEngine, !DirectHidingAudioSafety.canHide() {
            NSLog("DirectHiding: deferred; audio input active or unavailable")
            autoCollapseIfNeeded()
            return
        }
        monitorAudioWhileDirectHiding()
        menuBarEngine.collapse { [weak self] result in
            guard let self = self else { return }
            switch result {
            case .collapsed:
                self.didCollapseMenuBar()
            case .reservationRequested:
                self.timer?.invalidate()
                self.updateToggleAppearance(collapsed: true)
            case .unavailable:
                self.stopMonitoringAudio()
                self.didFailToCollapseMenuBar()
            }
        }
    }

    // Nothing was hidden (the engine cannot hide on this system, or is waiting for
    // a permission), so show the bar as expanded, and restore the activation
    // policy in case the UI had already switched to collapsed.
    private func didFailToCollapseMenuBar() {
        updateToggleAppearance(collapsed: false)
        if Preferences.useFullStatusBarOnExpandEnabled && !MenuBarEngineFactory.usesSystemOverflow {
            NSApp.setActivationPolicy(.regular)
        }
    }

    private func didCollapseMenuBar() {
        timer?.invalidate()
        updateToggleAppearance(collapsed: true)
        if Preferences.useFullStatusBarOnExpandEnabled && !MenuBarEngineFactory.usesSystemOverflow {
            NSApp.setActivationPolicy(.accessory)
            NSApp.deactivate()
        }
    }

    private func expandMenubar() {
        guard self.isHidingActive || menuBarEngine.state == .calibrating else {return}
        menuBarEngine.expand()
        stopMonitoringAudio()
        updateToggleAppearance(collapsed: false)
        autoCollapseIfNeeded()
        
        if Preferences.useFullStatusBarOnExpandEnabled && !MenuBarEngineFactory.usesSystemOverflow {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
            
        }
    }
    
    private func autoCollapseIfNeeded() {
        guard Preferences.isAutoHide, !isPlacingCompanion, !isHidingActive, menuBarEngine.state != .calibrating else {
            timer?.invalidate()
            return
        }
        startTimerToAutoHide()
    }

    private func startTimerToAutoHide() {
        timer?.invalidate()
        self.timer = Timer.scheduledTimer(withTimeInterval: Preferences.numberOfSecondForAutoHide, repeats: false) { [weak self] _ in
            guard let self = self, Preferences.isAutoHide, !self.isHidingActive,
                  self.menuBarEngine.state != .calibrating else { return }
            // Don't yank the bar shut mid-interaction: while the pointer is in the
            // menubar (hovering, clicking, dragging icons), defer and re-arm.
            // Intentionally unbounded; each re-arm invalidates the previous timer,
            // so deferral never accumulates timers.
            if self.isContextMenuOpen || self.isMouseInMenuBar || self.isPreferencesWindowVisible {
                self.startTimerToAutoHide()
            } else {
                self.collapseMenuBar(allowAuthorizationRequest: false)
            }
        }
    }
    
    private func getContextMenu() -> NSMenu {
        let menu = NSMenu()
        
        let prefItem = NSMenuItem(title: "Preferences...".localized, action: #selector(openPreferenceViewControllerIfNeeded), keyEquivalent: "P")
        prefItem.target = self
        menu.addItem(prefItem)
        
        let toggleAutoHideItem = NSMenuItem(title: "Auto Hide Menu Bar Items".localized, action: #selector(toggleAutoHide), keyEquivalent: "t")
        toggleAutoHideItem.target = self
        toggleAutoHideItem.tag = 1
        NotificationCenter.default.addObserver(self, selector: #selector(updateAutoHide), name: .prefsChanged, object: nil)
        menu.addItem(toggleAutoHideItem)

        #if DEBUG
        if MenuBarEngineFactory.usesSystemOverflow {
            menu.addItem(NSMenuItem.separator())
            let widthMenu = NSMenu()
            for (title, action) in [
                ("Hide More Icons", #selector(increaseOverflowWidth)),
                ("Reduce Empty Space", #selector(decreaseOverflowWidth)),
                ("Use Compact Width", #selector(useCompactOverflowWidth)),
                ("Use Adaptive Width", #selector(useAdaptiveOverflowWidth)),
                ("Use One Hiding Boundary", #selector(removeCompanionSpacer))
            ] {
                let item = NSMenuItem(title: title.localized, action: action, keyEquivalent: "")
                item.target = self
                widthMenu.addItem(item)
            }
            let widthItem = NSMenuItem(title: "Hiding Area".localized, action: nil, keyEquivalent: "")
            overflowWidthMenuItem = widthItem
            widthItem.submenu = widthMenu
            menu.addItem(widthItem)
            let placement = NSMenuItem(title: "Place Second Hiding Boundary".localized,
                                       action: #selector(placeCompanionSpacer), keyEquivalent: "")
            placement.target = self
            companionPlacementMenuItem = placement
            menu.addItem(placement)
            let diagnostics = NSMenuItem(title: "Copy Menu Bar Diagnostics".localized,
                                         action: #selector(copyOverflowDiagnostic), keyEquivalent: "")
            diagnostics.target = self
            menu.addItem(diagnostics)
            overflowOnlyMenuItems = [widthItem, placement, diagnostics]
            #if HIDDENBAR_NATIVE_VISIBILITY
            let geometry = NSMenuItem(title: "Enable Menu Bar Measurement".localized,
                                      action: #selector(enableMenuGeometry), keyEquivalent: "")
            geometry.target = self
            menu.addItem(geometry)
            overflowOnlyMenuItems.append(geometry)
            let direct = NSMenuItem(title: "Use Direct Hiding (Experimental)".localized,
                                    action: #selector(toggleDirectHiding), keyEquivalent: "")
            direct.target = self
            directModeMenuItem = direct
            menu.addItem(direct)
            #endif
        }

        #endif
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit".localized, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        
        return menu
    }
    
    private func makeCompanionSpacer() -> NSStatusItem {
        if let companionSpacer { return companionSpacer }
        let item = NSStatusBar.system.statusItem(withLength: SystemOverflowEngine.expandedLength)
        item.autosaveName = "menuhider_overflow_companion"
        companionSpacer = item
        return item
    }

    @objc private func placeCompanionSpacer() {
        if isPlacingCompanion {
            finishCompanionPlacement()
            return
        }
        guard let overflow = menuBarEngine as? SystemOverflowEngine else { return }
        overflow.expand()
        timer?.invalidate()
        isPlacingCompanion = true
        let item = makeCompanionSpacer()
        item.length = NSStatusItem.squareLength
        item.button?.image = NSImage(systemSymbolName: "2.circle", accessibilityDescription: "Second Hiding Boundary".localized)
        item.button?.toolTip = "Drag the second boundary between the line and the arrow with ⌘.".localized
        item.isVisible = true
        updateToggleAppearance(collapsed: false)
    }

    private func finishCompanionPlacement() {
        guard let overflow = menuBarEngine as? SystemOverflowEngine, let companionSpacer else { return }
        guard MenuBarOrder.isItem(companionSpacer, onHiddenSideOf: btnExpandCollapse),
              MenuBarOrder.isItem(btnSeparate, onHiddenSideOf: companionSpacer) else {
            let alert = NSAlert()
            alert.messageText = "Position the Second Hiding Boundary".localized
            alert.informativeText = "Drag the second boundary between the line and the arrow with ⌘.".localized
            alert.runModal()
            return
        }
        overflow.setCompanionSpacer(companionSpacer)
        isPlacingCompanion = false
        UserDefaults.standard.set(true, forKey: Self.pairedSpacerKey)
        collapseMenuBar()
    }

    @objc private func removeCompanionSpacer() {
        guard let overflow = menuBarEngine as? SystemOverflowEngine else { return }
        overflow.expand()
        overflow.setCompanionSpacer(nil)
        companionSpacer?.isVisible = false
        isPlacingCompanion = false
        UserDefaults.standard.removeObject(forKey: Self.pairedSpacerKey)
        updateToggleAppearance(collapsed: false)
        autoCollapseIfNeeded()
    }

    @objc private func copyOverflowDiagnostic() {
        guard let overflow = menuBarEngine as? SystemOverflowEngine else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(overflow.layoutDiagnostic, forType: .string)
    }

    @objc private func increaseOverflowWidth() { adjustOverflowWidth(by: 24) }
    @objc private func decreaseOverflowWidth() { adjustOverflowWidth(by: -24) }
    @objc private func useCompactOverflowWidth() {
        setOverflowFraction(SystemOverflowEngine.compactFraction)
    }

    @objc private func useAdaptiveOverflowWidth() {
        UserDefaults.standard.removeObject(forKey: SystemOverflowEngine.widthFractionPreferenceKey)
        refreshLayout()
    }

    private func adjustOverflowWidth(by delta: CGFloat) {
        guard let overflow = menuBarEngine as? SystemOverflowEngine, let current = overflow.requestedWidth else { return }
        guard let maximum = overflow.maximumWidth else { return }
        let next = min(maximum, max(40, current + delta))
        guard next != current else { return }
        setOverflowFraction(next / maximum)
    }

    private func setOverflowFraction(_ fraction: CGFloat) {
        UserDefaults.standard.set(Double(fraction), forKey: SystemOverflowEngine.widthFractionPreferenceKey)
        refreshLayout()
    }

    private func updateAutoHideMenuState() {
        statusMenu?.item(withTag: 1)?.state = Preferences.isAutoHide ? .on : .off
    }
    
    @objc func updateAutoHide() {
        updateAutoHideMenuState()
        autoCollapseIfNeeded()
    }
    
    @objc func openPreferenceViewControllerIfNeeded() {
        Util.showPrefWindow()
    }
    
    @objc func toggleAutoHide() {
        Preferences.isAutoHide.toggle()
    }


}


//MARK: - Alway hide feature
extension StatusBarController {
    private func setupAlwayHideStatusBar() {
        NotificationCenter.default.addObserver(self, selector: #selector(toggleStatusBarIfNeeded), name: .alwayHideToggle, object: nil)
        toggleStatusBarIfNeeded()
    }
    @objc private func toggleStatusBarIfNeeded() {
        if menuBarEngine.supportsAlwaysHiddenSection && Preferences.alwaysHiddenSectionEnabled {
            if let existing = self.btnAlwaysHidden {
                NSStatusBar.system.removeStatusItem(existing)
            }
            self.btnAlwaysHidden = NSStatusBar.system.statusItem(withLength: 0)
            menuBarEngine.updateAlwaysHiddenSection(enabled: true, separatorHidden: false)
            if let button = btnAlwaysHidden?.button {
                button.image = self.imgIconLine
                button.appearsDisabled = true
            }
            self.btnAlwaysHidden?.autosaveName = "hiddenbar_terminate"
            self.btnAlwaysHidden?.isVisible = true
        } else {
            if let existing = self.btnAlwaysHidden {
                NSStatusBar.system.removeStatusItem(existing)
            }
            self.btnAlwaysHidden = nil
        }
    }
}
