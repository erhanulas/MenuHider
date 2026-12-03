//
//  MenuBarEngineFactory.swift
//  Hidden Bar
//
//  Copyright © 2026 Dwarves Foundation. All rights reserved.
//

import Foundation

// The single place that picks a hiding mechanism for the running OS.
enum MenuBarEngineFactory {
    static var usesSystemOverflow: Bool {
        usesSystemOverflow(on: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    }

    static func usesSystemOverflow(on majorVersion: Int) -> Bool {
        // Space reservation preserves activity-based system controls, including
        // the microphone control, without an assessment visibility restriction.
        return majorVersion >= 27
    }

    static func make(items: MenuBarItemProvider,
                     osMajorVersion: Int = ProcessInfo.processInfo.operatingSystemVersion.majorVersion) -> MenuBarEngine {
        if usesSystemOverflow(on: osMajorVersion) {
            return SystemOverflowEngine(items: items)
        }
        items.separatorItem.isVisible = true
        return LegacyLengthEngine(items: items)
    }
}
