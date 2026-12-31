import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import OSLog

enum ExecutionInterruption: LocalizedError, Sendable {
    case cancelled
    case userTakeover
    case blocked(String)

    var errorDescription: String? {
        switch self {
        case .cancelled: return "任务已取消。"
        case .userTakeover: return "检测到鼠标或键盘操作，已暂停执行并交还控制权。"
        case .blocked(let reason): return reason
        }
    }
}

/// Monitors external user mouse/keyboard activity during automated execution.
/// Ignores synthetic CGEvents tagged with `ActionExecutor.syntheticEventTag` so the agent
/// never falsely triggers takeover on its own keystrokes or mouse clicks.
@MainActor
final class UserTakeoverMonitor {
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private var monitorID: UUID?
    private var expectedCursor: CGPoint?
    var isAgentMovingPointer = false
    private(set) var triggered = false
    var onInput: (@Sendable () -> Void)?
    private let enabled: Bool

    init(enabled: Bool) {
        self.enabled = enabled
    }

    deinit {
        let gm = globalMonitor
        let lm = localMonitor
        if gm != nil || lm != nil {
            if Thread.isMainThread {
                if let gm { NSEvent.removeMonitor(gm) }
                if let lm { NSEvent.removeMonitor(lm) }
            } else {
                DispatchQueue.main.async {
                    if let gm { NSEvent.removeMonitor(gm) }
                    if let lm { NSEvent.removeMonitor(lm) }
                }
            }
        }
    }

    func start() {
        guard enabled else { return }
        guard monitorID == nil else { return }
        stop()
        triggered = false
        expectedCursor = currentMouseLocation()
        let id = UUID()
        monitorID = id
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown,
                                             .otherMouseDown, .scrollWheel, .leftMouseDragged,
                                             .rightMouseDragged, .otherMouseDragged, .mouseMoved]
        let observe: (NSEvent) -> Void = { [weak self] event in
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) != ActionExecutor.syntheticEventTag else { return }
            let mouseMoved = event.type == .mouseMoved
            Task { @MainActor [weak self] in
                guard let self, self.monitorID == id, !self.triggered else { return }
                if mouseMoved, !self.checkTakeover() { return }
                self.triggered = true
                self.onInput?()
            }
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events, handler: observe)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { event in
            observe(event)
            return event
        }
    }

    func updateExpectedCursor(_ point: CGPoint) {
        expectedCursor = point
    }

    func checkTakeover() -> Bool {
        guard enabled else { return false }
        if triggered { return true }
        // During active synthetic pointer glides, rely on untagged NSEvent detection
        // rather than comparing async CGEvent locations (which can lag >20pt on ProMotion/fast glides).
        if isAgentMovingPointer { return false }
        if let expected = expectedCursor, let current = currentMouseLocation() {
            let dx = current.x - expected.x
            let dy = current.y - expected.y
            if hypot(dx, dy) > 28 {
                triggered = true
                return true
            }
        }
        return false
    }

    func stop() {
        monitorID = nil
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        expectedCursor = nil
    }

    private func currentMouseLocation() -> CGPoint? {
        CGEvent(source: nil)?.location
    }
}

enum ActionExecutor {
    @TaskLocal static var onClickFeedback: (@MainActor @Sendable (String) -> Void)?

    static func clickTargetMatches(expected: String?, actualLabels: [String]) -> Bool {
        guard let expected, !expected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return true }
        let query = sanitizeAXQuery(expected).lowercased().filter { !$0.isWhitespace && !$0.isPunctuation }
        let labels = actualLabels.map { $0.lowercased().filter { !$0.isWhitespace && !$0.isPunctuation } }
            .filter { !$0.isEmpty }
        guard !labels.isEmpty else { return true }
        return labels.contains { query == $0 || query.contains($0) || $0.contains(query) }
    }

    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "ActionExecutor")
    static let syntheticEventTag: Int64 = 0x534B5944 // "SKYD"

    /// Verifies that `target.windowNumber` still exists on-screen and has not moved/resized
    /// since capture (> 8pt). Uses CGWindowList directly so macOS Save/Open sheets, popovers,
    /// and XPC dialogs (which do not appear in `kAXWindowsAttribute`) validate reliably.
    @MainActor
    static func liveCapturedWindowFrame(for target: CapturedTarget) throws -> CGRect {
        guard AXIsProcessTrusted() else { throw AgentError.accessibility }
        guard let winNum = target.windowNumber else {
            throw AgentError.targetWindowUnavailable("缺少目标窗口编号")
        }
        guard let live = ScreenCaptureService.liveWindowInfo(for: winNum) else {
            throw AgentError.targetContextChanged("窗口 #\(winNum) 已关闭或不再可见")
        }
        if let capturedFrame = target.windowFrame {
            let moved = abs(live.frame.origin.x - capturedFrame.origin.x) > 8.0
                || abs(live.frame.origin.y - capturedFrame.origin.y) > 8.0
                || abs(live.frame.width - capturedFrame.width) > 8.0
                || abs(live.frame.height - capturedFrame.height) > 8.0
            if moved {
                throw AgentError.targetWindowMoved("窗口 #\(winNum) 位置或尺寸已变化")
            }
        }
        return live.frame
    }

    /// Checks that the captured process and window still exist and haven't moved since observation.
    @MainActor
    static func validateCapturedTarget(_ target: CapturedTarget?) throws {
        guard let target, let pid = target.appPID else { return }
        guard NSRunningApplication(processIdentifier: pid) != nil else { throw AgentError.noTargetApp }
        guard target.windowNumber != nil else { return }
        _ = try liveCapturedWindowFrame(for: target)
    }

    @MainActor
    static func perform(
        _ action: PlannedAction,
        screenBounds: CGRect,
        capturedTarget: CapturedTarget? = nil,
        settings: BackendSettings,
        takeoverMonitor: UserTakeoverMonitor
    ) async throws {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw AgentError.accessibility }
        if takeoverMonitor.checkTakeover() { throw ExecutionInterruption.userTakeover }

        logger.info("Executing kind=\(action.kind.rawValue, privacy: .public) target=\(action.target ?? "-", privacy: .public) bounds=\(Int(screenBounds.origin.x)),\(Int(screenBounds.origin.y)),\(Int(screenBounds.width))x\(Int(screenBounds.height))")

        switch action.kind {
        case .openApp:
            try await openAppHumanLike(
                action.value ?? "",
                screenBounds: screenBounds,
                settings: settings,
                monitor: takeoverMonitor
            )
            apiFeedback("human-open-app", action: action)
        case .wait:
            let seconds = action.seconds ?? 0.1
            try await sleepCheckingTakeover(seconds: seconds.isFinite ? min(max(seconds, 0.05), 15.0) : 0.1,
                                           monitor: takeoverMonitor)
        case .pressElement, .focusElement, .click, .doubleClick, .rightClick:
            let targetPoint: CGPoint
            var resolvedNode: AXUIElement?
            if let id = action.elementID, !id.isEmpty {
                let node = try apiTarget(
                    action,
                    bounds: screenBounds,
                    capturedTarget: capturedTarget,
                    isAppScoped: settings.sharedCaptureSource == "app"
                )
                if let frame = AccessibilityContext.elementFrame(node),
                   frame.width > 1, frame.height > 1 {
                    resolvedNode = node
                    targetPoint = humanAimPoint(in: frame)
                } else if let fallback = resolveFallbackPoint(for: action, in: screenBounds) {
                    try verifyPointIsNotSecureField(fallback, appPID: capturedTarget?.appPID)
                    targetPoint = fallback
                } else {
                    throw AgentError.targetContextChanged("无法定位目标控件坐标，请重新观察")
                }
            } else if let fallback = resolveFallbackPoint(for: action, in: screenBounds) {
                try verifyPointIsNotSecureField(fallback, appPID: capturedTarget?.appPID)
                targetPoint = fallback
            } else {
                throw AgentError.targetContextChanged("无法定位目标控件坐标，请重新观察")
            }
            let clickKind: ActionKind = (action.kind == .doubleClick || action.kind == .rightClick) ? action.kind : .click
            try await sendMouseClick(at: targetPoint, kind: clickKind, settings: settings, monitor: takeoverMonitor)
            apiFeedback("cg-\(clickKind.rawValue)", action: action, node: resolvedNode)
        case .type:
            let text = action.value ?? ""
            var resolvedNode: AXUIElement?
            if let id = action.elementID, !id.isEmpty {
                let node = try apiTarget(
                    action,
                    bounds: screenBounds,
                    capturedTarget: capturedTarget,
                    allowFocused: false,
                    isAppScoped: settings.sharedCaptureSource == "app"
                )
                resolvedNode = node
                // Only click to focus when the element is an actual leaf text control;
                // never click the geometric center of a canvas/scroll container (which would
                // clobber an already-placed caret inside PowerPoint/Figma/Docs/Web areas).
                if isTextNode(node),
                   let frame = AccessibilityContext.elementFrame(node),
                   frame.width > 1, frame.height > 1 {
                    try await sendMouseClick(at: humanAimPoint(in: frame), kind: .click, settings: settings, monitor: takeoverMonitor)
                    try await sleepCheckingTakeover(seconds: Double.random(in: 0.10...0.16), monitor: takeoverMonitor)
                }
            } else if let explicitPoint = try? resolvePoint(for: action, in: screenBounds) {
                try verifyPointIsNotSecureField(explicitPoint, appPID: capturedTarget?.appPID)
                try await sendMouseClick(at: explicitPoint, kind: .click, settings: settings, monitor: takeoverMonitor)
                try await sleepCheckingTakeover(seconds: Double.random(in: 0.10...0.16), monitor: takeoverMonitor)
            }
            try verifyFocusedElementIsNotSecureField(appPID: capturedTarget?.appPID)
            try await sendUnicodeText(text, settings: settings, monitor: takeoverMonitor)
            try await sleepCheckingTakeover(seconds: Double.random(in: 0.06...0.11), monitor: takeoverMonitor)
            apiFeedback("cg-type", action: action, node: resolvedNode)
        case .key:
            try await sendKeyName(action.value ?? "", monitor: takeoverMonitor)
            apiFeedback("cg-key", action: action)
        case .hotkey:
            try await sendHotkey(action.value ?? "", monitor: takeoverMonitor)
            apiFeedback("cg-hotkey", action: action)
        case .scroll:
            let point = resolveFallbackPoint(for: action, in: screenBounds)
            try await sendScroll(deltaY: action.deltaY ?? -3, at: point, settings: settings, monitor: takeoverMonitor)
            apiFeedback("cg-scroll", action: action)
        case .drag:
            guard let fx = action.fromX, let fy = action.fromY,
                  let tx = action.toX, let ty = action.toY,
                  screenBounds.width > 0, screenBounds.height > 0 else {
                throw AgentError.invalidAction("拖拽坐标无效")
            }
            let startPoint = CGPoint(x: screenBounds.minX + CGFloat(fx) * screenBounds.width,
                                     y: screenBounds.minY + CGFloat(fy) * screenBounds.height)
            let endPoint = CGPoint(x: screenBounds.minX + CGFloat(tx) * screenBounds.width,
                                   y: screenBounds.minY + CGFloat(ty) * screenBounds.height)
            try verifyPointIsNotSecureField(startPoint, appPID: capturedTarget?.appPID)
            try verifyPointIsNotSecureField(endPoint, appPID: capturedTarget?.appPID)
            try await sendMouseDrag(from: startPoint, to: endPoint, settings: settings, monitor: takeoverMonitor)
            apiFeedback("cg-drag", action: action)
        }
    }

    // MARK: - Direct accessibility execution (no mouse or keyboard events)

    private static func apiValue(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func apiElement(_ node: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = apiValue(node, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func apiActions(_ node: AXUIElement) -> [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(node, &names) == .success else { return [] }
        return names as? [String] ?? []
    }

    private static func isTextNode(_ node: AXUIElement) -> Bool {
        ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"].contains(apiValue(node, kAXRoleAttribute) as? String ?? "")
    }

    private static func requireOrdinaryEnabledNode(_ node: AXUIElement) throws {
        let role = apiValue(node, kAXRoleAttribute) as? String ?? ""
        let subrole = apiValue(node, kAXSubroleAttribute) as? String ?? ""
        guard !role.isEmpty else { throw AgentError.targetContextChanged("控件已失效") }
        guard role != "AXSecureTextField", subrole != "AXSecureTextField" else {
            throw ExecutionInterruption.blocked("禁止自动操作密码或敏感凭据控件")
        }
        if (apiValue(node, kAXEnabledAttribute) as? NSNumber)?.boolValue == false {
            throw AgentError.targetContextChanged("目标控件当前不可用")
        }
    }

    static func bindingMatchesTarget(_ expected: String?, role: String = "", label: String, title: String, detail: String) -> Bool {
        guard let expected else { return true }
        let trimmed = expected.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if !role.isEmpty, trimmed.caseInsensitiveCompare(role) == .orderedSame {
            return true
        }
        return clickTargetMatches(expected: trimmed, actualLabels: [label, title, detail])
    }

    @MainActor
    private static func apiTarget(_ action: PlannedAction, bounds: CGRect, capturedTarget: CapturedTarget?,
                                  allowFocused: Bool = false, isAppScoped: Bool = false) throws -> AXUIElement {
        let node: AXUIElement
        var bindingIsMenu = false
        var resolvedFromCurrentBinding = false
        var bindingPID: pid_t = 0
        if let id = action.elementID, !id.isEmpty {
            guard let binding = AccessibilityContext.binding(for: id) else {
                throw AgentError.targetContextChanged("stale_target: 控件编号不属于当前观察，请使用新列表")
            }
            node = binding.node
            bindingPID = binding.pid
            resolvedFromCurrentBinding = true
            AXUIElementSetMessagingTimeout(node, 0.4)
            bindingIsMenu = ["AXMenuBarItem", "AXMenuItem"].contains(binding.role)
            guard (apiValue(node, kAXRoleAttribute) as? String) == binding.role,
                  (apiValue(node, kAXTitleAttribute) as? String ?? "") == binding.title,
                  (apiValue(node, kAXDescriptionAttribute) as? String ?? "") == binding.detail else {
                throw AgentError.targetContextChanged("stale_target: 控件标识已变化")
            }
            guard Self.bindingMatchesTarget(action.target, role: binding.role, label: binding.label,
                                            title: binding.title, detail: binding.detail)
                  || AccessibilityContext.conflictingElementID(matchingLabel: action.target ?? "", excluding: id) == nil else {
                throw AgentError.targetContextChanged("stale_target: 控件编号与模型指定标签不匹配")
            }
        } else if let x = action.x, let y = action.y, x.isFinite, y.isFinite,
                  (0...1).contains(x), (0...1).contains(y) {
            let point = try resolvePoint(for: action, in: bounds)
            // Query the target application's own AX tree directly so our always-on floating panel
            // never intercepts hit-testing when a target control sits underneath it.
            let axRoot: AXUIElement = {
                if let targetPID = capturedTarget?.appPID {
                    return AXUIElementCreateApplication(targetPID)
                }
                return AXUIElementCreateSystemWide()
            }()
            AXUIElementSetMessagingTimeout(axRoot, 0.4)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(axRoot, Float(point.x), Float(point.y), &hit) == .success,
                  let hit else { throw AgentError.targetContextChanged("坐标处没有可操作的辅助功能控件") }
            var candidate = hit
            var match: AXUIElement?
            let containerRoles: Set<String> = ["AXWindow", "AXScrollArea", "AXWebArea", "AXApplication", "AXSplitGroup"]
            for _ in 0..<12 {
                let candidateRole = apiValue(candidate, kAXRoleAttribute) as? String ?? ""
                if !containerRoles.contains(candidateRole) {
                    let labels = [kAXTitleAttribute, kAXDescriptionAttribute]
                        .compactMap { apiValue(candidate, $0) as? String }
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let expectedEmpty = (action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if !labels.isEmpty || expectedEmpty,
                       (expectedEmpty || !labels.isEmpty),
                       clickTargetMatches(expected: action.target, actualLabels: labels),
                       (!apiActions(candidate).isEmpty || isTextNode(candidate)) {
                        match = candidate; break
                    }
                }
                guard let parent = apiElement(candidate, kAXParentAttribute) else { break }
                candidate = parent
            }
            guard let match else { throw AgentError.targetContextChanged("坐标处控件与预期标签不符或未提供操作 API") }
            node = match
        } else if allowFocused, let pid = capturedTarget?.appPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let focused = apiElement(AXUIElementCreateApplication(pid), kAXFocusedUIElementAttribute) {
            node = focused
        } else {
            throw AgentError.targetContextChanged("动作需要当前观察的 element_id")
        }
        try requireOrdinaryEnabledNode(node)
        if isSecureNodeOrAncestor(node) {
            throw ExecutionInterruption.blocked("禁止自动操作密码或敏感凭据控件")
        }
        var pid: pid_t = 0
        guard AXUIElementGetPid(node, &pid) == .success else {
            throw AgentError.targetContextChanged("无法确认目标控件所属进程")
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        guard pid != ownPID else {
            throw AgentError.targetContextChanged("目标控件属于助手自身，已跳过")
        }
        if resolvedFromCurrentBinding {
            // Verified bindings captured from this turn's AX tree may legitimately belong to
            // modal onboarding windows or XPC sheets (e.g. App Store install dialogs) whose
            // owner PID differs from a background layer-0 window.
            if isAppScoped, let boundPID = capturedTarget?.appPID, pid != boundPID, pid != bindingPID {
                throw AgentError.targetContextChanged("控件不属于绑定应用")
            }
        } else {
            guard pid == (capturedTarget?.appPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier) else {
                throw AgentError.targetContextChanged("控件不属于绑定应用")
            }
        }
        guard let frame = AccessibilityContext.elementFrame(node), frame.width > 1, frame.height > 1 else {
            throw AgentError.targetContextChanged("目标控件没有可见区域")
        }
        if !bindingIsMenu {
            if resolvedFromCurrentBinding {
                if !bounds.isEmpty && !bounds.intersects(frame) {
                    throw AgentError.targetContextChanged("目标控件不在当前屏幕范围内")
                }
            } else if let capturedTarget, capturedTarget.windowNumber != nil,
                      (isAppScoped || pid == capturedTarget.appPID) {
                let liveFrame = try liveCapturedWindowFrame(for: capturedTarget)
                guard liveFrame.intersects(frame) else {
                    throw AgentError.targetContextChanged("目标控件已移出绑定窗口")
                }
            }
        }
        return node
    }

    @MainActor
    private static func apiFeedback(_ method: String, action: PlannedAction, node: AXUIElement? = nil) {
        let label = node.flatMap { apiValue($0, kAXTitleAttribute) as? String }
            ?? node.flatMap { apiValue($0, kAXDescriptionAttribute) as? String } ?? action.target ?? ""
        let feedback = "Execution feedback: \(method) was accepted for \(label); the UI effect is unverified. Inspect the next observation before continuing or retrying."
        onClickFeedback?(feedback)
        ExecutionTrace.current?.record("api_execution", ["method": method, "element_id": action.elementID ?? "", "label": label])
    }

    @MainActor
    static func sleepCheckingTakeover(seconds: TimeInterval, monitor: UserTakeoverMonitor) async throws {
        guard seconds > 0 else { return }
        let slice: TimeInterval = 0.05
        var remaining = seconds
        while remaining > 0 {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
            let step = min(slice, remaining)
            try await Task.sleep(nanoseconds: UInt64(step * 1_000_000_000))
            remaining -= step
        }
    }

    // MARK: - Pointer & Coordinate Helpers

    /// Returns a natural point slightly offset from geometric center while remaining safely inside `frame`.
    private static func humanAimPoint(in frame: CGRect) -> CGPoint {
        let insetX = min(4.0, frame.width * 0.2)
        let insetY = min(4.0, frame.height * 0.2)
        let safe = frame.insetBy(dx: insetX, dy: insetY)
        let maxDX = min(frame.width * 0.10, 4.0)
        let maxDY = min(frame.height * 0.10, 4.0)
        let rawX = frame.midX + CGFloat.random(in: -maxDX...maxDX)
        let rawY = frame.midY + CGFloat.random(in: -maxDY...maxDY)
        if safe.width > 0, safe.height > 0 {
            return CGPoint(
                x: min(max(rawX, safe.minX), safe.maxX),
                y: min(max(rawY, safe.minY), safe.maxY)
            )
        }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private static func isSpotlightWindowVisible() -> Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        for info in list {
            let ownerName = (info[kCGWindowOwnerName as String] as? String ?? "")
            let isSpotlightOwner: Bool
            if ownerName.caseInsensitiveCompare("Spotlight") == .orderedSame {
                isSpotlightOwner = true
            } else if let pid = info[kCGWindowOwnerPID as String] as? pid_t,
                      NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.Spotlight" {
                isSpotlightOwner = true
            } else {
                isSpotlightOwner = false
            }
            guard isSpotlightOwner,
                  let boundsDict = info[kCGWindowBounds as String] as? [String: Any],
                  let w = boundsDict["Width"] as? Double,
                  let h = boundsDict["Height"] as? Double else { continue }
            if w > 200 && h > 30 {
                return true
            }
        }
        return false
    }

    @MainActor
    private static func spotlightMenuBarFrame(in bounds: CGRect) -> CGRect? {
        guard AXIsProcessTrusted() else { return nil }
        let effectiveBounds = bounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : bounds
        let targetBundleIDs = ["com.apple.Spotlight", "com.apple.controlcenter"]

        func findIcon(_ node: AXUIElement, depth: Int) -> CGRect? {
            guard depth < 4 else { return nil }
            AXUIElementSetMessagingTimeout(node, 0.25)
            let role = apiValue(node, kAXRoleAttribute) as? String ?? ""
            if role == "AXMenuBarItem" {
                let title = apiValue(node, kAXTitleAttribute) as? String ?? ""
                let desc = apiValue(node, kAXDescriptionAttribute) as? String ?? ""
                let combined = (title + " " + desc).lowercased()
                if combined.contains("spotlight") || combined.contains("聚焦"),
                   let frame = AccessibilityContext.elementFrame(node),
                   frame.width > 8, frame.height > 8,
                   frame.midY < effectiveBounds.minY + 44 {
                    return frame
                }
            }
            guard let children = apiValue(node, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
            for child in children.prefix(60) {
                if let hit = findIcon(child, depth: depth + 1) { return hit }
            }
            return nil
        }

        for bundleID in targetBundleIDs {
            guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleID }) else {
                continue
            }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.3)
            if let hit = findIcon(root, depth: 0) {
                return hit
            }
        }
        return nil
    }

    @MainActor
    private static func waitForFrontmostApp(bundleID: String, timeout: TimeInterval, monitor: UserTakeoverMonitor) async throws -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID {
                return true
            }
            try await sleepCheckingTakeover(seconds: 0.06, monitor: monitor)
        }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
    }

    /// Opens an application using human-visible steps:
    /// 1. Click visible Dock icon if Dock isn't auto-hidden.
    /// 2. Otherwise open Spotlight (Cmd+Space or menu bar icon), confirm it is visible, type app name, press Return.
    /// 3. Safety fallback to `LocalApplications.open` if neither succeeded.
    @MainActor
    private static func openAppHumanLike(
        _ nameOrID: String,
        screenBounds: CGRect,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        guard let target = LocalApplications.resolve(nameOrID, in: LocalApplications.inventory()) else {
            throw AgentError.targetNotFound(nameOrID)
        }
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == target.bundleID {
            ExecutionTrace.current?.record("app_open_human", ["method": "human-app-already-front", "bundle_id": target.bundleID])
            return
        }

        // Try 1: Click visible Dock icon
        if let dockFrame = AccessibilityContext.visibleDockItemFrame(matchingAliases: target.aliases, in: screenBounds) {
            try await sendMouseClick(at: humanAimPoint(in: dockFrame), kind: .click, settings: settings, monitor: monitor)
            if try await waitForFrontmostApp(bundleID: target.bundleID, timeout: 1.2, monitor: monitor) {
                ExecutionTrace.current?.record("app_open_human", ["method": "human-dock-open", "bundle_id": target.bundleID])
                return
            }
        }

        // Try 2: Spotlight human flow
        let wasSpotlightAlreadyVisible = isSpotlightWindowVisible()
        var spotlightVisible = wasSpotlightAlreadyVisible
        if !spotlightVisible {
            try await sendHotkey("cmd+space", monitor: monitor)
            let pollDeadline = ProcessInfo.processInfo.systemUptime + 0.45
            while ProcessInfo.processInfo.systemUptime < pollDeadline {
                if isSpotlightWindowVisible() { spotlightVisible = true; break }
                try await sleepCheckingTakeover(seconds: 0.05, monitor: monitor)
            }
        }
        if !spotlightVisible, let iconFrame = spotlightMenuBarFrame(in: screenBounds) {
            try await sendMouseClick(at: humanAimPoint(in: iconFrame), kind: .click, settings: settings, monitor: monitor)
            let pollDeadline = ProcessInfo.processInfo.systemUptime + 0.45
            while ProcessInfo.processInfo.systemUptime < pollDeadline {
                if isSpotlightWindowVisible() { spotlightVisible = true; break }
                try await sleepCheckingTakeover(seconds: 0.05, monitor: monitor)
            }
        }

        if spotlightVisible {
            try await sleepCheckingTakeover(seconds: Double.random(in: 0.18...0.26), monitor: monitor)
            if wasSpotlightAlreadyVisible {
                try await sendHotkey("cmd+a", monitor: monitor)
                try await sendKeyCode(51, flags: [], monitor: monitor)
                try await sleepCheckingTakeover(seconds: 0.06, monitor: monitor)
            }
            let rawStem = target.url.deletingPathExtension().lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
            let searchName = rawStem.isEmpty ? target.name : rawStem
            try await sendUnicodeText(searchName, settings: settings, monitor: monitor)
            try await sleepCheckingTakeover(seconds: Double.random(in: 0.30...0.45), monitor: monitor)
            try await sendKeyCode(36, flags: [], monitor: monitor) // Return
            if try await waitForFrontmostApp(bundleID: target.bundleID, timeout: 1.6, monitor: monitor) {
                ExecutionTrace.current?.record("app_open_human", ["method": "human-spotlight-open", "bundle_id": target.bundleID])
                return
            }
            if isSpotlightWindowVisible() {
                try await sendKeyCode(53, flags: [], monitor: monitor) // Escape
                try await sleepCheckingTakeover(seconds: 0.10, monitor: monitor)
            }
        }

        // Safety fallback
        try await LocalApplications.open(target.bundleID)
        ExecutionTrace.current?.record("app_open_human", ["method": "workspace-open-fallback", "bundle_id": target.bundleID])
    }

    private static func resolveFallbackPoint(for action: PlannedAction, in bounds: CGRect) -> CGPoint? {
        if let id = action.elementID, !id.isEmpty,
           let binding = AccessibilityContext.binding(for: id),
           let frame = AccessibilityContext.elementFrame(binding.node),
           frame.width > 1, frame.height > 1 {
            return CGPoint(x: frame.midX, y: frame.midY)
        }
        return try? resolvePoint(for: action, in: bounds)
    }

    private static func isSecureNodeOrAncestor(_ node: AXUIElement) -> Bool {
        var current: AXUIElement? = node
        for _ in 0..<6 {
            guard let el = current else { break }
            AXUIElementSetMessagingTimeout(el, 0.2)
            let role = apiValue(el, kAXRoleAttribute) as? String ?? ""
            let subrole = apiValue(el, kAXSubroleAttribute) as? String ?? ""
            if role == "AXSecureTextField" || subrole == "AXSecureTextField" {
                return true
            }
            current = apiElement(el, kAXParentAttribute)
        }
        return false
    }

    private static func verifyPointIsNotSecureField(_ point: CGPoint, appPID: pid_t? = nil) throws {
        let axRoot = appPID.map { AXUIElementCreateApplication($0) } ?? AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(axRoot, 0.3)
        var hit: AXUIElement?
        if AXUIElementCopyElementAtPosition(axRoot, Float(point.x), Float(point.y), &hit) == .success,
           let hit, isSecureNodeOrAncestor(hit) {
            throw ExecutionInterruption.blocked("安全策略禁止自动点击密码输入框")
        }
    }

    @MainActor
    private static func verifyFocusedElementIsNotSecureField(appPID: pid_t? = nil) throws {
        guard let pid = appPID ?? NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        let appAX = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAX, 0.25)
        if let focused = apiElement(appAX, kAXFocusedUIElementAttribute), isSecureNodeOrAncestor(focused) {
            throw ExecutionInterruption.blocked("安全策略禁止向密码输入框输入内容")
        }
    }

    // MARK: - Quartz CGEvent Injection (Drive Mode, Freefall act/quartz.py pattern)

    private static func postSynthetic(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: syntheticEventTag)
        event.post(tap: .cghidEventTap)
    }

    private static func makeEventSource() -> CGEventSource? {
        let src = CGEventSource(stateID: .hidSystemState)
        src?.localEventsSuppressionInterval = 0.0
        return src
    }

    /// Moves the system mouse cursor along a natural cubic Bézier arc
    /// with minimum-jerk velocity easing (`10t³ - 15t⁴ + 6t⁵`), honoring `settings.pointerSpeed`.
    @MainActor
    private static func moveMouseHumanLike(
        to target: CGPoint,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        try Task.checkCancellation()
        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
        monitor.isAgentMovingPointer = true
        defer { monitor.isAgentMovingPointer = false }
        let src = makeEventSource()
        let start = CGEvent(source: nil)?.location ?? target
        let dx = target.x - start.x
        let dy = target.y - start.y
        let distance = hypot(dx, dy)

        if distance < 3 {
            monitor.updateExpectedCursor(target)
            if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: target, mouseButton: .left) {
                postSynthetic(move)
            }
            return
        }

        // Scale duration by Fitts-like distance factor around the user's configured pointerSpeed.
        let baseDuration = settings.pointerMoveDuration
        let distanceScale = min(1.55, max(0.52, pow(Double(distance) / 600.0, 0.42)))
        let duration = min(0.95, max(0.22, baseDuration * distanceScale * Double.random(in: 0.94...1.06)))

        // Perpendicular unit vector for a smooth, organic single-arc hand trajectory (no per-frame jitter).
        let nx = -dy / distance
        let ny = dx / distance
        let arcSign: CGFloat = Bool.random() ? 1 : -1
        let arcMagnitude = min(distance * CGFloat.random(in: 0.04...0.11), 42) * arcSign

        let p1 = CGPoint(
            x: start.x + dx * CGFloat.random(in: 0.25...0.36) + nx * arcMagnitude,
            y: start.y + dy * CGFloat.random(in: 0.25...0.36) + ny * arcMagnitude
        )
        let p2 = CGPoint(
            x: start.x + dx * CGFloat.random(in: 0.64...0.78) + nx * arcMagnitude * CGFloat.random(in: 0.35...0.75),
            y: start.y + dy * CGFloat.random(in: 0.64...0.78) + ny * arcMagnitude * CGFloat.random(in: 0.35...0.75)
        )

        // Drive motion at 120 Hz using wall-clock ContinuousClock deadlines so ProMotion displays
        // render every frame smoothly without sleep-drift stutter.
        let clock = ContinuousClock()
        let frameDuration = Duration.microseconds(8_333) // ~120 Hz
        let startInstant = clock.now
        let startUptime = ProcessInfo.processInfo.systemUptime
        var nextFrame = startInstant + frameDuration
        var lastReportedX = Int(start.x.rounded())
        var lastReportedY = Int(start.y.rounded())

        while true {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }

            let elapsed = ProcessInfo.processInfo.systemUptime - startUptime
            let rawT = min(1.0, max(0.0, elapsed / duration))
            // Minimum-jerk easing: zero velocity & acceleration at both start and end.
            let t = CGFloat(rawT * rawT * rawT * (10 + rawT * (-15 + 6 * rawT)))
            let u = 1 - t

            let pt: CGPoint
            if rawT >= 1.0 {
                pt = target
            } else {
                let x = u * u * u * start.x
                    + 3 * u * u * t * p1.x
                    + 3 * u * t * t * p2.x
                    + t * t * t * target.x
                let y = u * u * u * start.y
                    + 3 * u * u * t * p1.y
                    + 3 * u * t * t * p2.y
                    + t * t * t * target.y
                pt = CGPoint(x: x, y: y)
            }

            let curX = Int(pt.x.rounded())
            let curY = Int(pt.y.rounded())
            let stepDX = Int64(curX - lastReportedX)
            let stepDY = Int64(curY - lastReportedY)
            lastReportedX = curX
            lastReportedY = curY

            monitor.updateExpectedCursor(pt)
            if let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                move.setIntegerValueField(.mouseEventDeltaX, value: stepDX)
                move.setIntegerValueField(.mouseEventDeltaY, value: stepDY)
                postSynthetic(move)
            }
            if rawT >= 1.0 { break }

            let nowInstant = clock.now
            if nextFrame > nowInstant {
                try await clock.sleep(until: nextFrame, tolerance: .milliseconds(1))
            }
            nextFrame = max(nextFrame + frameDuration, clock.now + .milliseconds(2))
        }
    }

    @MainActor
    private static func sendMouseClick(
        at point: CGPoint,
        kind: ActionKind,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        try await AssistantShortcuts.shared.withTemporaryClickThroughIfCovering(point) {
            try await moveMouseHumanLike(to: point, settings: settings, monitor: monitor)
            // Brief natural hover settle before pressing the button.
            try await Task.sleep(for: .milliseconds(Int.random(in: 45...85)))
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }

            let src = makeEventSource()
            let isRight = kind == .rightClick
            let downType: CGEventType = isRight ? .rightMouseDown : .leftMouseDown
            let upType: CGEventType = isRight ? .rightMouseUp : .leftMouseUp
            let button: CGMouseButton = isRight ? .right : .left
            let clicks = kind == .doubleClick ? 2 : 1

            for clickState in 1...clicks {
                monitor.updateExpectedCursor(point)
                var isDown = false
                defer {
                    if isDown,
                       let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                        up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                        postSynthetic(up)
                    }
                }
                if let down = CGEvent(mouseEventSource: src, mouseType: downType, mouseCursorPosition: point, mouseButton: button) {
                    down.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                    postSynthetic(down)
                    isDown = true
                }
                try await Task.sleep(for: .milliseconds(Int.random(in: 40...75)))
                monitor.updateExpectedCursor(point)
                if let up = CGEvent(mouseEventSource: src, mouseType: upType, mouseCursorPosition: point, mouseButton: button) {
                    up.setIntegerValueField(.mouseEventClickState, value: Int64(clickState))
                    postSynthetic(up)
                    isDown = false
                }
                if clickState < clicks {
                    try await Task.sleep(for: .milliseconds(Int.random(in: 75...115)))
                }
            }
            try await Task.sleep(for: .milliseconds(Int.random(in: 40...70)))
        }
        ExecutionTrace.current?.record("cg_mouse_click", ["x": Double(point.x), "y": Double(point.y), "kind": kind.rawValue])
    }

    @MainActor
    private static func sendMouseDrag(
        from start: CGPoint,
        to end: CGPoint,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        try await AssistantShortcuts.shared.withTemporaryClickThroughIfCovering(start) {
            try await AssistantShortcuts.shared.withTemporaryClickThroughIfCovering(end) {
                try await moveMouseHumanLike(to: start, settings: settings, monitor: monitor)
                try await Task.sleep(for: .milliseconds(Int.random(in: 35...60)))
                if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }

                let src = makeEventSource()
                var lastPoint = start
                var isDown = false
                defer {
                    monitor.isAgentMovingPointer = false
                    if isDown,
                       let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: lastPoint, mouseButton: .left) {
                        postSynthetic(up)
                    }
                }

                monitor.updateExpectedCursor(start)
                if let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: start, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    postSynthetic(down)
                    isDown = true
                }
                try await Task.sleep(for: .milliseconds(Int.random(in: 25...45)))

                let dx = end.x - start.x
                let dy = end.y - start.y
                let distance = hypot(dx, dy)
                let speedFactor: Double = {
                    switch settings.pointerSpeed {
                    case PointerSpeedOption.slow.rawValue: return 1.35
                    case PointerSpeedOption.fast.rawValue: return 0.72
                    default: return 1.0
                    }
                }()
                let steps = min(60, max(30, Int((Double(distance) / 8.0) * speedFactor)))
                let perpX = distance > 0.5 ? (-dy / distance) : 0
                let perpY = distance > 0.5 ? (dx / distance) : 0
                let curveMag = min(distance * CGFloat.random(in: 0.015...0.045), 14) * (Bool.random() ? 1 : -1)
                let ctrl = CGPoint(
                    x: (start.x + end.x) * 0.5 + perpX * curveMag,
                    y: (start.y + end.y) * 0.5 + perpY * curveMag
                )
                let stepDelayMs = min(14, max(6, Int((380.0 * speedFactor) / Double(steps))))

                monitor.isAgentMovingPointer = true
                for i in 1...steps {
                    try Task.checkCancellation()
                    if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                    let rawT = CGFloat(i) / CGFloat(steps)
                    let t = rawT * rawT * (3 - 2 * rawT)
                    let u = 1 - t
                    let pt = i == steps ? end : CGPoint(
                        x: u * u * start.x + 2 * u * t * ctrl.x + t * t * end.x,
                        y: u * u * start.y + 2 * u * t * ctrl.y + t * t * end.y
                    )
                    let stepDX = Int64((pt.x - lastPoint.x).rounded())
                    let stepDY = Int64((pt.y - lastPoint.y).rounded())
                    lastPoint = pt
                    monitor.updateExpectedCursor(pt)
                    if let drag = CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left) {
                        drag.setIntegerValueField(.mouseEventDeltaX, value: stepDX)
                        drag.setIntegerValueField(.mouseEventDeltaY, value: stepDY)
                        postSynthetic(drag)
                    }
                    try await Task.sleep(for: .milliseconds(stepDelayMs))
                }
                monitor.isAgentMovingPointer = false
                try await Task.sleep(for: .milliseconds(Int.random(in: 30...50)))
                monitor.updateExpectedCursor(end)
                if let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: end, mouseButton: .left) {
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    postSynthetic(up)
                    isDown = false
                }
            }
        }
        ExecutionTrace.current?.record("cg_mouse_drag", [
            "from_x": Double(start.x), "from_y": Double(start.y),
            "to_x": Double(end.x), "to_y": Double(end.y)
        ])
    }

    /// Types text character-by-character with human-like cadence, punctuation micro-pauses,
    /// and realistic key hold duration, scaled by `settings.pointerSpeed`.
    @MainActor
    private static func sendUnicodeText(
        _ text: String,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        guard !text.isEmpty else { return }
        let src = makeEventSource()
        let chars = Array(text)

        let baseRangeMs: ClosedRange<Double> = {
            switch settings.pointerSpeed {
            case PointerSpeedOption.slow.rawValue: return 85...145
            case PointerSpeedOption.fast.rawValue: return 38...72
            default: return 55...105
            }
        }()
        // Gently compress cadence for long paragraphs so typing stays brisk yet human-like.
        let lengthScale: Double = chars.count > 80 ? max(0.45, 80.0 / Double(chars.count)) : 1.0
        let pauseChars: Set<Character> = [" ", ",", ".", "!", "?", ";", ":", "，", "。", "！", "？", "、", "；", "：", "\n"]

        for (idx, ch) in chars.enumerated() {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }

            if ch == "\n" || ch == "\r" {
                try await sendKeyCode(36, flags: [], monitor: monitor)
            } else if ch == "\t" {
                try await sendKeyCode(48, flags: [], monitor: monitor)
            } else {
                let utf16All = Array(String(ch).utf16)
                var offset = 0
                while offset < utf16All.count {
                    let end = min(offset + 20, utf16All.count)
                    var chunk = Array(utf16All[offset..<end])
                    var isDown = false
                    defer {
                        if isDown, let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                            up.flags = []
                            up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                            postSynthetic(up)
                        }
                    }
                    if let down = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true) {
                        down.flags = []
                        down.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                        postSynthetic(down)
                        isDown = true
                    }
                    try await Task.sleep(for: .milliseconds(Int.random(in: 18...36)))
                    if let up = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false) {
                        up.flags = []
                        up.keyboardSetUnicodeString(stringLength: chunk.count, unicodeString: &chunk)
                        postSynthetic(up)
                        isDown = false
                    }
                    offset = end
                }
            }

            if idx + 1 < chars.count {
                var gapMs = Double.random(in: baseRangeMs) * lengthScale
                if pauseChars.contains(ch) {
                    gapMs += Double.random(in: 22...55) * lengthScale
                } else if Int.random(in: 0..<12) == 0 {
                    // Occasional slight natural hesitation between words/phrases.
                    gapMs += Double.random(in: 30...70) * lengthScale
                }
                try await Task.sleep(for: .milliseconds(Int(gapMs.rounded())))
            }
        }
        ExecutionTrace.current?.record("text_input", ["method": "cg-unicode-human", "characters": chars.count])
    }

    @MainActor
    private static func sendKeyName(_ rawKey: String, monitor: UserTakeoverMonitor) async throws {
        guard let code = virtualKeyCode(for: rawKey) else {
            throw AgentError.invalidAction("不支持的按键：\(rawKey)")
        }
        try await sendKeyCode(code, flags: [], monitor: monitor)
    }

    @MainActor
    private static func sendHotkey(_ combo: String, monitor: UserTakeoverMonitor) async throws {
        let normalized = combo.lowercased()
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⌥", with: "opt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: "++", with: "+plus")
            .replacingOccurrences(of: "command", with: "cmd")
            .replacingOccurrences(of: "meta", with: "cmd")
            .replacingOccurrences(of: "super", with: "cmd")
            .replacingOccurrences(of: "option", with: "opt")
            .replacingOccurrences(of: "alt", with: "opt")
            .replacingOccurrences(of: "control", with: "ctrl")
        let parts = normalized
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard parts.count >= 2, let last = parts.last, let code = virtualKeyCode(for: last) else {
            throw AgentError.invalidAction("无法识别快捷键：\(combo)")
        }
        var modifiers: [(code: CGKeyCode, flag: CGEventFlags)] = []
        var flags: CGEventFlags = []
        for mod in parts.dropLast() {
            switch mod {
            case "cmd":
                flags.insert(.maskCommand)
                modifiers.append((55, .maskCommand))
            case "shift":
                flags.insert(.maskShift)
                modifiers.append((56, .maskShift))
            case "opt":
                flags.insert(.maskAlternate)
                modifiers.append((58, .maskAlternate))
            case "ctrl":
                flags.insert(.maskControl)
                modifiers.append((59, .maskControl))
            default:
                throw AgentError.invalidAction("不支持的修饰键：\(mod)")
            }
        }
        try Task.checkCancellation()
        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
        let src = makeEventSource()
        var activeFlags: CGEventFlags = []
        var pressedModifiers: [(code: CGKeyCode, flag: CGEventFlags)] = []
        var mainKeyDown = false
        defer {
            if mainKeyDown, let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                up.flags = flags
                postSynthetic(up)
            }
            for mod in pressedModifiers.reversed() {
                activeFlags.remove(mod.flag)
                if let modUp = CGEvent(keyboardEventSource: src, virtualKey: mod.code, keyDown: false) {
                    modUp.flags = activeFlags
                    postSynthetic(modUp)
                }
            }
        }
        for mod in modifiers {
            activeFlags.insert(mod.flag)
            if let modDown = CGEvent(keyboardEventSource: src, virtualKey: mod.code, keyDown: true) {
                modDown.flags = activeFlags
                postSynthetic(modDown)
                pressedModifiers.append(mod)
            }
        }
        if !modifiers.isEmpty {
            try await Task.sleep(for: .milliseconds(Int.random(in: 35...65)))
        }
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) {
            down.flags = flags
            postSynthetic(down)
            mainKeyDown = true
        }
        try await Task.sleep(for: .milliseconds(Int.random(in: 40...75)))
        if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            up.flags = flags
            postSynthetic(up)
            mainKeyDown = false
        }
        if !modifiers.isEmpty {
            try await Task.sleep(for: .milliseconds(Int.random(in: 25...45)))
            while let mod = pressedModifiers.popLast() {
                activeFlags.remove(mod.flag)
                if let modUp = CGEvent(keyboardEventSource: src, virtualKey: mod.code, keyDown: false) {
                    modUp.flags = activeFlags
                    postSynthetic(modUp)
                }
            }
        }
    }

    @MainActor
    private static func sendKeyCode(_ code: CGKeyCode, flags: CGEventFlags, monitor: UserTakeoverMonitor) async throws {
        try Task.checkCancellation()
        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
        let src = makeEventSource()
        var isDown = false
        defer {
            if isDown, let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
                up.flags = flags
                postSynthetic(up)
            }
        }
        if let down = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: true) {
            down.flags = flags
            postSynthetic(down)
            isDown = true
        }
        try await Task.sleep(for: .milliseconds(Int.random(in: 22...46)))
        if let up = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: false) {
            up.flags = flags
            postSynthetic(up)
            isDown = false
        }
    }

    @MainActor
    private static func emitScrollTicks(
        deltaY: Double,
        src: CGEventSource?,
        monitor: UserTakeoverMonitor
    ) async throws {
        let totalLines = Int32(max(-20, min(20, Int(deltaY.rounded()))))
        let effective = totalLines == 0 ? -3 : totalLines
        let direction: Int32 = effective >= 0 ? 1 : -1
        let magnitude = abs(Int(effective))
        let ticks = min(max(magnitude, 1), 6)
        let basePerTick = magnitude / ticks
        let remainder = magnitude % ticks
        for i in 0..<ticks {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
            let stepLines = Int32(basePerTick + (i < remainder ? 1 : 0)) * direction
            if stepLines != 0,
               let scroll = CGEvent(scrollWheelEvent2Source: src, units: .line, wheelCount: 1, wheel1: stepLines, wheel2: 0, wheel3: 0) {
                postSynthetic(scroll)
            }
            if i + 1 < ticks {
                try await Task.sleep(for: .milliseconds(Int.random(in: 28...52)))
            }
        }
    }

    @MainActor
    private static func sendScroll(
        deltaY: Double,
        at point: CGPoint?,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        try Task.checkCancellation()
        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
        let src = makeEventSource()
        if let point {
            try await AssistantShortcuts.shared.withTemporaryClickThroughIfCovering(point) {
                try await moveMouseHumanLike(to: point, settings: settings, monitor: monitor)
                try await Task.sleep(for: .milliseconds(Int.random(in: 15...30)))
                try await emitScrollTicks(deltaY: deltaY, src: src, monitor: monitor)
            }
            return
        }
        let cursor = CGEvent(source: nil)?.location ?? .zero
        try await AssistantShortcuts.shared.withTemporaryClickThroughIfCovering(cursor) {
            try await emitScrollTicks(deltaY: deltaY, src: src, monitor: monitor)
        }
    }

    private static func virtualKeyCode(for raw: String) -> CGKeyCode? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let map: [String: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "plus": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "return": 36, "enter": 36, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42,
            ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "tab": 48, "space": 49, "`": 50,
            "delete": 51, "backspace": 51, "escape": 53, "esc": 53,
            "f5": 96, "f6": 97, "f7": 98, "f3": 99, "f8": 100, "f9": 101, "f11": 103,
            "f10": 109, "f12": 111, "home": 115, "pageup": 116, "forwarddelete": 117,
            "f4": 118, "end": 119, "f2": 120, "pagedown": 121, "f1": 122,
            "left": 123, "right": 124, "down": 125, "up": 126
        ]
        return map[key]
    }

    private static func resolvePoint(for action: PlannedAction, in bounds: CGRect) throws -> CGPoint {
        guard let x = action.x, let y = action.y else {
            throw AgentError.targetNotFound(action.target ?? "")
        }
        let effectiveBounds = bounds.isEmpty ? CGDisplayBounds(CGMainDisplayID()) : bounds
        return CGPoint(
            x: effectiveBounds.minX + x * effectiveBounds.width,
            y: effectiveBounds.minY + y * effectiveBounds.height
        )
    }

    private static func sanitizeAXQuery(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("AX"), let colon = trimmed.firstIndex(of: ":") {
            return String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    // Legacy preference query retained for settings compatibility; API execution never uses the clipboard.
    static func usesClipboard(for text: String) -> Bool { false }

    static func isAppSwitchHotkey(_ combo: String) -> Bool {
        let value = combo.lowercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "command", with: "cmd")
        return ["cmd+tab", "cmd+shift+tab"].contains(value)
    }

}
