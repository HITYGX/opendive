import AppKit
import Carbon
import SwiftUI

struct AssistantShortcut: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyLabel: String
    var label: String {
        let parts = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }
        return (parts + [keyLabel]).joined(separator: " + ")
    }
    var encoded: String { String(data: try! JSONEncoder().encode(self), encoding: .utf8)! }
    static func decode(_ value: String) -> AssistantShortcut? {
        if value.isEmpty { return nil }
        let defaults: [String: (UInt32, String)] = ["K": (49, "Space"), "V": (9, "V"), "M": (46, "M")]
        if let (code, label) = defaults[value] {
            return .init(keyCode: code, modifiers: UInt32(optionKey), keyLabel: label)
        }
        let legacy: [String: UInt32] = ["J": 38, "B": 11]
        if let code = legacy[value] {
            return .init(keyCode: code, modifiers: UInt32(controlKey | shiftKey | cmdKey), keyLabel: value)
        }
        return value.data(using: .utf8).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

struct ShortcutSettingRow: View {
    let title: String
    let detail: String
    @Binding var value: String
    let otherValues: [String]
    let isEnglish: Bool
    let isDark: Bool
    let primary: Color
    let secondary: Color
    @State private var recording = false
    @State private var error = ""
    @State private var preview = ""

    private var keycapWidth: CGFloat {
        let label = AssistantShortcut.decode(value)?.label ?? (isEnglish ? "None" : "未设置")
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .regular)]
        let width = max((label as NSString).size(withAttributes: attributes).width,
                        (preview as NSString).size(withAttributes: attributes).width)
        return max(48, ceil(width) + 4)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 13)).foregroundStyle(primary)
                    Text(detail).font(.system(size: 11.5)).foregroundStyle(secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                HStack(spacing: 4) {
                    Group {
                        if recording && preview.isEmpty {
                            Rectangle()
                                .fill(primary)
                                .frame(width: 1, height: 14)
                        } else {
                            Text(recording ? preview : (AssistantShortcut.decode(value)?.label ?? (isEnglish ? "None" : "未设置")))
                                .font(.system(size: 12))
                                .foregroundStyle(recording ? primary : secondary)
                        }
                    }
                        .frame(width: keycapWidth, height: 26)
                        .accessibilityLabel(recording ? (isEnglish ? "Recording shortcut" : "正在录入快捷键") : (AssistantShortcut.decode(value)?.label ?? (isEnglish ? "None" : "未设置")))
                    ShortcutRecorder(value: $value, otherValues: otherValues, isEnglish: isEnglish,
                                     onRecording: { recording = $0; error = ""; preview = "" },
                                     onError: { error = $0 }, onPreview: { preview = $0; error = "" })
                        .frame(width: isEnglish ? 48 : 30, height: 28)

                }
            }
            if !error.isEmpty {
                Text(error)
                    .font(.system(size: 11.5))
                    .foregroundStyle(!error.isEmpty ? Color.orange : secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 15)
        .frame(minHeight: 64)
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    @Binding var value: String
    var otherValues: [String]
    var isEnglish: Bool
    var onRecording: (Bool) -> Void
    var onError: (String) -> Void
    var onPreview: (String) -> Void

    func makeNSView(context: Context) -> ShortcutRecorderButton {
        let button = ShortcutRecorderButton()
        button.isBordered = false
        button.focusRingType = .none
        button.target = button
        button.action = #selector(ShortcutRecorderButton.toggleRecording)
        return button
    }

    func updateNSView(_ button: ShortcutRecorderButton, context: Context) {
        button.value = value
        button.otherValues = otherValues
        button.isEnglish = isEnglish
        button.onSave = { value = $0 }
        button.onRecording = onRecording
        button.onError = onError
        button.onPreview = onPreview
        button.title = button.recording ? (isEnglish ? "Cancel" : "取消") : (isEnglish ? "Change" : "修改")
    }

    static func dismantleNSView(_ button: ShortcutRecorderButton, coordinator: ()) {
        button.finishRecording()
    }
}

final class ShortcutRecorderButton: NSButton {
    var value = ""
    var otherValues: [String] = []
    var isEnglish = false
    var onSave: ((String) -> Void)?
    var onRecording: ((Bool) -> Void)?
    var onError: ((String) -> Void)?
    var onPreview: ((String) -> Void)?
    private var pendingShortcut: AssistantShortcut?
    private var recordingMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var captureState = ShortcutCaptureState()

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
    }
    private(set) var recording = false { didSet { needsDisplay = true } }
    private var hovered = false { didSet { needsDisplay = true } }
    private var hoverTracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self)
        addTrackingArea(tracking)
        hoverTracking = tracking
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    override func draw(_ dirtyRect: NSRect) {
        let text = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: isHighlighted ? NSColor.secondaryLabelColor : NSColor.labelColor
        ])
        text.draw(at: NSPoint(x: (bounds.width - text.size().width) / 2, y: (bounds.height - text.size().height) / 2))
    }

    @objc func toggleRecording() {
        if recording { finishRecording() } else { beginRecording() }
    }

    func beginRecording() {
        guard !recording else { return }
        pendingShortcut = nil
        captureState = ShortcutCaptureState()
        recording = true
        title = isEnglish ? "Cancel" : "取消"
        onRecording?(true)
        toolTip = isEnglish ? "Esc to cancel" : "按 Esc 取消"
        window?.makeFirstResponder(self)
        AssistantShortcuts.shared.suspend()
        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.finishRecording() }
        }
        recordingMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.recording else { return event }
            switch event.type {
            case .keyDown: self.keyDown(with: event)
            case .keyUp: self.keyUp(with: event)
            case .flagsChanged: self.flagsChanged(with: event)
            default: break
            }
            return nil
        }
    }

    func finishRecording() {
        guard recording else { return }
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        resignObserver = nil
        if let recordingMonitor { NSEvent.removeMonitor(recordingMonitor) }
        recordingMonitor = nil
        pendingShortcut = nil
        recording = false
        title = isEnglish ? "Change" : "修改"
        onRecording?(false)
        AssistantShortcuts.shared.register()
    }

    override func resignFirstResponder() -> Bool {
        finishRecording()
        return super.resignFirstResponder()
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        if event.keyCode == 53 { finishRecording(); return }
        guard !event.isARepeat else { return }
        pendingShortcut = nil
        let modifiers = Self.modifiers(from: event)
        captureState.keyDown(event.keyCode, modifiers: modifiers)
        guard modifiers & UInt32(cmdKey | controlKey | optionKey) != 0 else {
            reject(isEnglish ? "Include Command, Control, or Option" : "请包含 Command、Control 或 Option")
            return
        }
        let names: [UInt16: String] = [
            36: "↩", 48: "⇥", 49: "Space", 51: "⌫", 53: "Esc",
            115: "Home", 116: "PgUp", 117: "⌦", 119: "End", 121: "PgDn",
            122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6",
            98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
            123: "←", 124: "→", 125: "↓", 126: "↑"
        ]
        let rawChar = event.charactersIgnoringModifiers?.trimmingCharacters(in: .controlCharacters) ?? ""
        let keyLabel = names[event.keyCode] ?? (rawChar.isEmpty ? "Key \(event.keyCode)" : rawChar.uppercased())
        let shortcut = AssistantShortcut(keyCode: UInt32(event.keyCode), modifiers: modifiers, keyLabel: keyLabel)
        onPreview?(shortcut.label)
        if otherValues.compactMap(AssistantShortcut.decode).contains(where: { $0.keyCode == shortcut.keyCode && $0.modifiers == modifiers }) {
            reject(isEnglish ? "Already assigned to another action" : "此组合已分配给另一项功能")
            return
        }
        if let conflict = Self.systemConflict(shortcut, english: isEnglish) {
            reject(conflict)
            return
        }
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(shortcut.keyCode, modifiers, EventHotKeyID(signature: 0x534B5954, id: 99), GetApplicationEventTarget(), 0, &ref)
        if let ref { UnregisterEventHotKey(ref) }
        guard status == noErr else {
            reject(isEnglish ? "Shortcut unavailable, choose another" : "此组合已被占用，请更换")
            return
        }
        pendingShortcut = shortcut
    }

    override func flagsChanged(with event: NSEvent) {
        guard recording else { super.flagsChanged(with: event); return }
        let modifiers = Self.modifiers(from: event)
        captureState.flagsChanged(modifiers)
        if pendingShortcut != nil {
            if captureState.allReleased || modifiers == 0 { savePendingShortcut() }
            return
        }
        let labels = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & UInt32($0.0) != 0 }.map { $0.1 }
        onPreview?(labels.joined(separator: " + "))
    }

    override func keyUp(with event: NSEvent) {
        guard recording else { return }
        captureState.keyUp(event.keyCode, modifiers: Self.modifiers(from: event))
        if captureState.allReleased { savePendingShortcut() }
    }

    private func savePendingShortcut() {
        guard let shortcut = pendingShortcut else { return }
        value = shortcut.encoded
        onSave?(value)
        finishRecording()
    }

    private static func modifiers(from event: NSEvent) -> UInt32 {
        var result: UInt32 = 0
        for (flag, carbon) in [(NSEvent.ModifierFlags.command, cmdKey), (.control, controlKey), (.option, optionKey), (.shift, shiftKey)] {
            if event.modifierFlags.contains(flag) { result |= UInt32(carbon) }
        }
        return result
    }

    private func reject(_ message: String) {
        onError?(message)
        NSSound.beep()
    }

    private static func systemConflict(_ shortcut: AssistantShortcut, english: Bool) -> String? {
        if shortcut.keyCode == 49 {
            if shortcut.modifiers == UInt32(cmdKey) { return english ? "⌘Space opens Spotlight, choose another combination" : "⌘Space 用于 Spotlight 搜索，请更换组合" }
            if shortcut.modifiers == UInt32(cmdKey | optionKey) { return english ? "⌥⌘Space opens Finder search, choose another combination" : "⌥⌘Space 用于访达搜索，请更换组合" }
            if [UInt32(controlKey), UInt32(controlKey | optionKey)].contains(shortcut.modifiers) { return english ? "This combination switches the input source, choose another" : "此组合用于切换输入法，请更换组合" }
        }
        let generic = english ? "This shortcut is used by macOS, choose another combination" : "此组合已由 macOS 使用，请更换组合"
        // Common app commands and system defaults, including input-source switching.
        if shortcut.modifiers == UInt32(cmdKey), [0, 6, 7, 8, 9, 12, 13, 17, 31, 35, 40, 43, 45, 46, 48, 49].contains(shortcut.keyCode) { return generic }
        if shortcut.keyCode == 49, [UInt32(cmdKey), UInt32(controlKey), UInt32(cmdKey | optionKey), UInt32(controlKey | optionKey)].contains(shortcut.modifiers) { return generic }
        if shortcut.modifiers == UInt32(cmdKey | shiftKey), [18, 19, 20, 21, 23, 12].contains(shortcut.keyCode) { return generic }
        if shortcut.keyCode == 53, shortcut.modifiers == UInt32(cmdKey | optionKey) { return generic }
        var symbolic: Unmanaged<CFArray>?
        if CopySymbolicHotKeys(&symbolic) == noErr, let entries = symbolic?.takeRetainedValue() as? [[String: Any]] {
            // kHISymbolicHotKeyModifiers uses Cocoa/CG modifier masks, not Carbon masks.
            var cocoaModifiers: UInt32 = 0
            if shortcut.modifiers & UInt32(cmdKey) != 0 { cocoaModifiers |= UInt32(NSEvent.ModifierFlags.command.rawValue) }
            if shortcut.modifiers & UInt32(shiftKey) != 0 { cocoaModifiers |= UInt32(NSEvent.ModifierFlags.shift.rawValue) }
            if shortcut.modifiers & UInt32(optionKey) != 0 { cocoaModifiers |= UInt32(NSEvent.ModifierFlags.option.rawValue) }
            if shortcut.modifiers & UInt32(controlKey) != 0 { cocoaModifiers |= UInt32(NSEvent.ModifierFlags.control.rawValue) }
            if entries.contains(where: { entry in
                guard (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                      (entry[kHISymbolicHotKeyCode as String] as? NSNumber)?.uint32Value == shortcut.keyCode,
                      let entryMods = (entry[kHISymbolicHotKeyModifiers as String] as? NSNumber)?.uint32Value else {
                    return false
                }
                let relevantMask = UInt32(
                    NSEvent.ModifierFlags.command.rawValue |
                    NSEvent.ModifierFlags.shift.rawValue |
                    NSEvent.ModifierFlags.option.rawValue |
                    NSEvent.ModifierFlags.control.rawValue
                )
                return (entryMods & relevantMask) == cocoaModifiers
            }) { return generic }
        }
        return nil
    }
}

@MainActor
@Observable final class AssistantShortcuts {
    static let shared = AssistantShortcuts()
    var registrationError = ""
    private var agent: AgentModel?
    private var panel: NSPanel?
    private var handler: EventHandlerRef?
    private var registrations: [EventHotKeyRef] = []
    private var holdingVoice = false
    private var executingTask = false

    func start(agent: AgentModel) {
        guard self.agent == nil else { return }
        self.agent = agent
        DesktopBuddyOverlay.shared.attach(agent: agent)
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hotKey = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &hotKey) == noErr else {
                return OSStatus(eventNotHandledErr)
            }
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let id = hotKey.id
            Task { @MainActor in AssistantShortcuts.shared.handle(id: id, pressed: pressed) }
            return noErr
        }, types.count, &types, nil, &handler)
        guard handlerStatus == noErr else {
            registrationError = "无法启用全局快捷键 / Global shortcuts could not be enabled"
            return
        }
        register()
    }

    func suspend() {
        for ref in registrations { UnregisterEventHotKey(ref) }
        registrations.removeAll()
        endVoice(autoSubmit: false)
    }

    func register() {
        suspend()
        registrationError = ""
        let defaults = UserDefaults.standard
        let keys = [defaults.string(forKey: "assistantToggleShortcut") ?? "K",
                    defaults.string(forKey: "assistantVoiceShortcut") ?? "V",
                    defaults.string(forKey: "assistantMicShortcut") ?? "M"]
        for (index, key) in keys.enumerated() {
            guard let choice = AssistantShortcut.decode(key) else { continue }
            var ref: EventHotKeyRef?
            let result = RegisterEventHotKey(choice.keyCode, choice.modifiers,
                                             EventHotKeyID(signature: 0x534B594C, id: UInt32(index + 1)),
                                             GetApplicationEventTarget(), 0, &ref)
            if result == noErr, let ref { registrations.append(ref) }
            else { registrationError = "快捷键 \(choice.label) 已被占用，请选择其他组合 / Shortcut unavailable, choose another combination" }
        }
    }

    private func handle(id: UInt32, pressed: Bool) {
        if id == 1, pressed {
            if executingTask { agent?.stopTask(); return }
            if panel?.isVisible == true { hide() } else { show() }
        } else if id == 2 {
            if pressed {
                guard !holdingVoice, let agent else { return }
                if agent.sessionState.isBusy { agent.stopTask() }
                show()
                guard !agent.recording else { return }
                holdingVoice = true
                agent.toggleVoice()
            } else { endVoice() }
        } else if id == 3, pressed, let agent {
            show()
            let realtimeEnabled = UserDefaults.standard.bool(forKey: "realtimeVoiceEnabled")
            if realtimeEnabled {
                let nextState = !agent.recording
                if nextState && agent.sessionState.isBusy { agent.stopTask() }
                endVoice(autoSubmit: false)
                agent.setContinuousVoiceInput(nextState)
            } else {
                if !agent.recording && agent.sessionState.isBusy { agent.stopTask() }
                endVoice(autoSubmit: false)
                agent.toggleVoice(continuous: false)
            }
        }
    }

    private func endVoice(autoSubmit: Bool = true) {
        guard holdingVoice else { return }
        holdingVoice = false
        if agent?.recording == true, agent?.continuousVoiceInput != true {
            agent?.toggleVoice()
            if autoSubmit, let agent, !agent.busy,
               !agent.voiceTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                agent.task = agent.voiceTranscript
                agent.submitTask()
            }
        }
    }

    func releaseFocus() {
        panel?.makeFirstResponder(nil)
        panel?.resignKey()
    }

    /// Keeps the floating panel permanently visible on top during execution (no blinking/hiding),
    /// releasing keyboard focus so target apps receive keystrokes cleanly.
    func suspendPanelForExecution() {
        DesktopBuddyOverlay.shared.suspendForExecution()
        executingTask = true
        panel?.makeFirstResponder(nil)
        panel?.resignKey()
    }

    /// Marks execution finished while keeping the panel stably on top.
    func restorePanelAfterExecution() {
        DesktopBuddyOverlay.shared.restoreAfterExecution()
        executingTask = false
        if let panel, panel.isVisible {
            panel.ignoresMouseEvents = false
            panel.orderFrontRegardless()
        }
    }

    /// Keeps the floating panel 100% stationary and visible while making it click-through
    /// to WindowServer for the duration of a pointer move/click/scroll targeting underneath it.
    func withTemporaryClickThroughIfCovering(_ cgPoint: CGPoint, _ body: () async throws -> Void) async rethrows {
        guard let panel, panel.isVisible else {
            try await body()
            return
        }
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        let cocoaPoint = NSPoint(x: cgPoint.x, y: primaryHeight - cgPoint.y)
        let overlaps = panel.frame.insetBy(dx: -10, dy: -10).contains(cocoaPoint)
        if overlaps {
            panel.ignoresMouseEvents = true
            CATransaction.flush()
            try? await Task.sleep(for: .milliseconds(25))
        }
        defer {
            if overlaps {
                panel.ignoresMouseEvents = false
                CATransaction.flush()
            }
        }
        try await body()
        if overlaps {
            try? await Task.sleep(for: .milliseconds(25))
        }
    }

    /// Resizes only the floating panel's height downward from its top edge while keeping its
    /// width and horizontal position completely fixed.
    func resizePanelKeepingTopCenter(contentSize: CGSize) {
        guard let panel else { return }
        let fixedW: CGFloat = 428 // 380pt pill + 48pt shadow margin
        let targetH = ceil(max(100, min(280, contentSize.height + 48)))
        let current = panel.frame
        if abs(current.width - fixedW) < 1 && abs(current.height - targetH) < 1 { return }
        let newOrigin = NSPoint(
            x: round(current.midX - fixedW / 2),
            y: round(current.maxY - targetH)
        )
        panel.setFrame(NSRect(origin: newOrigin, size: NSSize(width: fixedW, height: targetH)), display: true, animate: false)
    }

    func toggle() {
        if panel?.isVisible == true { hide() } else { show() }
    }

    func hide() {
        executingTask = false
        endVoice(autoSubmit: false)
        if agent?.recording == true { agent?.toggleVoice() }
        ScreenCaptureRing.shared.stop()
        panel?.orderOut(nil)
    }

    func show() {
        guard let agent else { return }
        ScreenCaptureRing.shared.warmUp(settings: BackendSettings.current())
        SpeechInput.shared.warmUp(localeIdentifier: agent.voiceLocaleIdentifier)
        if panel == nil {
            let panelSize = NSSize(width: 396, height: 66)
            let window = FloatingAssistantPanel(
                contentRect: NSRect(origin: .zero, size: panelSize),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            window.isFloatingPanel = true
            window.level = .statusBar
            window.backgroundColor = .clear
            window.isOpaque = false
            window.hasShadow = false
            window.hidesOnDeactivate = false
            window.isMovableByWindowBackground = true
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.isReleasedWhenClosed = false
            window.onEscape = { [weak self] in
                guard let self else { return }
                if self.agent?.sessionState.isBusy == true {
                    self.agent?.stopTask()
                } else {
                    self.hide()
                }
            }
            let host = NSHostingView(rootView: AssistantInputPanel(
                agent: agent,
                close: { [weak self] in self?.hide() }
            ))
            host.frame = NSRect(origin: .zero, size: panelSize)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            window.contentView = host
            if let screen = NSScreen.main {
                let visible = screen.visibleFrame
                window.setFrameOrigin(NSPoint(
                    x: round(visible.midX - panelSize.width / 2),
                    y: round(visible.maxY - panelSize.height - 6)
                ))
            }
            panel = window
        }
        panel?.level = .statusBar
        panel?.ignoresMouseEvents = false
        panel?.makeKeyAndOrderFront(nil)
    }
}

private final class FloatingAssistantPanel: NSPanel {
    var onEscape: (() -> Void)?
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        onEscape?()
    }
}

private struct FloatingGlassBackground: NSViewRepresentable {
    var isDark: Bool

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.wantsLayer = true
        view.layer?.cornerRadius = 26
        view.layer?.masksToBounds = true
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }
}

/// Non-observable, heavily damped microphone level store so 120Hz voice animations read
/// smooth audio energy directly inside their own TimelineView without ever triggering
/// SwiftUI re-layout of the surrounding text field or pill bar.
final class LiveVoiceMeter: @unchecked Sendable {
    static let shared = LiveVoiceMeter()
    private let lock = NSLock()
    private var target: Double = 0
    private var current: Double = 0

    func push(_ raw: Double) {
        let clamped = min(1.0, max(0.0, raw))
        lock.withLock { target = clamped }
    }

    func reset() {
        lock.withLock {
            target = 0
            current = 0
        }
    }

    /// Call once per 120Hz frame to smoothly glide toward the latest mic level.
    func nextSmoothed() -> Double {
        lock.withLock {
            let alpha = target > current ? 0.08 : 0.035
            current += (target - current) * alpha
            return current
        }
    }

    func currentSmoothed() -> Double {
        lock.withLock { current }
    }
}

/// Minimalist 120Hz GPU-rendered liquid-glass Skydive orb.
struct SkydiveOrbView: View {
    enum VisualState: Equatable {
        case idle
        case listening
        case active
        case attention
        case success
        case error
    }

    var state: VisualState
    var size: CGFloat = 30

    private var palette: (core: Color, mid: Color, accent: Color, edge: Color, glow: Color) {
        switch state {
        case .idle:
            return (
                Color(red: 0.78, green: 0.95, blue: 1.00),
                Color(red: 0.18, green: 0.58, blue: 1.00),
                Color(red: 0.44, green: 0.42, blue: 1.00),
                Color(red: 0.06, green: 0.22, blue: 0.64),
                Color(red: 0.22, green: 0.62, blue: 1.00)
            )
        case .listening:
            return (
                Color(red: 0.80, green: 1.00, blue: 0.98),
                Color(red: 0.08, green: 0.86, blue: 0.96),
                Color(red: 0.58, green: 0.32, blue: 1.00),
                Color(red: 0.06, green: 0.28, blue: 0.78),
                Color(red: 0.12, green: 0.88, blue: 1.00)
            )
        case .active:
            return (
                Color(red: 0.86, green: 0.94, blue: 1.00),
                Color(red: 0.32, green: 0.50, blue: 1.00),
                Color(red: 0.58, green: 0.36, blue: 1.00),
                Color(red: 0.12, green: 0.14, blue: 0.64),
                Color(red: 0.36, green: 0.54, blue: 1.00)
            )
        case .attention:
            return (
                Color(red: 1.00, green: 0.94, blue: 0.74),
                Color(red: 1.00, green: 0.62, blue: 0.16),
                Color(red: 1.00, green: 0.44, blue: 0.22),
                Color(red: 0.68, green: 0.26, blue: 0.04),
                Color(red: 1.00, green: 0.62, blue: 0.18)
            )
        case .success:
            return (
                Color(red: 0.80, green: 1.00, blue: 0.92),
                Color(red: 0.16, green: 0.80, blue: 0.60),
                Color(red: 0.14, green: 0.72, blue: 0.84),
                Color(red: 0.04, green: 0.38, blue: 0.42),
                Color(red: 0.18, green: 0.80, blue: 0.62)
            )
        case .error:
            return (
                Color(red: 1.00, green: 0.82, blue: 0.80),
                Color(red: 0.98, green: 0.30, blue: 0.32),
                Color(red: 0.92, green: 0.18, blue: 0.46),
                Color(red: 0.56, green: 0.06, blue: 0.14),
                Color(red: 0.98, green: 0.30, blue: 0.32)
            )
        }
    }

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            let colors = palette
            let isListening = (state == .listening)
            let speed: Double = state == .active ? 1.55 : (isListening ? 1.75 : 0.88)
            let breath = (sin(t * (isListening ? 2.4 : 1.45)) + 1.0) * 0.5
            let aliveScale: CGFloat = 1.0 + CGFloat(breath) * (isListening ? 0.032 : 0.026)

            Canvas { ctx, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let r = (size / 2) * aliveScale
                let sphereRect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                let spherePath = Path(ellipseIn: sphereRect)

                // Soft ambient halo: alive gentle breathing when idle, vivid aurora when listening
                let haloR = r * (isListening ? (1.46 + CGFloat(breath) * 0.12) : (1.34 + CGFloat(breath) * 0.08))
                let haloRect = CGRect(x: center.x - haloR, y: center.y - haloR, width: haloR * 2, height: haloR * 2)
                let haloAlpha = isListening ? (0.44 + breath * 0.18) : (0.24 + breath * 0.12)
                ctx.fill(
                    Path(ellipseIn: haloRect),
                    with: .radialGradient(
                        Gradient(colors: [
                            colors.glow.opacity(haloAlpha),
                            colors.glow.opacity(0.0)
                        ]),
                        center: center,
                        startRadius: r * 0.45,
                        endRadius: haloR
                    )
                )

                // Clip interior fluid shaders to the sphere
                ctx.drawLayer { layer in
                    layer.clip(to: spherePath)

                    // Base deep sphere gradient
                    layer.fill(
                        spherePath,
                        with: .radialGradient(
                            Gradient(colors: [colors.mid, colors.edge]),
                            center: CGPoint(x: center.x - r * 0.18, y: center.y - r * 0.20),
                            startRadius: 0,
                            endRadius: r * 1.15
                        )
                    )

                    // Fluid internal light cloud 1 (normal blend — silky color depth, zero white blowout)
                    let orbit1 = isListening ? r * 0.36 : r * 0.28
                    let c1x = center.x + CGFloat(cos(t * speed)) * orbit1
                    let c1y = center.y + CGFloat(sin(t * speed * 1.22)) * orbit1
                    let c1 = CGPoint(x: c1x, y: c1y)
                    layer.fill(
                        spherePath,
                        with: .radialGradient(
                            Gradient(colors: [colors.core.opacity(isListening ? 0.62 : 0.48), .clear]),
                            center: c1,
                            startRadius: 0,
                            endRadius: r * 0.95
                        )
                    )

                    // Fluid internal light cloud 2 (counter-orbiting accent tint)
                    let orbit2 = isListening ? r * 0.38 : r * 0.30
                    let c2x = center.x + CGFloat(cos(-t * speed * 0.85 + 2.2)) * orbit2
                    let c2y = center.y + CGFloat(sin(-t * speed * 1.02 + 2.2)) * orbit2
                    let c2 = CGPoint(x: c2x, y: c2y)
                    layer.fill(
                        spherePath,
                        with: .radialGradient(
                            Gradient(colors: [colors.accent.opacity(isListening ? 0.58 : 0.42), .clear]),
                            center: c2,
                            startRadius: 0,
                            endRadius: r * 0.92
                        )
                    )

                    // Gentle drifting inner shimmer (subtle, never clips to white)
                    let nucX = center.x + CGFloat(sin(t * speed * 0.72 + 0.9)) * r * 0.18
                    let nucY = center.y + CGFloat(cos(t * speed * 0.94 + 0.4)) * r * 0.18
                    layer.fill(
                        spherePath,
                        with: .radialGradient(
                            Gradient(colors: [Color.white.opacity(0.22 + breath * 0.08), .clear]),
                            center: CGPoint(x: nucX, y: nucY),
                            startRadius: 0,
                            endRadius: r * 0.48
                        )
                    )

                    // Subtle top-left glass specular crescent
                    let specRect = CGRect(
                        x: center.x - r * 0.56,
                        y: center.y - r * 0.84,
                        width: r * 1.02,
                        height: r * 0.44
                    )
                    layer.fill(
                        Path(ellipseIn: specRect),
                        with: .linearGradient(
                            Gradient(colors: [Color.white.opacity(0.40), Color.white.opacity(0.0)]),
                            startPoint: CGPoint(x: specRect.midX, y: specRect.minY),
                            endPoint: CGPoint(x: specRect.midX, y: specRect.maxY)
                        )
                    )
                }

                // Crisp glass rim
                ctx.stroke(
                    Path(ellipseIn: sphereRect.insetBy(dx: 0.4, dy: 0.4)),
                    with: .linearGradient(
                        Gradient(colors: [Color.white.opacity(0.40), Color.white.opacity(0.06)]),
                        startPoint: CGPoint(x: sphereRect.minX, y: sphereRect.minY),
                        endPoint: CGPoint(x: sphereRect.maxX, y: sphereRect.maxY)
                    ),
                    lineWidth: 0.8
                )
            }
            .frame(width: size + 12, height: size + 12)
        }
    }
}

/// Unified 28x28 circular voice button matching the circular send button's exact geometry:
/// clean `mic.fill` when idle, and 4 smooth 120Hz vertical voice bars inside the same 28x28 circle when recording.
private struct LiveVoiceCircleButton: View {
    var isRecording: Bool
    var isDark: Bool
    var accessibilityLabel: String
    var action: () -> Void
    @State private var hovered = false

    private var circleFill: Color {
        hovered ? Color.white : Color.white.opacity(0.92)
    }

    private var idleIconColor: Color {
        Color(white: 0.08)
    }

    private func barHeight(index i: Int, time t: TimeInterval, level: Double) -> CGFloat {
        let freqs: [Double] = [2.6, 3.2, 2.9, 2.4]
        let phases: [Double] = [0.0, 1.45, 2.9, 4.35]
        let weights: [Double] = [0.76, 1.0, 0.92, 0.72]
        let primary = (sin(t * freqs[i] + phases[i]) + 1.0) * 0.5
        let secondary = (sin(t * (freqs[i] * 0.55) - phases[i] * 0.6) + 1.0) * 0.5
        let smooth = primary * 0.72 + secondary * 0.28
        // Smoothstep easing for liquid turnaround at peaks/valleys
        let eased = smooth * smooth * (3.0 - 2.0 * smooth)
        let minH: Double = 4.4
        let span: Double = (3.8 + level * 4.8) * weights[i]
        return CGFloat(minH + eased * span)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(circleFill)
                    .frame(width: 28, height: 28)

                if isRecording {
                    TimelineView(.animation) { timeline in
                        let t = timeline.date.timeIntervalSinceReferenceDate
                        let level = LiveVoiceMeter.shared.nextSmoothed()
                        Canvas { ctx, sz in
                            let barW: CGFloat = 2.1
                            let gap: CGFloat = 2.2
                            let totalW = barW * 4 + gap * 3
                            let startX = (sz.width - totalW) / 2
                            let midY = sz.height / 2
                            for i in 0..<4 {
                                let h = barHeight(index: i, time: t, level: level)
                                let x = startX + CGFloat(i) * (barW + gap)
                                let rect = CGRect(x: x, y: midY - h / 2, width: barW, height: h)
                                ctx.fill(
                                    Path(roundedRect: rect, cornerRadius: barW / 2),
                                    with: .color(Color(white: 0.08))
                                )
                            }
                        }
                        .frame(width: 28, height: 28)
                    }
                } else {
                    Image(systemName: "mic.fill")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(idleIconColor)
                }
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

/// 28x28 white circular send button with a crisp vector upward arrow whose stroke thickness
/// optically matches the adjacent filled microphone glyph.
private struct SendArrowCircleButton: View {
    var enabled: Bool
    var accessibilityLabel: String
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(enabled ? (hovered ? Color.white : Color.white.opacity(0.92)) : Color.white.opacity(0.78))
                    .frame(width: 28, height: 28)

                Canvas { ctx, sz in
                    let cx = sz.width / 2
                    let topY: CGFloat = 8.5
                    let botY: CGFloat = 19.5
                    let head: CGFloat = 4.2
                    var p = Path()
                    p.move(to: CGPoint(x: cx, y: botY))
                    p.addLine(to: CGPoint(x: cx, y: topY))
                    p.move(to: CGPoint(x: cx - head, y: topY + head))
                    p.addLine(to: CGPoint(x: cx, y: topY))
                    p.addLine(to: CGPoint(x: cx + head, y: topY + head))
                    ctx.stroke(
                        p,
                        with: .color(Color(white: 0.08).opacity(enabled ? 0.92 : 0.34)),
                        style: StrokeStyle(lineWidth: 1.55, lineCap: .round, lineJoin: .round)
                    )
                }
                .frame(width: 28, height: 28)
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct SkydiveThinkingDots: View {
    var color: Color

    var body: some View {
        TimelineView(.animation) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = (sin(t * 4.5 - Double(index) * 0.9) + 1) * 0.5
                    Circle()
                        .fill(color.opacity(0.28 + phase * 0.65))
                        .frame(width: 5, height: 5)
                        .scaleEffect(0.85 + phase * 0.30)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 22)
        }
    }
}

private struct PillIconButton: View {
    let systemName: String
    var iconSize: CGFloat = 12
    var foreground: Color
    var background: Color = .clear
    var hoverBackground: Color
    var disabled: Bool = false
    var accessibilityLabel: String
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(background != .clear ? background : (hovered && !disabled ? hoverBackground : .clear))
                Image(systemName: systemName)
                    .font(.system(size: iconSize, weight: .regular))
                    .foregroundStyle(foreground.opacity(disabled ? 0.35 : (hovered ? 1.0 : 0.88)))
            }
            .frame(width: 28, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovered = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

private struct AssistantInputPanel: View {
    @Bindable var agent: AgentModel
    var close: () -> Void
    var onContentSizeChange: ((CGSize) -> Void)? = nil
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    @AppStorage("appearanceMode") private var appearanceMode = "dark"
    @AppStorage("highRiskCountdownSeconds") private var highRiskCountdownSeconds = 3
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var inputFocused: Bool

    private var isEnglish: Bool { appLanguage == "en-US" }
    private func t(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }

    private var isDark: Bool {
        switch appearanceMode {
        case "dark": return true
        case "light": return false
        default: return colorScheme == .dark
        }
    }

    private var primaryText: Color {
        isDark ? Color.white.opacity(0.92) : Color(white: 0.12)
    }

    private var subtleIcon: Color {
        isDark ? Color.white.opacity(0.68) : Color.black.opacity(0.62)
    }

    private var hoverFill: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.07)
    }

    private var hasText: Bool {
        !agent.task.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var orbState: SkydiveOrbView.VisualState {
        if agent.recording { return .listening }
        if agent.sessionState.isBusy { return .active }
        return .idle
    }

    private let fixedPillWidth: CGFloat = 380

    var body: some View {
        ZStack {
            HStack(alignment: .center, spacing: 10) {
                SkydiveOrbView(state: orbState, size: 30)
                    .padding(.leading, 2)

                centerContent
                    .frame(maxWidth: .infinity, alignment: .leading)

                trailingControls
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .frame(width: fixedPillWidth, height: 52)
            .background {
                ZStack {
                    FloatingGlassBackground(isDark: isDark)
                    Capsule()
                        .fill(isDark ? Color(white: 0.09).opacity(0.60) : Color.white.opacity(0.72))
                    Capsule()
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(isDark ? 0.08 : 0.40),
                                    Color.clear
                                ],
                                startPoint: .top,
                                endPoint: .center
                            )
                        )
                }
                .clipShape(Capsule())
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        LinearGradient(
                            colors: isDark
                                ? [Color.white.opacity(0.24), Color.white.opacity(0.06)]
                                : [Color.black.opacity(0.10), Color.black.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            }
            .shadow(color: Color.black.opacity(isDark ? 0.18 : 0.08), radius: 4, x: 0, y: 1.5)
            .animation(.easeInOut(duration: 0.18), value: agent.recording)
            .animation(.easeInOut(duration: 0.18), value: agent.sessionState)
            .animation(.easeInOut(duration: 0.15), value: hasText)
        }
        .frame(width: 396, height: 66)
        .preferredColorScheme(appearanceMode == "system" ? nil : (isDark ? .dark : .light))
    }

    @ViewBuilder
    private var centerContent: some View {
        if hasText && !inputFocused {
            // Single-line fixed-height marquee view pinned to the latest trailing characters.
            // Tapping anywhere immediately switches to the editable single-line TextField
            // so the user can select and edit earlier text at any time.
            let singleLineDisplay = agent.task.replacingOccurrences(of: "\n", with: " ")
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        Text(singleLineDisplay)
                            .font(.system(size: 13.5, weight: isDark ? .light : .regular))
                            .foregroundStyle(primaryText)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Color.clear
                            .frame(width: 1, height: 1)
                            .id("live-text-tail")
                    }
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .onTapGesture {
                    guard !agent.sessionState.isBusy else { return }
                    inputFocused = true
                }
                .onAppear {
                    proxy.scrollTo("live-text-tail", anchor: .trailing)
                }
                .onChange(of: singleLineDisplay) { _, _ in
                    proxy.scrollTo("live-text-tail", anchor: .trailing)
                }
            }
        } else {
            TextField(
                agent.recording ? t("正在聆听…", "Listening…") : t("输入指令…", "Ask Skydive…"),
                text: $agent.task
            )
                .textFieldStyle(.plain)
                .font(.system(size: 13.5, weight: isDark ? .light : .regular))
                .foregroundStyle(primaryText)
                .lineLimit(1)
                .focused($inputFocused)
                .disabled(agent.sessionState.isBusy)
                .onSubmit {
                    guard hasText, !agent.sessionState.isBusy else { return }
                    inputFocused = false
                    agent.submitTask()
                }
        }
    }

    private var trailingControls: some View {
        HStack(spacing: 6) {
            LiveVoiceCircleButton(
                isRecording: agent.recording,
                isDark: isDark,
                accessibilityLabel: agent.recording ? t("结束语音", "Stop voice") : t("语音输入", "Voice input")
            ) {
                let realtimeEnabled = UserDefaults.standard.bool(forKey: "realtimeVoiceEnabled")
                if !agent.recording && agent.sessionState.isBusy {
                    agent.stopTask()
                }
                if realtimeEnabled {
                    agent.setContinuousVoiceInput(!agent.recording)
                } else {
                    agent.toggleVoice(continuous: false)
                }
            }

            if agent.sessionState.isBusy {
                PillIconButton(
                    systemName: "stop.fill",
                    iconSize: 10,
                    foreground: Color(white: 0.08),
                    background: Color.white.opacity(0.92),
                    hoverBackground: .white,
                    accessibilityLabel: t("停止", "Stop")
                ) {
                    agent.stopTask()
                }
            } else {
                SendArrowCircleButton(
                    enabled: hasText,
                    accessibilityLabel: t("运行", "Run")
                ) {
                    inputFocused = false
                    agent.submitTask()
                }
            }

            PillIconButton(
                systemName: "xmark",
                iconSize: 10.5,
                foreground: isDark ? Color.white.opacity(0.45) : Color.black.opacity(0.42),
                hoverBackground: hoverFill,
                accessibilityLabel: t("隐藏悬浮窗", "Hide floating panel")
            ) {
                close()
            }
        }
    }
}
