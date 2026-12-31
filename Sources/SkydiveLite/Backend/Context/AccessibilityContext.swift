import AppKit
import ApplicationServices
import Foundation

struct AccessibilitySnapshotResult: Sendable {
    var summaryText: String
    /// Screen-space (top-left origin) rectangles of password/secure text fields to redact.
    var secureFieldRects: [CGRect]
    var appPID: pid_t? = nil
    var appBundleID: String? = nil
}

struct AccessibilityBinding {
    let node: AXUIElement
    let pid: pid_t
    let role: String
    let label: String
    let title: String
    let detail: String
    let frame: CGRect
    let enabled: Bool
}

struct SpeculativeControlMatch: Sendable {
    let elementID: String
    let role: String
    let label: String
    let pid: pid_t
    let frame: CGRect
    let normalizedCenter: CGPoint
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

    static func capture(
        bundleID: String,
        screenBounds: CGRect? = nil,
        includeDock: Bool = true,
        deadlineBudget: TimeInterval = 0.45
    ) -> AccessibilitySnapshotResult {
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
        AXUIElementSetMessagingTimeout(root, 0.35)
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
        let deadline = ProcessInfo.processInfo.systemUptime + deadlineBudget
        // Read the focused window before application menus so hidden menu contents
        // cannot consume the control budget for a deeply nested web UI.
        var visited = 0
        var focusedRef: CFTypeRef?
        let focusedStatus = AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &focusedRef)
        if focusedStatus == .success, let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            let focusedWin = focusedRef as! AXUIElement
            AXUIElementSetMessagingTimeout(focusedWin, 0.35)
            walk(focusedWin, depth: 0, screenBounds: effectiveBounds,
                 lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, deadline: deadline)
            var menuRef: CFTypeRef?
            if ProcessInfo.processInfo.systemUptime < deadline,
               AXUIElementCopyAttributeValue(root, kAXMenuBarAttribute as CFString, &menuRef) == .success,
               let menuRef, CFGetTypeID(menuRef) == AXUIElementGetTypeID() {
                let menuBar = menuRef as! AXUIElement
                AXUIElementSetMessagingTimeout(menuBar, 0.30)
                visited = 0
                walk(menuBar, depth: 0, screenBounds: effectiveBounds,
                     lines: &lines, secureRects: &secureRects, visited: &visited,
                     nodes: &nodes, budget: &budget, deadline: deadline + 0.15)
            }
        } else {
            walk(root, depth: 0, screenBounds: effectiveBounds, lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, deadline: deadline)
        }

        var outputLines = lines

        // When operating on the full screen, also include visible Dock icons (even if Dock is on another monitor)
        if includeDock, bundleID.isEmpty,
           let dock = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.dock" }) {
            let dockRoot = AXUIElementCreateApplication(dock.processIdentifier)
            AXUIElementSetMessagingTimeout(dockRoot, 0.30)
            var dockLines: [String] = []
            collectDockItems(dockRoot, depth: 0, screenBounds: effectiveBounds, lines: &dockLines)
            if !dockLines.isEmpty {
                let compactDock = dockLines.prefix(25).map {
                    $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "DockItem: ", with: "")
                }.joined(separator: " | ")
                outputLines.append("Dock: \(compactDock)")
            }
        }

        // Swap atomically at the end so concurrent reads never see an empty binding map.
        bindings.lock.withLock { bindings.nodes = nodes }
        return AccessibilitySnapshotResult(
            summaryText: outputLines.joined(separator: "\n"),
            secureFieldRects: secureRects,
            appPID: app.processIdentifier,
            appBundleID: app.bundleIdentifier
        )
    }

    /// Resolves a predicted control against the latest live AX binding snapshot.
    /// Enforces strict role filtering, non-secure/enabled checks, and ambiguity rejection.
    static func resolveSpeculativeControl(
        expectedTarget: String?,
        expectedRole: String?,
        kind: ActionKind,
        screenBounds: CGRect
    ) -> SpeculativeControlMatch? {
        guard screenBounds.width > 0, screenBounds.height > 0 else { return nil }

        func normalizeQuery(_ raw: String?) -> String {
            guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                return ""
            }
            if text.hasPrefix("AX"), let colon = text.firstIndex(of: ":") {
                text = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return text.lowercased()
        }

        func compactText(_ text: String) -> String {
            String(text.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation })
        }

        func roleAllowed(_ actualRole: String, expected: String?) -> Bool {
            if kind == .type && !textInputRoles.contains(actualRole) {
                return false
            }
            guard let rawExpected = expected?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !rawExpected.isEmpty else {
                return true
            }
            switch rawExpected {
            case "input", "text", "textfield", "textarea", "search", "composer",
                 "axtextfield", "axtextarea", "axsearchfield", "axcombobox":
                return textInputRoles.contains(actualRole)
            case "button", "axbutton":
                return ["AXButton", "AXPopUpButton", "AXRadioButton", "AXTabButton"].contains(actualRole)
            case "menuitem", "menu_item", "menu", "axmenuitem", "axmenubaritem":
                return ["AXMenuItem", "AXMenuBarItem"].contains(actualRole)
            case "tab", "axtabbutton":
                return ["AXTabButton", "AXRadioButton", "AXButton"].contains(actualRole)
            case "link", "axlink":
                return ["AXLink", "AXButton"].contains(actualRole)
            case "checkbox", "axcheckbox":
                return actualRole == "AXCheckBox"
            case "radio", "axradiobutton":
                return actualRole == "AXRadioButton"
            default:
                return actualRole.caseInsensitiveCompare(rawExpected) == .orderedSame
            }
        }

        func makeMatch(id: String, binding: AccessibilityBinding) -> SpeculativeControlMatch {
            let nx = min(max((binding.frame.midX - screenBounds.minX) / screenBounds.width, 0.0), 1.0)
            let ny = min(max((binding.frame.midY - screenBounds.minY) / screenBounds.height, 0.0), 1.0)
            return SpeculativeControlMatch(
                elementID: id,
                role: binding.role,
                label: binding.label,
                pid: binding.pid,
                frame: binding.frame,
                normalizedCenter: CGPoint(x: nx, y: ny)
            )
        }

        let query = normalizeQuery(expectedTarget)
        let compactQuery = compactText(query)
        let genericInputLabels: Set<String> = ["输入框", "input", "message", "text", "composer", "search"]

        return bindings.lock.withLock {
            let candidates = bindings.nodes.filter { _, b in
                b.enabled
                    && b.role != "AXSecureTextField"
                    && interactiveRoles.contains(b.role)
                    && b.frame.width > 4 && b.frame.height > 4
                    && b.frame.intersects(screenBounds)
                    && roleAllowed(b.role, expected: expectedRole)
            }
            guard !candidates.isEmpty else { return nil }

            // Safe single-text-input match when `.type` omits target or uses a generic placeholder.
            if kind == .type && (query.isEmpty || genericInputLabels.contains(query)) {
                let textInputs = candidates.filter { textInputRoles.contains($0.value.role) }
                if textInputs.count == 1, let only = textInputs.first {
                    return makeMatch(id: only.key, binding: only.value)
                }
                if query.isEmpty {
                    return nil
                }
            }

            guard !query.isEmpty else { return nil }

            var bestTier = 0
            var bestLenDiff = Int.max
            var bestMatches: [(id: String, binding: AccessibilityBinding)] = []

            for (id, binding) in candidates {
                var candidateTier = 0
                var candidateLenDiff = Int.max
                for rawText in [binding.label, binding.title, binding.detail] {
                    let cand = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !cand.isEmpty else { continue }
                    let compactCand = compactText(cand)
                    let tier: Int
                    if cand == query {
                        tier = 3
                    } else if !compactQuery.isEmpty && compactCand == compactQuery {
                        tier = 2
                    } else if query.count >= 2 && (cand.contains(query) || (!compactQuery.isEmpty && compactQuery.count >= 2 && compactCand.contains(compactQuery))) {
                        tier = 1
                    } else {
                        tier = 0
                    }
                    if tier > 0 {
                        let diff = abs(cand.count - query.count)
                        if tier > candidateTier || (tier == candidateTier && diff < candidateLenDiff) {
                            candidateTier = tier
                            candidateLenDiff = diff
                        }
                    }
                }
                guard candidateTier > 0 else { continue }
                if candidateTier > bestTier || (candidateTier == bestTier && candidateLenDiff < bestLenDiff) {
                    bestTier = candidateTier
                    bestLenDiff = candidateLenDiff
                    bestMatches = [(id, binding)]
                } else if candidateTier == bestTier && candidateLenDiff == bestLenDiff {
                    bestMatches.append((id, binding))
                }
            }

            guard !bestMatches.isEmpty else { return nil }
            if bestMatches.count > 1 {
                let firstCenter = CGPoint(x: bestMatches[0].binding.frame.midX, y: bestMatches[0].binding.frame.midY)
                let hasDistinctDuplicate = bestMatches.dropFirst().contains { other in
                    let otherCenter = CGPoint(x: other.binding.frame.midX, y: other.binding.frame.midY)
                    return hypot(otherCenter.x - firstCenter.x, otherCenter.y - firstCenter.y) > 24
                }
                if hasDistinctDuplicate {
                    return nil
                }
            }
            return makeMatch(id: bestMatches[0].id, binding: bestMatches[0].binding)
        }
    }

    /// Returns true only when the target app's currently focused element is an enabled,
    /// non-secure text input control.
    static func hasFocusedNonSecureTextInput(bundleID: String) -> Bool {
        guard AXIsProcessTrusted(), let app = resolveTargetApplication(bundleID: bundleID) else {
            return false
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.20)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
              let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
            return false
        }
        let node = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(node, 0.20)
        var roleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleRef)
        let role = roleRef as? String ?? ""
        var subroleRef: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &subroleRef)
        let subrole = subroleRef as? String ?? ""
        guard role != "AXSecureTextField", subrole != "AXSecureTextField", textInputRoles.contains(role) else {
            return false
        }
        var enabledRef: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXEnabledAttribute as CFString, &enabledRef)
        return (enabledRef as? NSNumber)?.boolValue ?? true
    }

    static func summaryContainsTarget(_ summary: String, target: String) -> Bool {
        let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return false }
        return summary.localizedCaseInsensitiveContains(trimmed)
    }

    /// Lightweight helper that locates visible password/secure text fields without overwriting active `bindings`.
    static func secureFieldRects(bundleID: String) -> [CGRect] {
        guard AXIsProcessTrusted(), let app = resolveTargetApplication(bundleID: bundleID) else {
            return []
        }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        var target: AXUIElement = root
        var focusedRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(root, kAXFocusedWindowAttribute as CFString, &focusedRef) == .success,
           let focusedRef, CFGetTypeID(focusedRef) == AXUIElementGetTypeID() {
            target = (focusedRef as! AXUIElement)
            AXUIElementSetMessagingTimeout(target, 0.25)
        }
        var rects: [CGRect] = []
        var visited = 0
        let deadline = ProcessInfo.processInfo.systemUptime + 0.20

        func scan(_ node: AXUIElement, depth: Int) {
            guard depth < 32, visited < 800, ProcessInfo.processInfo.systemUptime < deadline else { return }
            visited += 1
            AXUIElementSetMessagingTimeout(node, 0.15)
            var roleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
            let role = roleValue as? String ?? ""
            var subroleValue: CFTypeRef?
            if role == "AXTextField" || role == "AXSecureTextField" {
                AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &subroleValue)
                let subrole = subroleValue as? String ?? ""
                if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                    if let frame = elementFrame(node), frame.width > 1, frame.height > 1 {
                        rects.append(frame)
                    }
                    return
                }
            }
            var childrenValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue)
            guard let children = childrenValue as? [AXUIElement] else { return }
            for child in children.prefix(60) {
                scan(child, depth: depth + 1)
            }
        }
        scan(target, depth: 0)
        return rects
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
        AXUIElementSetMessagingTimeout(dockRoot, 0.30)
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var displayCount: UInt32 = 0
        let allScreenBounds: [CGRect]
        if CGGetActiveDisplayList(16, &displays, &displayCount) == .success, displayCount > 0 {
            allScreenBounds = displays.prefix(Int(displayCount)).map { CGDisplayBounds($0).insetBy(dx: 2, dy: 2) }
        } else {
            let fallback = screenBounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : screenBounds
            allScreenBounds = [fallback.insetBy(dx: 2, dy: 2)]
        }

        func search(_ node: AXUIElement, depth: Int) -> CGRect? {
            guard depth < 4 else { return nil }
            AXUIElementSetMessagingTimeout(node, 0.25)
            var roleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
            let role = roleValue as? String ?? ""
            if role == "AXDockItem" {
                var titleValue: CFTypeRef?
                AXUIElementCopyAttributeValue(node, kAXTitleAttribute as CFString, &titleValue)
                let title = (titleValue as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !title.isEmpty, needles.contains(where: { $0 == title }) {
                    if let frame = elementFrame(node),
                       frame.width > 16, frame.height > 16 {
                        let center = CGPoint(x: frame.midX, y: frame.midY)
                        if allScreenBounds.contains(where: { $0.contains(center) }) {
                            return frame
                        }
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
        deadline: TimeInterval
    ) {
        guard depth < 40, visited < 2500, ProcessInfo.processInfo.systemUptime < deadline else { return }
        visited += 1
        AXUIElementSetMessagingTimeout(node, 0.25)

        var roleValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXRoleAttribute as CFString, &roleValue)
        let role = roleValue as? String ?? "element"

        let isTextFieldCandidate = (role == "AXTextField" || role == "AXSecureTextField")
        if isTextFieldCandidate {
            var subroleValue: CFTypeRef?
            AXUIElementCopyAttributeValue(node, kAXSubroleAttribute as CFString, &subroleValue)
            let subrole = subroleValue as? String ?? ""
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                if let rect = elementFrame(node), rect.width > 1, rect.height > 1 {
                    secureRects.append(rect)
                }
                if budget.interactiveCount < budget.maxInteractive {
                    budget.interactiveCount += 1
                    lines.append("AXSecureTextField: [REDACTED]")
                }
                return
            }
        }

        let isMenuNode = (role == "AXMenu" || role == "AXMenuItem")
        let isInteractive = interactiveRoles.contains(role)
        let shouldInspectAttributes = shouldDescribe(role: role)
            && (isInteractive ? budget.interactiveCount < budget.maxInteractive : budget.passiveCount < budget.maxPassive)

        var cachedFrame: CGRect?
        if isMenuNode {
            cachedFrame = elementFrame(node)
            if !isVisibleMenu(frame: cachedFrame, screenBounds: screenBounds) { return }
        }

        if shouldInspectAttributes {
            let frame = cachedFrame ?? elementFrame(node)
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
            let isUnique = isInteractive || !budget.seenLabels.contains(String(trimmed.prefix(60)))

            if isUnique, !trimmed.isEmpty,
               let resolvedFrame = frame,
               let coord = normalizedCenterTag(forFrame: resolvedFrame, in: screenBounds) {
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
                                                 title: title, detail: description,
                                                 frame: resolvedFrame, enabled: enabled)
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
        }

        var childrenValue: CFTypeRef?
        AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenValue)
        guard let children = childrenValue as? [AXUIElement] else { return }
        for child in children.prefix(80) {
            walk(child, depth: depth + 1, screenBounds: screenBounds, lines: &lines, secureRects: &secureRects, visited: &visited,
                 nodes: &nodes, budget: &budget, deadline: deadline)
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
        var sections: [String] = ["Observed UI changes (not task completion):"]
        if !removed.isEmpty {
            sections.append(contentsOf: removed.map { "Removed or changed: \($0)" })
        }
        if !added.isEmpty {
            sections.append(contentsOf: added.map { "Added or changed: \($0)" })
        }
        return sections.joined(separator: "\n")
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
