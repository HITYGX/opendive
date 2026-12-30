import AppKit
import ApplicationServices
import Foundation

struct AccessibilitySnapshotResult: Sendable {
    var summaryText: String
    /// Screen-space (top-left origin) rectangles of password/secure text fields to redact.
    var secureFieldRects: [CGRect]
}

struct AccessibilityBinding {
    let node: AXUIElement
    let pid: pid_t
    let role: String
    let label: String
    let title: String
    let detail: String
}

/// IDs belong to one observation. AX references never enter the model or persistent logs.
private final class AccessibilityBindings: @unchecked Sendable {
    let lock = NSLock()
    var nodes: [String: AccessibilityBinding] = [:]
}

enum AccessibilityContext {
    private static let bindings = AccessibilityBindings()

    static func binding(for id: String) -> AccessibilityBinding? {
        bindings.lock.withLock { bindings.nodes[id] }
    }

    /// Checks whether `target` matches a *different* observed element's label/title while not matching `id`.
    /// Prevents false `stale_target` errors when small models emit a role name (`AXButton`) or translated label,
    /// while still catching genuine ID/label mix-ups between two controls on screen.
    static func conflictingElementID(matchingLabel target: String, excluding id: String) -> String? {
        let needle = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return nil }
        return bindings.lock.withLock {
            if let own = bindings.nodes[id] {
                if needle.caseInsensitiveCompare(own.role) == .orderedSame {
                    return nil
                }
                for ownText in [own.label, own.title, own.detail] where !ownText.isEmpty {
                    if ownText.localizedCaseInsensitiveContains(needle) || needle.localizedCaseInsensitiveContains(ownText) {
                        return nil
                    }
                }
            }
            for (otherID, other) in bindings.nodes where otherID != id && interactiveRoles.contains(other.role) {
                for otherText in [other.label, other.title] where !otherText.isEmpty {
                    if otherText.caseInsensitiveCompare(needle) == .orderedSame {
                        return otherID
                    }
                }
            }
            return nil
        }
    }

    static func clearBindings() {
        bindings.lock.withLock { bindings.nodes.removeAll() }
    }

    /// Resolves the target application, skipping Skydive Lite itself when it holds focus via the floating panel.
    static func resolveTargetApplication(bundleID: String) -> NSRunningApplication? {
        if !bundleID.isEmpty {
            return NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID })
        }
        let ownBundleID = Bundle.main.bundleIdentifier ?? ""
        let ownPID = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication,
           front.processIdentifier != ownPID,
           (ownBundleID.isEmpty || front.bundleIdentifier != ownBundleID) {
            return front
        }
        // Fallback: inspect on-screen normal-layer windows front-to-back to find the real app behind Skydive Lite
        if let infoList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            let ownPID = ProcessInfo.processInfo.processIdentifier
            for win in infoList {
                guard let layer = win[kCGWindowLayer as String] as? Int, layer == 0,
                      let pid = win[kCGWindowOwnerPID as String] as? pid_t, pid != ownPID,
                      let bounds = win[kCGWindowBounds as String] as? [String: Any],
                      let width = bounds["Width"] as? Double, width > 100,
                      let height = bounds["Height"] as? Double, height > 100,
                      let app = NSRunningApplication(processIdentifier: pid),
                      app.activationPolicy == .regular else { continue }
                return app
            }
        }
        return NSWorkspace.shared.frontmostApplication
    }

    static func capture(bundleID: String, screenBounds: CGRect? = nil) -> AccessibilitySnapshotResult {
        clearBindings()
        guard AXIsProcessTrusted() else {
            return AccessibilitySnapshotResult(
                summaryText: "Accessibility permission is not enabled.",
                secureFieldRects: []
            )
        }

        guard let app = resolveTargetApplication(bundleID: bundleID) else {
            return AccessibilitySnapshotResult(
                summaryText: "Target application is unavailable.",
                secureFieldRects: []
            )
        }

        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.4)
        // Prompt Electron/Chromium/WebKit apps to expose their full internal accessibility tree.
        _ = AXUIElementSetAttributeValue(root, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        let effectiveBounds = (screenBounds != nil && !screenBounds!.isEmpty)
            ? screenBounds!
            : CGDisplayBounds(CGMainDisplayID())
        let localizedName = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "unknown"
        let bundleFileName = app.bundleURL?.deletingPathExtension().lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleIDStr = app.bundleIdentifier ?? "unknown"
        var appNames: [String] = [localizedName]
        if let bundleFileName, !bundleFileName.isEmpty,
           !appNames.contains(where: { $0.caseInsensitiveCompare(bundleFileName) == .orderedSame }) {
            appNames.append(bundleFileName)
        }
        if bundleIDStr == "com.openai.codex",
           !appNames.contains(where: { $0.caseInsensitiveCompare("Codex") == .orderedSame }) {
            appNames.append("Codex")
        }
        var lines: [String] = [
            "Frontmost app (ALREADY OPEN & ACTIVE): \(appNames.joined(separator: " / ")) [bundleID: \(bundleIDStr)]"
        ]
        var secureRects: [CGRect] = []
        var nodes: [String: AccessibilityBinding] = [:]
        var budget = WalkBudget()
        let observationID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(4)).lowercased()
        // Read the focused window before application menus so hidden menu contents
        // cannot consume the control budget for a deeply nested web UI.
        var visited = 0
        var focusedRef: CFTypeRef?
        let focusedStatus = AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &focusedRef)
        if focusedStatus == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let focusedWin = focusedRef as! AXUIElement
            AXUIElementSetMessagingTimeout(focusedWin, 0.4)
            walk(focusedWin, depth: 0, screenBounds: effectiveBounds,
                 lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, observationID: observationID)
            var menuRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(root, kAXMenuBarAttribute as CFString, &menuRef) == .success,
               let menuRef, CFGetTypeID(menuRef) == AXUIElementGetTypeID() {
                let menuBar = menuRef as! AXUIElement
                AXUIElementSetMessagingTimeout(menuBar, 0.4)
                visited = 0
                walk(menuBar, depth: 0, screenBounds: effectiveBounds,
                     lines: &lines, secureRects: &secureRects, visited: &visited,
                     nodes: &nodes, budget: &budget, observationID: observationID)
            }
        } else {
            walk(root, depth: 0, screenBounds: effectiveBounds, lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, observationID: observationID)
        }

        var outputLines = lines

        // When operating on the full screen, also include visible Dock icons (even if Dock is on another monitor)
        if bundleID.isEmpty,
           let dock = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) {
            let dockRoot = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(dockRoot, 0.4)
            var dockLines: [String] = []
            collectDockItems(dockRoot, depth: 0, screenBounds: effectiveBounds, lines: &dockLines)
            if !dockLines.isEmpty {
                let compactDock = dockLines.prefix(25).map {
                    $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "DockItem: ", with: "")
                }.joined(separator: " | ")
                outputLines.append("Dock: \(compactDock)")
            }
        }

        bindings.lock.withLock { bindings.nodes = nodes }
        return AccessibilitySnapshotResult(
            summaryText: outputLines.joined(separator: "\n"),
            secureFieldRects: secureRects
        )
    }

    /// Returns the on-screen frame of a visible Dock icon matching any of `aliases`,
    /// or `nil` when the Dock is auto-hidden or the app is not currently on the Dock.
    static func visibleDockItemFrame(matchingAliases aliases: [String], in screenBounds: CGRect) -> CGRect? {
        if UserDefaults(suiteName: "com.apple.dock")?.bool(forKey: "autohide") == true {
            return nil
        }
        guard AXIsProcessTrusted(),
              let dock = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) else {
            return nil
        }
        let needles = aliases
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        guard !needles.isEmpty else { return nil }
        let dockRoot = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(dockRoot, 0.35)
        let effectiveBounds = screenBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : screenBounds
        let visibleBounds = effectiveBounds.insetBy(dx: 2, dy: 2)

        func search(_ node: AXUIElement, depth: Int) -> CGRect? {
            guard depth < 4 else { return nil }
            var roleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
            let role = roleValue as? String ?? ""
            if role == "AXDockItem" {
                var titleValue: CFTypeRef?
                AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &titleValue)
                let title = (titleValue as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !title.isEmpty, needles.contains(where: { $0 == title }) {
                    if let frame = elementFrame(node),
                       frame.width > 16, frame.height > 16,
                       visibleBounds.contains(CGPoint(x: frame.midX, y: frame.midY)) {
                        return frame
                    }
                }
                return nil
            }
            var childrenValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue)
            guard let children = childrenValue as? [AXUIElement] else { return nil }
            for child in children.prefix(80) {
                if let match = search(child, depth: depth + 1) { return match }
            }
            return nil
        }

        return search(dockRoot, depth: 0)
    }

    private static func collectDockItems(
        _ node: AXUIElement,
        depth: Int,
        screenBounds: CGRect,
        lines: inout [String]
    ) {
        guard depth < 4, lines.count < 60 else { return }
        var roleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
        let role = roleValue as? String ?? ""
        if role == "AXDockItem" {
            var titleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &titleValue)
            let title = (titleValue as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                if let coord = normalizedCenterTag(for: node, in: screenBounds) {
                    lines.append("  DockItem: \(title) \(coord)")
                }

            }
            return
        }
        var childrenValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue)
        guard let children = childrenValue as? [AXUIElement] else { return }
        for child in children.prefix(80) {
            collectDockItems(child, depth: depth + 1, screenBounds: screenBounds, lines: &lines)
        }
    }

    private static func normalizedCenterTag(forFrame frame: CGRect?, in bounds: CGRect) -> String? {
        guard bounds.width > 0, bounds.height > 0,
              let frame,
              frame.width > 1, frame.height > 1 else { return nil }
        let nx = (frame.midX - bounds.minX) / bounds.width
        let ny = (frame.midY - bounds.minY) / bounds.height
        guard (0.0...1.0).contains(nx), (0.0...1.0).contains(ny) else { return nil }
        return String(format: "@(%.3f,%.3f)", nx, ny)
    }

    private static func normalizedCenterTag(for node: AXUIElement, in bounds: CGRect) -> String? {
        normalizedCenterTag(forFrame: elementFrame(node), in: bounds)
    }

    private struct WalkBudget {
        var interactiveCount = 0
        var passiveCount = 0
        var seenLabels: Set<String> = []
        let maxInteractive = 90
        let maxPassive = 14
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuBarItem", "AXTextField", "AXTextArea",
        "AXSearchField", "AXPopUpButton", "AXCheckBox", "AXRadioButton",
        "AXLink", "AXTabButton", "AXComboBox", "AXSlider"
    ]

    private static let textInputRoles: Set<String> = [
        "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"
    ]

    private static func walk(
        _ node: AXUIElement,
        depth: Int,
        screenBounds: CGRect,
        lines: inout [String],
        secureRects: inout [CGRect],
        visited: inout Int,
        nodes: inout [String: AccessibilityBinding],
        budget: inout WalkBudget,
        observationID: String
    ) {
        guard depth < 40, visited < 2500 else { return }
        visited += 1

        var roleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
        let role = roleValue as? String ?? "element"
        let frame = elementFrame(node)
        if (role == "AXMenu" || role == "AXMenuItem"),
           !isVisibleMenu(frame: frame, screenBounds: screenBounds) { return }

        var subroleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &subroleValue)
        let subrole = subroleValue as? String ?? ""

        let isSecure = role == "AXSecureTextField" || subrole == "AXSecureTextField"
        if isSecure {
            if let rect = frame, rect.width > 1, rect.height > 1 {
                secureRects.append(rect)
            }
            if budget.interactiveCount < budget.maxInteractive {
                budget.interactiveCount += 1
                lines.append("AXSecureTextField: [REDACTED]")
            }
            return
        }

        var titleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &titleValue)
        var descValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXDescriptionAttribute as CFString, &descValue)
        var valueValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXValueAttribute as CFString, &valueValue)

        let labels = [titleValue, descValue, valueValue].compactMap { value -> String? in
            guard let text = value as? String else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let trimmed = labels.first ?? (textInputRoles.contains(role) ? "(unlabelled \(role))" : "")
        let isInteractive = interactiveRoles.contains(role)
        let withinBudget: Bool = {
            if isInteractive {
                return budget.interactiveCount < budget.maxInteractive
            }
            guard budget.passiveCount < budget.maxPassive else { return false }
            return !budget.seenLabels.contains(String(trimmed.prefix(60)))
        }()

        if withinBudget, shouldDescribe(role: role), !trimmed.isEmpty,
           let coord = normalizedCenterTag(forFrame: frame, in: screenBounds) {
            let value = (valueValue as? String) ?? (valueValue as? NSNumber)?.stringValue
            var selectedRef: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXSelectedAttribute as CFString, &selectedRef)
            let selected = (selectedRef as? NSNumber)?.boolValue
            let detail = stateDetails(label: trimmed, description: descValue as? String, value: value, selected: selected)
            let id = "\(nodes.count + 1)"
            var enabledRef: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXEnabledAttribute as CFString, &enabledRef)
            let enabled = (enabledRef as? NSNumber)?.boolValue ?? true
            let title = titleValue as? String ?? ""
            let description = descValue as? String ?? ""
            var pid: pid_t = 0
            AXUIElementGetPid(node, &pid)
            nodes[id] = AccessibilityBinding(node: node, pid: pid, role: role, label: trimmed,
                                              title: title, detail: description)
            let maxLabelLen = isInteractive ? 80 : 60
            let disabledTag = enabled ? "" : " [enabled=false]"
            lines.append("[id=\(id)] \(role): \(trimmed.prefix(maxLabelLen))\(detail)\(disabledTag) \(coord)")
            if isInteractive {
                budget.interactiveCount += 1
                budget.seenLabels.insert(String(trimmed.prefix(60)))
            } else {
                budget.passiveCount += 1
                budget.seenLabels.insert(String(trimmed.prefix(60)))
            }
        }

        var childrenValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue)
        guard let children = childrenValue as? [AXUIElement] else { return }
        for child in children.prefix(80) {
            walk(child, depth: depth + 1, screenBounds: screenBounds, lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, observationID: observationID)
        }
    }

    static func stateDetails(label: String, description: String?, value: String?, selected: Bool?) -> String {
        var parts: [String] = []
        if let description, !description.isEmpty, description != label { parts.append("desc=\(description.prefix(80))") }
        if let value, !value.isEmpty, value != label { parts.append("value=\(value.prefix(80))") }
        if selected == true { parts.append("selected=true") }
        return parts.isEmpty ? "" : " [\(parts.joined(separator: "; "))]"
    }

    /// Compare UI facts independently of pointer coordinates or presentation order.
    static func changes(from previous: String, to current: String) -> String? {
        func facts(_ summary: String) -> Set<String> {
            Set(summary.components(separatedBy: "\n").filter { !$0.isEmpty }.map { raw in
                var line = raw
                if line.hasPrefix("[id="), let end = line.range(of: "] ") { line = String(line[end.upperBound...]) }
                if let range = line.range(of: " @(", options: .backwards) { return String(line[..<range.lowerBound]) }
                return line
            })
        }
        let before = facts(previous)
        let after = facts(current)
        let removed = before.subtracting(after).sorted().prefix(12)
        let added = after.subtracting(before).sorted().prefix(12)
        guard !removed.isEmpty || !added.isEmpty else { return nil }
        return "Observed UI changes (not task completion):\n"
            + removed.map { "Removed or changed: \($0)" }.joined(separator: "\n")
            + "\n" + added.map { "Added or changed: \($0)" }.joined(separator: "\n")
    }

    static func isVisibleMenu(frame: CGRect?, screenBounds: CGRect) -> Bool {
        guard let frame, frame.width > 1, frame.height > 1 else { return false }
        return frame.intersects(screenBounds)
    }

    static func shouldDescribe(role: String) -> Bool {
        ["AXWindow", "AXButton", "AXMenuItem", "AXMenuBarItem", "AXTextField", "AXTextArea",
         "AXSearchField", "AXPopUpButton", "AXCheckBox", "AXRadioButton", "AXLink", "AXTabButton",
         "AXComboBox", "AXStaticText", "AXHeading", "AXSlider", "AXScrollArea", "AXScrollBar"].contains(role)
    }

    static func elementFrame(_ node: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(node, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posAX = posRef, let sizeAX = sizeRef,
              CFGetTypeID(posAX) == AXValueGetTypeID(),
              CFGetTypeID(sizeAX) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posAX as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeAX as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }
}
