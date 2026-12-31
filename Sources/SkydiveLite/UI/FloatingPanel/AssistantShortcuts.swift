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
    var encoded: String {
        guard let data = try? JSONEncoder().encode(self),
              let text = String(data: data, encoding: .utf8) else {
            return keyLabel
        }
        return text
    }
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
                        .frame(width: 48, height: 28)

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
        DispatchQueue.main.async {
            AssistantShortcuts.shared.register()
        }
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
                if agent.recording && agent.continuousVoiceInput {
                    agent.stopAllVoiceInput()
                }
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
        agent?.stopAllVoiceInput()
        ScreenCaptureRing.shared.stop()
        panel?.orderOut(nil)
        updatePanelVisibility(false)
    }

    private func updatePanelVisibility(_ visible: Bool) {
        guard let agent, let host = panel?.contentView as? NSHostingView<AssistantInputPanel> else { return }
        host.rootView = AssistantInputPanel(
            agent: agent,
            isVisible: visible,
            close: { [weak self] in self?.hide() }
        )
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
                isVisible: true,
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
        } else {
            updatePanelVisibility(true)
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

