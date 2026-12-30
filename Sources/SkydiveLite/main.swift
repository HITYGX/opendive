import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Observation
import Security
import Speech
import SwiftUI

@main
struct SkydiveLiteApp: App {
    @State private var agent = AgentModel()
    var body: some Scene {
        WindowGroup("设置", id: "settings") {
            MainView(agent: agent)
                .onAppear { AssistantShortcuts.shared.start(agent: agent) }
                .background(WindowSizeEnforcer(fixedSize: NSSize(width: 760, height: 520)))
        }
            .defaultSize(width: 760, height: 520)
            .windowResizability(.contentSize)
            .windowStyle(.hiddenTitleBar)
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("打开助手") { AssistantShortcuts.shared.show() }
                    Button("打开设置") {
                        NSApp.activate(ignoringOtherApps: true)
                        NSApp.windows.first?.makeKeyAndOrderFront(nil)
                    }
                    .keyboardShortcut(",", modifiers: .command)
                }
            }
        MenuBarExtra("Skydive Lite", systemImage: "sparkles") {
            MenuBarMenu()
        }.menuBarExtraStyle(.menu)
    }
}

struct MenuBarMenu: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("打开设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        Divider()
        Button("退出 Skydive Lite") { NSApp.terminate(nil) }
    }
}

private struct WindowSizeEnforcer: NSViewRepresentable {
    var fixedSize: NSSize

    func makeNSView(context: Context) -> NSView {
        let view = FixedWindowSizeView()
        view.fixedSize = fixedSize
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        guard let view = nsView as? FixedWindowSizeView else { return }
        view.fixedSize = fixedSize
        view.enforceFixedSize()
    }
}

private final class FixedWindowSizeView: NSView {
    var fixedSize = NSSize(width: 760, height: 520)

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        enforceFixedSize()
    }

    func enforceFixedSize() {
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window else { return }
            window.styleMask.remove(.resizable)
            window.standardWindowButton(.zoomButton)?.isEnabled = false
            window.collectionBehavior.remove(.fullScreenPrimary)
            window.collectionBehavior.insert(.fullScreenNone)
            window.contentMinSize = self.fixedSize
            window.contentMaxSize = self.fixedSize
            let contentSize = window.contentView?.frame.size ?? self.fixedSize
            if abs(contentSize.width - self.fixedSize.width) > 0.5 || abs(contentSize.height - self.fixedSize.height) > 0.5 {
                window.setContentSize(self.fixedSize)
            }
        }
    }
}

struct AppChoice: Identifiable, Hashable {
    var id: String
    var name: String
}

@MainActor
@Observable final class AgentModel {
    var endpoint = UserDefaults.standard.string(forKey: "endpoint") ?? "https://api.openai.com/v1"
    var model = UserDefaults.standard.string(forKey: "model") ?? "gpt-4.1-mini"
    var targetBundleID = UserDefaults.standard.string(forKey: "targetApp") ?? ""
    var targetApps: [AppChoice] = []
    var voiceLocaleIdentifier = UserDefaults.standard.string(forKey: "voiceLocale") ?? "system"
    var apiKey = ""
    var task = ""
    var plan: Plan?
    var status = "准备就绪"
    var sessionState: TaskSessionState = .idle
    var busy = false
    var recording = false
    var continuousVoiceInput = false
    var screenshot: NSImage?
    var log: [String] = []

    private let session = TaskSessionCoordinator()
    private var terminateObserver: NSObjectProtocol?
    private var executedHistory: [String] = []
    private var currentTurnIndex: Int = 0
    private var submittedTask = ""
    private var voiceGeneration = UUID()
    private(set) var voiceTranscript = ""

    init() {
        let currentProvider = UserDefaults.standard.string(forKey: "modelProvider") ?? "openai"
        apiKey = Keychain.read(account: currentProvider) ?? ""
        refreshApps()
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                SpeechInput.shared.stop()
                self?.liveSession.stop()
                self?.session.shutdown()
            }
        }
    }

    func refreshApps() {
        targetApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .compactMap { app in app.bundleIdentifier.map { AppChoice(id: $0, name: app.localizedName ?? $0) } }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        if targetBundleID.isEmpty, let first = targetApps.first { targetBundleID = first.id }
    }

    var accessibilityReady: Bool { AXIsProcessTrusted() }

    func requestPermissions() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = CGRequestScreenCaptureAccess()
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        SFSpeechRecognizer.requestAuthorization { _ in }
        status = "请在系统设置中允许屏幕录制、辅助功能和麦克风访问，然后重启应用。"
    }

    private var realtimeSilenceTask: Task<Void, Never>?
    private var realtimeCommittedPrefix = ""
    private var realtimeVoiceActive = false
    private let liveSession = LiveSessionCoordinator()

    func setRealtimeVoiceInteraction(_ enabled: Bool) {
        realtimeVoiceActive = enabled
        realtimeSilenceTask?.cancel()
        realtimeSilenceTask = nil
        realtimeCommittedPrefix = ""
        liveSession.stop()
        if enabled {
            let settings = BackendSettings.current(endpoint: endpoint, model: model, targetBundleID: targetBundleID)
            if LiveSessionCoordinator.supportsRealtimeAudio(providerID: settings.providerID, apiKey: apiKey) {
                SpeechInput.shared.stop()
                session.stopSpeech()
                voiceTranscript = ""
                recording = true
                continuousVoiceInput = true
                liveSession.start(
                    settings: settings,
                    apiKey: apiKey,
                    onAudioLevel: { level in
                        LiveVoiceMeter.shared.push(level)
                    },
                    onTranscript: { [weak self] text, _ in
                        guard let self, self.realtimeVoiceActive else { return }
                        self.voiceTranscript = text
                        self.task = text
                    },
                    onStatus: { [weak self] msg in
                        guard let self, self.realtimeVoiceActive else { return }
                        self.status = msg
                    },
                    onRunTask: { [weak self] instruction in
                        guard let self else { return }
                        self.submitTask(overrideText: instruction)
                    },
                    onStopTask: { [weak self] in
                        guard let self else { return }
                        if self.sessionState.isBusy {
                            self.stopTask()
                        }
                    },
                    onFallbackToSTT: { [weak self] reason in
                        guard let self, self.realtimeVoiceActive else { return }
                        self.log.append("实时音频流降级为本机语音识别：\(reason)")
                        self.startRealtimeListeningLoop()
                    }
                )
            } else {
                startRealtimeListeningLoop()
            }
        } else {
            recording = false
            LiveVoiceMeter.shared.reset()
            continuousVoiceInput = false
            SpeechInput.shared.stop()
        }
    }

    private func startRealtimeListeningLoop() {
        guard realtimeVoiceActive else { return }
        SpeechInput.shared.setLocale(voiceLocaleIdentifier)
        session.stopSpeech()
        let generation = UUID()
        voiceGeneration = generation
        voiceTranscript = ""
        realtimeCommittedPrefix = ""
        recording = true
        continuousVoiceInput = true
        status = "实时语音交互已开启，正在聆听…"
        SpeechInput.shared.start(onLevel: { level in
            LiveVoiceMeter.shared.push(level)
        }) { [weak self] text in
            Task { @MainActor in
                guard let self, self.realtimeVoiceActive, self.voiceGeneration == generation else { return }
                self.voiceTranscript = text
                let delta = self.extractRealtimeDelta(from: text)
                guard !delta.isEmpty else { return }
                // Show full accumulated transcript in the floating bar so earlier sentences remain visible.
                self.task = text

                // Immediate voice barge-in: if a task is currently running and the user speaks,
                // stop/interrupt execution immediately without waiting for silence.
                if case .stop = InstantCommandRouter.match(delta, isEnglish: BackendSettings.current().isEnglish) {
                    self.realtimeCommittedPrefix = text
                    self.realtimeSilenceTask?.cancel()
                    self.stopTask()
                    return
                }
                if self.sessionState.isBusy && delta.count >= 2 {
                    self.stopTask()
                }

                self.realtimeSilenceTask?.cancel()
                self.realtimeSilenceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(950))
                    guard !Task.isCancelled, let self, self.realtimeVoiceActive, self.voiceGeneration == generation else { return }
                    let utterance = self.extractRealtimeDelta(from: self.voiceTranscript)
                    guard utterance.count >= 2 else { return }
                    self.realtimeCommittedPrefix = self.voiceTranscript
                    self.submitTask(overrideText: utterance)
                }
            }
        } onError: { [weak self] error in
            Task { @MainActor in
                guard let self, self.voiceGeneration == generation else { return }
                self.recording = false
                self.realtimeSilenceTask?.cancel()
                if self.realtimeVoiceActive {
                    // Restart listening cleanly after SFSpeechRecognizer's ~60s session boundary
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(450))
                        guard let self, self.realtimeVoiceActive else { return }
                        self.startRealtimeListeningLoop()
                    }
                } else {
                    self.continuousVoiceInput = false
                    self.status = "语音输入失败：\(error)"
                }
            }
        }
    }

    private func extractRealtimeDelta(from fullText: String) -> String {
        let trimmedFull = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = realtimeCommittedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prefix.isEmpty, trimmedFull.hasPrefix(prefix) {
            return String(trimmedFull.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        return trimmedFull
    }

    func setContinuousVoiceInput(_ enabled: Bool) {
        let realtimeSettingOn = UserDefaults.standard.bool(forKey: "realtimeVoiceEnabled")
        if enabled && realtimeSettingOn {
            setRealtimeVoiceInteraction(true)
        } else {
            realtimeVoiceActive = false
            realtimeSilenceTask?.cancel()
            realtimeSilenceTask = nil
            liveSession.stop()
            continuousVoiceInput = false
            if recording { toggleVoice() }
        }
    }

    func toggleVoice(continuous: Bool = false) {
        SpeechInput.shared.setLocale(voiceLocaleIdentifier)
        if recording {
            voiceGeneration = UUID()
            SpeechInput.shared.stop()
            recording = false
            LiveVoiceMeter.shared.reset()
            continuousVoiceInput = false
            status = "语音输入已结束。"
        } else {
            session.stopSpeech()
            let generation = UUID()
            voiceGeneration = generation
            voiceTranscript = ""
            recording = true
            continuousVoiceInput = continuous
            status = "正在接收语音输入"
            SpeechInput.shared.start(onLevel: { level in
                LiveVoiceMeter.shared.push(level)
            }) { [weak self] text in
                Task { @MainActor in
                    guard let self, self.recording, self.voiceGeneration == generation else { return }
                    self.voiceTranscript = text
                    self.task = text
                }
            } onError: { [weak self] error in
                Task { @MainActor in
                    guard let self, self.voiceGeneration == generation else { return }
                    self.recording = false
                    self.continuousVoiceInput = false
                    self.status = "语音输入失败：\(error)"
                }
            }
        }
    }

    func makePlan() {
        submitTask()
    }

    func submitTask(overrideText: String? = nil) {
        submittedTask = overrideText ?? task
        executedHistory = []
        currentTurnIndex = 0
        runPlanningTurn(turnIndex: 0)
    }

    private func runPlanningTurn(turnIndex: Int) {
        let settings = BackendSettings.current(endpoint: endpoint, model: model, targetBundleID: targetBundleID)
        if settings.sharedCaptureSource == "app", !settings.sharedCaptureApp.isEmpty {
            targetBundleID = settings.sharedCaptureApp
        }
        plan = nil
        UserDefaults.standard.set(endpoint, forKey: "endpoint")
        UserDefaults.standard.set(model, forKey: "model")
        UserDefaults.standard.set(targetBundleID, forKey: "targetApp")

        session.startPlanning(
            taskText: submittedTask,
            settings: settings,
            apiKey: apiKey,
            previousSteps: executedHistory,
            turnIndex: turnIndex,
            onStateChange: { [weak self] newState, message in
                guard let self else { return }
                self.sessionState = newState
                self.busy = newState.isBusy
                self.status = message
            },
            onPlanReady: { [weak self] generatedPlan in
                guard let self else { return }
                self.plan = generatedPlan
                if !generatedPlan.actions.isEmpty {
                    self.executePlan()
                } else {
                    self.sessionState = .completed
                    self.busy = false
                    self.status = generatedPlan.reply ?? generatedPlan.summary
                }
            },
            onLog: { [weak self] entry in
                self?.log.append(entry)
            },
            onLivePlan: { [weak self] livePlan in
                guard let self else { livePlan.cancel(); return }
                self.executePlan(livePlan: livePlan)
            }
        )
    }

    func executePlan(startingAt startIndex: Int = 0, livePlan: LivePlan? = nil) {
        guard plan != nil || livePlan != nil else { return }
        if livePlan == nil { AssistantShortcuts.shared.releaseFocus() }
        let plan = plan ?? Plan(summary: "", actions: [], done: false)
        let settings = BackendSettings.current(endpoint: endpoint, model: model, targetBundleID: targetBundleID)
        let allowAutoLoop = currentTurnIndex < 19
        session.executePlan(
            plan,
            startingAt: startIndex,
            livePlan: livePlan,
            isFirstTurn: currentTurnIndex == 0,
            settings: settings,
            onBeforeActionExecution: { AssistantShortcuts.shared.suspendPanelForExecution() },
            onAfterActionExecution: { AssistantShortcuts.shared.restorePanelAfterExecution() },
            onActionExecuted: { [weak self] completedDesc in
                self?.executedHistory.append(completedDesc)
            },
            onStateChange: { [weak self] newState, message in
                guard let self else { return }
                self.sessionState = newState
                self.busy = newState.isBusy
                self.status = message
            },
            onLog: { [weak self] entry in
                self?.log.append(entry)
            },
            onContinueNextTurn: allowAutoLoop ? { [weak self] in
                guard let self else { return }
                self.currentTurnIndex += 1
                self.runPlanningTurn(turnIndex: self.currentTurnIndex)
            } : nil
        )
    }

    func continueAfterTurnLimit() {
        currentTurnIndex = 0
        runPlanningTurn(turnIndex: 0)
    }

    func resumeExecution() {
        if case .maxTurnsReached = sessionState {
            continueAfterTurnLimit()
            return
        }
        if plan == nil {
            currentTurnIndex = 1
            runPlanningTurn(turnIndex: currentTurnIndex)
        } else {
            executePlan(startingAt: session.pausedActionIndex)
        }
    }

    func openExecutionLogs() {
        let root = ExecutionTrace.rootURL
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        NSWorkspace.shared.open(session.diagnosticDirectory ?? root)
    }

    func confirmPendingAction() {
        session.respondToConfirmation(.approve)
    }

    func skipPendingAction() {
        session.respondToConfirmation(.skip)
    }

    func stopTask() {
        let settings = BackendSettings.current(endpoint: endpoint, model: model, targetBundleID: targetBundleID)
        session.cancelAll(settings: settings) { [weak self] newState, message in
            guard let self else { return }
            self.sessionState = newState
            self.busy = false
            self.status = message
        }
    }
}

enum SettingsSection: String, CaseIterable, Identifiable {
    case general, voice, model, safety, shortcuts, privacy, about
    var id: Self { self }
    func title(isEnglish: Bool) -> String {
        switch self {
        case .general: isEnglish ? "General" : "通用"
        case .voice: isEnglish ? "Voice" : "语音"
        case .model: isEnglish ? "Models" : "模型"
        case .safety: isEnglish ? "Safety" : "安全"
        case .shortcuts: isEnglish ? "Shortcuts" : "快捷键"
        case .privacy: isEnglish ? "Privacy" : "隐私"
        case .about: isEnglish ? "About" : "关于"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .voice: "mic"
        case .model: "cpu"
        case .safety: "shield"
        case .shortcuts: "command"
        case .privacy: "lock"
        case .about: "info.circle"
        }
    }
    var searchKeywords: String {
        switch self {
        case .general: "通用 General 行为 Behaviour 语言 Language 输入模式 Input mode 执行延迟 Delay 桌面助手 Buddy 光标 Cursor 屏幕标注 Drawing 指针 Pointer 外观 Appearance 颜色模式 Color mode 强调色 Accent"
        case .voice: "语音 Voice 输入 Trigger 按住说话 Push-to-talk 免提 Hands-free 识别语言 Language 麦克风 Microphone 语音识别 Speech"
        case .model: "模型 Models 服务商 Provider OpenAI Anthropic Gemini OpenRouter 本机 Local 接口地址 Endpoint 当前模型 Model API Key 钥匙串 Keychain 测试连接 Test 截图清晰度 Detail Gemma Qwen3.5 FastVLM Jedi 视觉模型 Vision"
        case .safety: "安全 Safety 辅助功能 Accessibility 屏幕录制 Screen Recording 执行保护 Safeguards 二次确认 Confirm 高风险 Destructive 鼠标 Mouse"
        case .shortcuts: "快捷键 Shortcuts 悬浮窗 Toggle 语音 按住说话 Voice"
        case .privacy: "隐私 Privacy 截图 Screenshots 隐私模式 Private mode 密码 Passwords 不落盘 Ephemeral 钥匙串 Keychain"
        case .about: "关于 About 版本 Version 系统要求 Requirements macOS 菜单栏 Menu bar"
        }
    }
}

enum ExecutionDelayOption: String, CaseIterable, Identifiable {
    case adaptive = "智能"
    case none = "无延迟"
    case ms200 = "0.2 秒"
    case ms500 = "0.5 秒"
    case s1 = "1.0 秒"
    case s2 = "2.0 秒"
    case s3 = "3.0 秒"
    case custom = "自定义"
    var id: String { rawValue }
    func label(isEnglish: Bool) -> String {
        switch self {
        case .adaptive: isEnglish ? "Adaptive" : "智能"
        case .none: isEnglish ? "None" : "无延迟"
        case .ms200: isEnglish ? "0.2 s" : "0.2 秒"
        case .ms500: isEnglish ? "0.5 s" : "0.5 秒"
        case .s1: isEnglish ? "1.0 s" : "1.0 秒"
        case .s2: isEnglish ? "2.0 s" : "2.0 秒"
        case .s3: isEnglish ? "3.0 s" : "3.0 秒"
        case .custom: isEnglish ? "Custom" : "自定义"
        }
    }
}

enum PointerSpeedOption: String, CaseIterable, Identifiable {
    case slow = "慢速"
    case normal = "标准"
    case fast = "快速"
    var id: String { rawValue }
    func label(isEnglish: Bool) -> String {
        switch self {
        case .slow: isEnglish ? "Slow" : "慢速"
        case .normal: isEnglish ? "Normal" : "标准"
        case .fast: isEnglish ? "Fast" : "快速"
        }
    }
}

enum AppearanceOption: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"
    var id: String { rawValue }
    var storageKey: String {
        switch self {
        case .system: "system"
        case .light: "light"
        case .dark: "dark"
        }
    }
}

enum AccentPreset: String, CaseIterable, Identifiable {
    case defaultAccent, indigo, emerald, amber, rose
    var id: String { rawValue }
    var label: String {
        switch self {
        case .defaultAccent: "默认"
        case .indigo: "靛紫"
        case .emerald: "翡翠"
        case .amber: "琥珀"
        case .rose: "玫红"
        }
    }
    func color(isDark: Bool) -> Color {
        switch self {
        case .defaultAccent: isDark ? Color(red: 0.039, green: 0.518, blue: 1.000) : Color(red: 0.000, green: 0.478, blue: 1.000)
        case .indigo: Color(red: 0.467, green: 0.424, blue: 0.965)
        case .emerald: Color(red: 0.145, green: 0.725, blue: 0.545)
        case .amber: Color(red: 0.945, green: 0.615, blue: 0.165)
        case .rose: Color(red: 0.925, green: 0.345, blue: 0.485)
        }
    }
}

extension Color {
    init(hex: String, fallback: Color) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            self = fallback
            return
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }

    func toHexString() -> String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        return String(format: "#%02X%02X%02X", Int(round(ns.redComponent * 255)), Int(round(ns.greenComponent * 255)), Int(round(ns.blueComponent * 255)))
    }
}

struct LocalSpeechModel: Identifiable, Hashable {
    let id: String
    let name: String
    let sizeText: String
    let zhTag: String
    let enTag: String
    let zhDesc: String
    let enDesc: String

    func tag(isEnglish: Bool) -> String { isEnglish ? enTag : zhTag }
    func desc(isEnglish: Bool) -> String { isEnglish ? enDesc : zhDesc }

    static let catalog: [LocalSpeechModel] = [
        .init(
            id: "parakeet-v3",
            name: "Parakeet v3",
            sizeText: "670 MB",
            zhTag: "推荐",
            enTag: "Recommended",
            zhDesc: "快速且准确，支持 25 种欧洲语言。",
            enDesc: "Recommended. Accurate and quick, 25 European languages."
        ),
        .init(
            id: "canary-180m-flash",
            name: "Canary 180M Flash",
            sizeText: "580 MB",
            zhTag: "极速",
            enTag: "Fastest",
            zhDesc: "速度最快但偶有漏词，支持英、法、德、西语。",
            enDesc: "Fastest, slightly more missed words. EN, FR, DE, or ES."
        ),
        .init(
            id: "whisper-small",
            name: "Whisper Small",
            sizeText: "250 MB",
            zhTag: "轻量",
            enTag: "Compact",
            zhDesc: "体积最小，支持 99 种语言，单词识别略弱。",
            enDesc: "Smallest, 99 languages. Fast on Mac; weaker on single words."
        ),
        .init(
            id: "whisper-turbo",
            name: "Whisper Turbo",
            sizeText: "1.1 GB",
            zhTag: "高精度",
            enTag: "Accurate",
            zhDesc: "高精度 99 种语言识别，最高占用约 4 GB 内存。",
            enDesc: "Accurate, 99 languages. Uses up to 4 GB of memory."
        )
    ]
}

struct ModelProviderPreset: Identifiable, Hashable {
    let id: String
    let zhName: String
    let enName: String
    let defaultEndpoint: String
    let models: [String]
    let requiresKey: Bool

    func name(isEnglish: Bool) -> String { isEnglish ? enName : zhName }

    static let catalog: [ModelProviderPreset] = [
        .init(
            id: "openai",
            zhName: "OpenAI",
            enName: "OpenAI",
            defaultEndpoint: "https://api.openai.com/v1",
            models: ["gpt-4.1-mini", "gpt-4.1", "gpt-4o", "o4-mini"],
            requiresKey: true
        ),
        .init(
            id: "anthropic",
            zhName: "Anthropic",
            enName: "Anthropic",
            defaultEndpoint: "https://api.anthropic.com/v1",
            models: ["claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5"],
            requiresKey: true
        ),
        .init(
            id: "gemini",
            zhName: "Google Gemini",
            enName: "Google Gemini",
            defaultEndpoint: "https://generativelanguage.googleapis.com/v1beta/openai",
            models: ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"],
            requiresKey: true
        ),
        .init(
            id: "openrouter",
            zhName: "OpenRouter",
            enName: "OpenRouter",
            defaultEndpoint: "https://openrouter.ai/api/v1",
            models: ["openai/gpt-4.1-mini", "anthropic/claude-sonnet-4.5", "google/gemini-2.5-flash"],
            requiresKey: true
        ),
        .init(
            id: "custom",
            zhName: "自定义接口",
            enName: "Custom",
            defaultEndpoint: "",
            models: [],
            requiresKey: false
        )
    ]

    static func find(_ id: String) -> ModelProviderPreset {
        catalog.first(where: { $0.id == id }) ?? catalog[0]
    }
}

enum ConnectionTestStatus: Equatable {
    case idle
    case testing
    case success(Int)
    case failure(String)
}

enum ModelFetchStatus: Equatable {
    case idle
    case fetching
    case success(Int)
    case failure(String)
}

struct LocalNeuralVoice: Identifiable, Hashable {
    let id: String
    let zhName: String
    let enName: String
    let sizeText: String
    let zhSample: String
    let enSample: String
    let pitch: Float
    let baseRateOffset: Float

    func name(isEnglish: Bool) -> String { isEnglish ? enName : zhName }
    func sample(isEnglish: Bool) -> String { isEnglish ? enSample : zhSample }

    static let catalog: [LocalNeuralVoice] = [
        .init(
            id: "aoede",
            zhName: "Aoede · 轻松自然女声",
            enName: "Aoede · Natural Female",
            sizeText: "82 MB",
            zhSample: "你好，我是 Aoede。当前页面已经看好了，需要我帮你执行下一步吗？",
            enSample: "Hi, I'm Aoede. Your screen is ready—shall I take the next step for you?",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "kore",
            zhName: "Kore · 干练清晰女声",
            enName: "Kore · Clear Female",
            sizeText: "82 MB",
            zhSample: "你好，我是 Kore。所有操作步骤都已规划完成，随时可以开始执行。",
            enSample: "Hello, I'm Kore. Every step is planned and ready whenever you confirm.",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "puck",
            zhName: "Puck · 活泼青年男声",
            enName: "Puck · Upbeat Male",
            sizeText: "82 MB",
            zhSample: "嗨，我是 Puck！有什么桌面上的琐事，直接交给我来处理就好。",
            enSample: "Hey, I'm Puck! Just tell me what you need done on your desktop.",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "charon",
            zhName: "Charon · 沉稳成熟男声",
            enName: "Charon · Calm Male",
            sizeText: "82 MB",
            zhSample: "你好，我是 Charon。我会稳妥地协助你完成每一步桌面操作。",
            enSample: "Hello, I'm Charon. I will carefully guide and execute each step on your Mac.",
            pitch: 1.0,
            baseRateOffset: 0.0
        )
    ]
}

struct SearchableSetting: Identifiable, Hashable {
    let id: String
    let zhTitle: String
    let enTitle: String
    let section: SettingsSection
    let keywords: String

    func title(isEnglish: Bool) -> String { isEnglish ? enTitle : zhTitle }

    static let all: [SearchableSetting] = [
        // 通用
        .init(id: "gen.language", zhTitle: "应用语言", enTitle: "App language", section: .general, keywords: "语言 Language 简体中文 English 跟随系统 System 偏好"),
        .init(id: "gen.speed", zhTitle: "执行延迟", enTitle: "Execution delay", section: .general, keywords: "行为 Behaviour 速度 Speed 延迟 Delay 时间 等待 自定义 Custom"),
        .init(id: "gen.buddy", zhTitle: "显示桌面助手浮标", enTitle: "Show the buddy", section: .general, keywords: "行为 Behaviour 浮标 悬浮 助手 Buddy"),
        .init(id: "gen.cursor", zhTitle: "空闲时跟随光标", enTitle: "Follow my cursor when idle", section: .general, keywords: "行为 Behaviour 鼠标 光标 Cursor Idle"),
        .init(id: "gen.colorMode", zhTitle: "颜色模式", enTitle: "Color mode", section: .general, keywords: "外观 Appearance 主题 Theme 浅色 Light 深色 Dark 跟随系统 System"),
        .init(id: "gen.accent", zhTitle: "强调色", enTitle: "Accent color", section: .general, keywords: "外观 Appearance 颜色 Color 调色盘 Hex"),
        // 语音
        .init(id: "voice.realtime", zhTitle: "实时语音交互", enTitle: "Realtime voice interaction", section: .voice, keywords: "连续 语音交互 Live Voice"),
        .init(id: "voice.mic", zhTitle: "麦克风", enTitle: "Microphone", section: .voice, keywords: "语音输入 Voice Microphone Device 麦克风 输入源"),
        .init(id: "voice.source", zhTitle: "识别方式", enTitle: "Recognition", section: .voice, keywords: "语音输入 Cloud Local 云端 本地模型 Live"),
        .init(id: "voice.models", zhTitle: "本机语音模型", enTitle: "Local Models", section: .voice, keywords: "Parakeet Canary Whisper Small Turbo Download 下载"),
        .init(id: "voice.speak", zhTitle: "朗读回复", enTitle: "Speak replies", section: .voice, keywords: "语音朗读 Spoken replies TTS"),
        .init(id: "voice.persona", zhTitle: "语音音色", enTitle: "Voice", section: .voice, keywords: "语音朗读 语音库 Voice Library Aoede Kore Puck Charon 音色"),
        .init(id: "voice.rate", zhTitle: "语速", enTitle: "Rate", section: .voice, keywords: "语音朗读 Slow Fast 语速"),
        // 模型
        .init(id: "model.provider", zhTitle: "服务商", enTitle: "Provider", section: .model, keywords: "模型服务 OpenAI Anthropic Gemini OpenRouter 自定义"),
        .init(id: "model.endpoint", zhTitle: "接口地址", enTitle: "Endpoint URL", section: .model, keywords: "模型服务 Provider OpenAI Endpoint URL"),
        .init(id: "model.key", zhTitle: "API Key", enTitle: "API Key", section: .model, keywords: "模型服务 密钥 钥匙串 Keychain"),
        .init(id: "model.test", zhTitle: "连通性测试", enTitle: "Connection test", section: .model, keywords: "测试连接 Test Connection 延迟 Latency"),
        .init(id: "model.name", zhTitle: "当前模型", enTitle: "Active model", section: .model, keywords: "模型配置 Model ID gpt claude gemini"),
        .init(id: "model.detail", zhTitle: "截图清晰度", enTitle: "Screenshot detail", section: .model, keywords: "模型配置 视觉 Vision 自动 Auto 标准 Low 高清 High"),
        // 安全
        .init(id: "safety.confirm", zhTitle: "高风险操作确认", enTitle: "Confirm high-risk actions", section: .safety, keywords: "执行保护 Safeguards Confirm 删除 付款 密码 消息"),
        .init(id: "safety.countdown", zhTitle: "确认倒计时", enTitle: "Confirmation countdown", section: .safety, keywords: "执行保护 倒计时 Countdown seconds 秒"),
        .init(id: "safety.pointerPause", zhTitle: "移动指针时暂停", enTitle: "Pause when pointer moves", section: .safety, keywords: "鼠标移动 暂停 接管"),
        // 快捷键
        .init(id: "key.toggle", zhTitle: "显示或隐藏悬浮窗", enTitle: "Show or hide assistant", section: .shortcuts, keywords: "全局 快捷键 Toggle Overlay"),
        .init(id: "key.voice", zhTitle: "按住说话", enTitle: "Push to Talk", section: .shortcuts, keywords: "语音 Voice 输入 快捷键"),
        .init(id: "key.mic", zhTitle: "开启或关闭语音输入", enTitle: "Toggle voice input", section: .shortcuts, keywords: "麦克风 Mic 语音 Dictation"),
        // 隐私
        .init(id: "priv.scope", zhTitle: "共享范围", enTitle: "Sharing scope", section: .privacy, keywords: "截图 屏幕 应用 App Screen Share"),
        .init(id: "priv.mask", zhTitle: "屏蔽敏感信息", enTitle: "Mask sensitive info", section: .privacy, keywords: "截图隐私 Capture Private Password 密码 敏感信息"),
        .init(id: "privacy.ax", zhTitle: "辅助功能权限", enTitle: "Accessibility permission", section: .privacy, keywords: "系统权限 Accessibility 辅助功能"),
        .init(id: "privacy.mic", zhTitle: "麦克风权限", enTitle: "Microphone permission", section: .privacy, keywords: "系统权限 Microphone 麦克风 语音"),
        .init(id: "privacy.screen", zhTitle: "屏幕录制权限", enTitle: "Screen recording permission", section: .privacy, keywords: "系统权限 Screen Recording 屏幕录制"),
    ]
}

struct MainView: View {
    @Bindable var agent: AgentModel
    @State private var selection: SettingsSection? = .general
    @State private var detailScrollResetID = UUID()
    @State private var searchText = ""
    @State private var selectedSearchResultID: String? = nil

    // Appearance
    @AppStorage("appearanceMode") private var appearanceMode = "dark"
    @AppStorage("customAccentHex") private var customAccentHex = ""
    @State private var openDropdownID: String? = nil

    @AppStorage("assistantToggleShortcut") private var assistantToggleShortcut = "K"
    @AppStorage("assistantVoiceShortcut") private var assistantVoiceShortcut = "V"
    @AppStorage("assistantMicShortcut") private var assistantMicShortcut = "M"

    // General
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    @AppStorage("executionDelay") private var executionDelay = ExecutionDelayOption.adaptive.rawValue
    @AppStorage("customDelaySeconds") private var customDelaySeconds = "1.5"
    @AppStorage("showBuddy") private var showBuddy = false
    @AppStorage("followCursorWhenIdle") private var followCursorWhenIdle = false
    @AppStorage("pointerSpeed") private var pointerSpeed = PointerSpeedOption.normal.rawValue

    // Voice
    @AppStorage("voiceInputDeviceID") private var voiceInputDeviceID = "default"
    @AppStorage("voiceRecognitionSource") private var voiceRecognitionSource = "cloud"
    @AppStorage("realtimeVoiceEnabled") private var realtimeVoiceEnabled = false
    @AppStorage("activeLocalSpeechModelID") private var activeLocalSpeechModelID = ""
    @AppStorage("downloadedSpeechModelsCSV") private var downloadedSpeechModelsCSV = ""
    @AppStorage("speakReplies") private var speakReplies = true
    @AppStorage("spokenVoiceName") private var spokenVoiceName = "default"
    @AppStorage("spokenRate") private var spokenRate = 0.5
    @AppStorage("downloadedNeuralVoicesCSV") private var downloadedNeuralVoicesCSV = "aoede"
    @State private var neuralDownloadProgress: [String: Double] = [:]
    @State private var playingSampleVoiceID: String? = nil
    @State private var downloadingProgress: [String: Double] = [:]
    @State private var audioInputDevices: [(value: String, label: String)] = []

    // Models
    @AppStorage("modelProvider") private var modelProvider = "openai"
    @AppStorage("visionDetail") private var visionDetail = "自动"
    @State private var fetchedModelsByProvider: [String: [String]] = [:]
    @State private var modelFetchStatus: ModelFetchStatus = .idle
    @State private var speechModelError = ""
    @State private var showAPIKey = false
    @State private var connectionTestStatus: ConnectionTestStatus = .idle
    @State private var hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibilityPermission = AXIsProcessTrusted()
    @State private var hasMicrophonePermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized

    // Safety
    @AppStorage("confirmHighRiskActions") private var confirmHighRiskActions = true
    @AppStorage("highRiskCountdownSeconds") private var highRiskCountdownSeconds = 3
    @AppStorage("pauseWhenPointerMoves") private var pauseWhenPointerMoves = true

    // Privacy
    @AppStorage("maskSensitiveInfo") private var maskSensitiveInfo = true
    @AppStorage("sharedCaptureSource") private var sharedCaptureSource = "screen"
    @AppStorage("sharedCaptureApp") private var sharedCaptureApp = ""

    @Environment(\.colorScheme) private var colorScheme
    @State private var systemIsDark: Bool = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")

    private var isDark: Bool {
        switch appearanceMode {
        case "dark": return true
        case "light": return false
        default: return systemIsDark
        }
    }

    private func applyAppAppearance(_ mode: String) {
        let target: NSAppearance?
        switch mode {
        case "light": target = NSAppearance(named: .aqua)
        case "dark": target = NSAppearance(named: .darkAqua)
        default: target = nil
        }
        NSApp.appearance = target
        for window in NSApp.windows {
            window.appearance = target
        }
        systemIsDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
    }
    private var isEnglish: Bool {
        switch appLanguage {
        case "en-US": return true
        case "zh-CN": return false
        default: return !(Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") ?? true)
        }
    }
    private func t(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }
    private var defaultAccentColor: Color {
        isDark ? Color(red: 0.039, green: 0.518, blue: 1.000) : Color(red: 0.000, green: 0.478, blue: 1.000)
    }
    private var accentColor: Color {
        customAccentHex.isEmpty ? defaultAccentColor : Color(hex: customAccentHex, fallback: defaultAccentColor)
    }
    private var accentDisplayHex: String {
        customAccentHex.isEmpty ? (isDark ? "#0A84FF" : "#007AFF") : customAccentHex.uppercased()
    }

    // Exact light/dark palette matching reference screenshots
    private var sidebarTintOverlay: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 34/255, green: 34/255, blue: 34/255, alpha: 0.72))
               : Color(nsColor: NSColor(srgbRed: 245/255, green: 245/255, blue: 246/255, alpha: 0.78))
    }
    private var sidebarDivider: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 42/255, green: 42/255, blue: 42/255, alpha: 1))
               : Color(nsColor: NSColor(srgbRed: 235/255, green: 235/255, blue: 237/255, alpha: 1))
    }
    private var sidebarSelection: Color {
        isDark ? Color.white.opacity(0.10) : Color(nsColor: NSColor(srgbRed: 236/255, green: 235/255, blue: 233/255, alpha: 1))
    }
    private var pageBackground: Color {
        isDark ? Color(nsColor: NSColor(srgbRed: 24/255, green: 24/255, blue: 24/255, alpha: 1))
               : Color.white
    }
    private var panelBackground: Color { .clear }
    private var panelBorder: Color { .clear }
    private var rowDividerColor: Color {
        isDark ? Color.white.opacity(0.085) : Color(nsColor: NSColor(srgbRed: 238/255, green: 238/255, blue: 240/255, alpha: 1))
    }
    private var textWeight: Font.Weight { isDark ? .light : .regular }
    private var primaryText: Color {
        isDark ? Color.white.opacity(0.90) : Color(nsColor: NSColor(srgbRed: 26/255, green: 28/255, blue: 31/255, alpha: 1))
    }
    private var secondaryText: Color { isDark ? Color.white.opacity(0.50) : Color(white: 0.48) }
    private var sectionHeaderText: Color { isDark ? Color.white.opacity(0.52) : Color(white: 0.45) }

    private var preferredColorScheme: ColorScheme? {
        switch appearanceMode {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var searchResults: [SearchableSetting] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        return SearchableSetting.all.filter {
            $0.zhTitle.localizedCaseInsensitiveContains(query)
                || $0.enTitle.localizedCaseInsensitiveContains(query)
                || $0.section.title(isEnglish: false).localizedCaseInsensitiveContains(query)
                || $0.section.title(isEnglish: true).localizedCaseInsensitiveContains(query)
                || $0.keywords.localizedCaseInsensitiveContains(query)
        }
    }

    private var sidebarSearchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(secondaryText)
            TextField(t("搜索", "Search"), text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))
                .foregroundStyle(primaryText)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                    selectedSearchResultID = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.03), in: Capsule())
        .overlay(
            Capsule()
                .stroke(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
        )
    }

    private func searchResultRow(_ item: SearchableSetting) -> some View {
        let isSelected = selectedSearchResultID == item.id
        return Button {
            withAnimation(.easeInOut(duration: 0.12)) {
                selectedSearchResultID = item.id
                selection = item.section
            }
            detailScrollResetID = UUID()
            openDropdownID = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: item.section.symbol)
                    .font(.system(size: 13, weight: .light))
                    .foregroundStyle(isSelected ? primaryText : secondaryText)
                    .frame(width: 18, alignment: .center)
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title(isEnglish: isEnglish))
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(item.section.title(isEnglish: isEnglish))
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                isSelected ? sidebarSelection : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var sidebarContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            sidebarSearchBar
                .padding(.top, 42)
                .padding(.bottom, 10)

            if isSearching {
                if searchResults.isEmpty {
                    Text(t("未找到匹配设置", "No matching settings"))
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 10)
                        .padding(.top, 6)
                    Spacer(minLength: 0)
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(searchResults) { item in
                                searchResultRow(item)
                            }
                        }
                        .background(OverlayScrollViewConfigurator())
                    }
                }
            } else {
                ForEach(SettingsSection.allCases) { item in
                    navigationRow(item)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
        .frame(width: 220)
        .frame(maxHeight: .infinity, alignment: .top)
        .background {
            ZStack {
                SidebarVisualEffectView(isDark: isDark)
                sidebarTintOverlay
            }
        }
        .onChange(of: searchText) { _, _ in
            if let first = searchResults.first {
                selectedSearchResultID = first.id
                selection = first.section
            } else {
                selectedSearchResultID = nil
            }
        }
    }

    private var detailContent: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: 36)
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 20) {
                    if let selection {
                        pageHeader(selection)
                        page(selection)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 28)
                .padding(.top, 2)
                .padding(.bottom, 24)
                .background(OverlayScrollViewConfigurator())
            }
            .id(detailScrollResetID)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground)
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebarContent
            Rectangle()
                .fill(sidebarDivider)
                .frame(width: 1)
            detailContent
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground)
        .contentShape(Rectangle())
        .onTapGesture {
            if openDropdownID != nil {
                withAnimation(.easeOut(duration: 0.12)) { openDropdownID = nil }
            }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(width: 760, height: 520)
        .fontWeight(textWeight)
        .preferredColorScheme(preferredColorScheme)
        .onChange(of: agent.endpoint) { _, value in
            UserDefaults.standard.set(value, forKey: "endpoint")
            UserDefaults.standard.set(value, forKey: "providerEndpoint_\(modelProvider)")
        }
        .onChange(of: agent.model) { _, value in
            UserDefaults.standard.set(value, forKey: "model")
            UserDefaults.standard.set(value, forKey: "providerModel_\(modelProvider)")
        }
        .onChange(of: agent.targetBundleID) { _, value in UserDefaults.standard.set(value, forKey: "targetApp") }
        .onChange(of: agent.apiKey) { _, value in Keychain.write(value, account: modelProvider) }
        .onChange(of: agent.voiceLocaleIdentifier) { _, value in UserDefaults.standard.set(value, forKey: "voiceLocale") }
        .onChange(of: appearanceMode) { _, mode in
            applyAppAppearance(mode)
        }
        .onReceive(DistributedNotificationCenter.default().publisher(for: Notification.Name("AppleInterfaceThemeChangedNotification"))) { _ in
            systemIsDark = (UserDefaults.standard.string(forKey: "AppleInterfaceStyle") == "Dark")
            if appearanceMode == "system" {
                applyAppAppearance("system")
            }
        }
        .onChange(of: showBuddy) { _, _ in
            DesktopBuddyOverlay.shared.refreshVisibility()
        }
        .onChange(of: followCursorWhenIdle) { _, _ in
            DesktopBuddyOverlay.shared.refreshVisibility()
        }
        .onChange(of: realtimeVoiceEnabled) { _, enabled in
            agent.setRealtimeVoiceInteraction(enabled)
        }
        .onChange(of: voiceRecognitionSource) { _, newValue in
            if newValue == "cloud", openDropdownID == "voiceActiveModel" {
                openDropdownID = nil
            } else if newValue == "local", activeLocalSpeechModelID.isEmpty,
                      let first = LocalSpeechModel.catalog.first(where: { downloadedSpeechModels.contains($0.id) }) {
                activeLocalSpeechModelID = first.id
            }
        }
        .onAppear {
            if !["zh-CN", "en-US"].contains(appLanguage) { appLanguage = "zh-CN" }
            if !["auto", "zh-CN", "en-US"].contains(agent.voiceLocaleIdentifier) { agent.voiceLocaleIdentifier = "auto" }
            if !PointerSpeedOption.allCases.map(\.rawValue).contains(pointerSpeed) { pointerSpeed = PointerSpeedOption.normal.rawValue }
            if !["自动", "标准", "高清"].contains(visionDetail) { visionDetail = "自动" }
            if !(1...10).contains(highRiskCountdownSeconds) { highRiskCountdownSeconds = 3 }
            let validNeuralIDs = Set(LocalNeuralVoice.catalog.map(\.id))
            let cleanedDownloaded = downloadedNeuralVoices.intersection(validNeuralIDs)
            if cleanedDownloaded.isEmpty {
                downloadedNeuralVoicesCSV = "aoede"
            } else if cleanedDownloaded.count != downloadedNeuralVoices.count {
                downloadedNeuralVoicesCSV = cleanedDownloaded.sorted().joined(separator: ",")
            }
            if spokenVoiceName != "default", !validNeuralIDs.contains(spokenVoiceName) {
                spokenVoiceName = "default"
            }
            // Migrate away from removed "local" provider if previously selected
            if !ModelProviderPreset.catalog.contains(where: { $0.id == modelProvider }) {
                let fallback = ModelProviderPreset.catalog[0]
                let defaults = UserDefaults.standard
                modelProvider = fallback.id
                agent.endpoint = defaults.string(forKey: "providerEndpoint_\(fallback.id)") ?? fallback.defaultEndpoint
                agent.model = defaults.string(forKey: "providerModel_\(fallback.id)") ?? (fallback.models.first ?? "")
                agent.apiKey = Keychain.read(account: fallback.id) ?? ""
            }
            // Sync real on-disk speech models
            let installedSpeech = LocalSpeechModelManager.installedModelIDs()
            downloadedSpeechModelsCSV = installedSpeech.sorted().joined(separator: ",")
            if !activeLocalSpeechModelID.isEmpty, !installedSpeech.contains(activeLocalSpeechModelID) {
                activeLocalSpeechModelID = installedSpeech.sorted().first ?? ""
                if activeLocalSpeechModelID.isEmpty { voiceRecognitionSource = "cloud" }
            }
            refreshAudioInputDevices()
            applyAppAppearance(appearanceMode)
            DesktopBuddyOverlay.shared.attach(agent: agent)
            if realtimeVoiceEnabled {
                agent.setRealtimeVoiceInteraction(true)
            }
        }
    }

    private func pageHeader(_ section: SettingsSection) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(section.title(isEnglish: isEnglish))
                .font(.system(size: 24, weight: textWeight))
                .foregroundStyle(primaryText)
                .fixedSize(horizontal: true, vertical: false)
            if section != .about {
                Text(smallCopy(headerSubtitle(section)))
                    .font(.system(size: 12.5, weight: textWeight))
                    .foregroundStyle(secondaryText)
            }
        }
    }

    private func navigationRow(_ section: SettingsSection) -> some View {
        let isSelected = selection == section
        return Button {
            selection = section
            detailScrollResetID = UUID()
            openDropdownID = nil
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: .light))
                    .foregroundStyle(isSelected ? primaryText : secondaryText)
                    .frame(width: 18, alignment: .center)
                Text(section.title(isEnglish: isEnglish))
                    .font(.system(size: 13, weight: textWeight))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
            }
            .foregroundStyle(isSelected ? primaryText : (isDark ? Color.white.opacity(0.76) : Color(white: 0.28)))
            .padding(.horizontal, 10)
            .frame(height: 31)
            .background(
                isSelected ? sidebarSelection : .clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title(isEnglish: isEnglish))
    }

    @ViewBuilder private func page(_ section: SettingsSection) -> some View {
        switch section {
        case .general: generalPage
        case .voice: voicePage
        case .model: modelPage
        case .safety: safetyPage
        case .shortcuts: shortcutsPage
        case .privacy: privacyPage
        case .about: aboutPage
        }
    }

    private func sectionLabel(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.system(size: 16.5, weight: textWeight))
                .foregroundStyle(primaryText)
            panelDivider
        }
        .padding(.top, 4)
    }

    private var generalPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语言", "Language"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    SettingsRow(
                        title: t("应用语言", "App language"),
                        detail: t("设置应用界面语言", "Choose the app display language"),
                        primary: primaryText,
                        secondary: secondaryText
                    ) {
                        CapsuleDropdown(
                            id: "appLanguage",
                            openID: $openDropdownID,
                            options: [
                                ("zh-CN", "简体中文"),
                                ("en-US", "English")
                            ],
                            selection: $appLanguage,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondaryText: secondaryText,
                            menuWidth: 180,
                            buttonWidth: 120
                        )
                    }
                    .zIndex(openDropdownID == "appLanguage" ? 100 : 0)
                }
            }
            .zIndex(openDropdownID == "appLanguage" ? 50 : 0)

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("行为", "Behaviour"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("执行延迟", "Execution delay"),
                            detail: t("设置每步操作后的等待时长", "Set the wait time after each action"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 8) {
                                if executionDelay == ExecutionDelayOption.custom.rawValue {
                                    HStack(spacing: 4) {
                                        TextField("1.5", text: $customDelaySeconds)
                                            .textFieldStyle(.plain)
                                            .multilineTextAlignment(.trailing)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(primaryText)
                                            .frame(width: 40)
                                        Text(t("秒", "s"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(secondaryText)
                                    }
                                    .padding(.horizontal, 10)
                                    .frame(height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                }

                                CapsuleDropdown(
                                    id: "executionDelay",
                                    openID: $openDropdownID,
                                    options: ExecutionDelayOption.allCases.map { ($0.rawValue, $0.label(isEnglish: isEnglish)) },
                                    selection: $executionDelay,
                                    isDark: isDark,
                                    primaryText: primaryText,
                                    secondaryText: secondaryText,
                                    menuWidth: 148
                                )
                            }
                        }
                        .zIndex(openDropdownID == "executionDelay" ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("显示桌面助手浮标", "Show the buddy"),
                            detail: t("在屏幕边缘显示助手状态浮标", "Show the assistant status indicator at the edge of the screen"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $showBuddy, accent: accentColor, isDark: isDark)
                        }

                        panelDivider

                        SettingsRow(
                            title: t("空闲时跟随光标", "Follow my cursor when idle"),
                            detail: t("助手待命时跟随鼠标位置", "Have the assistant follow the pointer while idle"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $followCursorWhenIdle, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex(openDropdownID == "executionDelay" ? 50 : 0)

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("外观", "Appearance"))

                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("颜色模式", "Color mode"),
                            detail: t("选择浅色、深色或跟随系统外观", "Choose light, dark, or system appearance"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 10) {
                                ColorModePreviewCard(mode: "system", isSelected: appearanceMode == "system", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "system" }
                                }
                                ColorModePreviewCard(mode: "light", isSelected: appearanceMode == "light", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "light" }
                                }
                                ColorModePreviewCard(mode: "dark", isSelected: appearanceMode == "dark", accent: accentColor, isEnglish: isEnglish) {
                                    withAnimation(.easeInOut(duration: 0.15)) { appearanceMode = "dark" }
                                }
                            }
                        }

                        panelDivider

                        SettingsRow(
                            title: t("强调色", "Accent color"),
                            detail: t("从调色盘选择颜色，或输入十六进制色值", "Choose a color or enter a hexadecimal color value"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentColorPickerControl(
                                id: "accentColor",
                                openID: $openDropdownID,
                                customHex: $customAccentHex,
                                defaultColor: defaultAccentColor,
                                defaultHex: isDark ? "#0A84FF" : "#007AFF",
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                pillSurface: pillSurface,
                                pillBorder: pillBorder
                            )
                        }
                        .zIndex(openDropdownID == "accentColor" ? 100 : 0)
                    }
                }
            }
            .zIndex(openDropdownID == "accentColor" ? 50 : 0)
        }
    }

    private var pillSurface: Color {
        isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)
    }
    private var pillBorder: Color {
        isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
    }

    private var panelDivider: some View {
        Rectangle()
            .fill(rowDividerColor)
            .frame(height: 1)
    }

    private var voicePage: some View {
        let deviceOptions: [(value: String, label: String)] =
            [("default", t("系统默认", "System default"))] + audioInputDevices
        let downloadedList = LocalSpeechModel.catalog.filter { downloadedSpeechModels.contains($0.id) }
        let localModelOptions: [(value: String, label: String)] =
            [("cloud", t("云端", "Cloud"))]
            + downloadedList.map { ($0.id, t("\($0.name)（本机）", "\($0.name) (On this Mac)")) }
        let modelSelectionBinding = Binding<String>(
            get: {
                if voiceRecognitionSource == "local",
                   !activeLocalSpeechModelID.isEmpty,
                   downloadedSpeechModels.contains(activeLocalSpeechModelID) {
                    return activeLocalSpeechModelID
                }
                return "cloud"
            },
            set: { newValue in
                withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                    if newValue == "cloud" {
                        voiceRecognitionSource = "cloud"
                    } else {
                        voiceRecognitionSource = "local"
                        activeLocalSpeechModelID = newValue
                    }
                }
            }
        )
        let isInputMenuOpen = openDropdownID == "voiceDevice" || openDropdownID == "voiceActiveModel"
        let isSpokenMenuOpen = openDropdownID == "spokenVoice"
        let availableSpokenVoices: [(value: String, label: String)] =
            [("default", t("系统默认", "System default"))]
            + LocalNeuralVoice.catalog
                .filter { downloadedNeuralVoices.contains($0.id) }
                .map { ($0.id, $0.name(isEnglish: isEnglish).components(separatedBy: " · ").first ?? $0.name(isEnglish: isEnglish)) }

        return VStack(alignment: .leading, spacing: 32) {
            // 1. Voice Input (Microphone + Language + Recognition Mode merged cleanly)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音输入", "Voice Input"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("麦克风", "Microphone"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "voiceDevice",
                                openID: $openDropdownID,
                                options: deviceOptions,
                                selection: $voiceInputDeviceID,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 236,
                                buttonWidth: 204
                            )
                        }
                        .zIndex(openDropdownID == "voiceDevice" ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("识别方式", "Recognition"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "voiceActiveModel",
                                openID: $openDropdownID,
                                options: localModelOptions,
                                selection: modelSelectionBinding,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 236,
                                buttonWidth: 204
                            )
                        }
                        .zIndex(openDropdownID == "voiceActiveModel" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("实时语音交互", "Realtime voice interaction"),
                            detail: t("持续监听语音输入，无需使用快捷键，支持实时响应与中断", "Continuously listen for voice input without shortcuts; supports real-time interruption"),
                            primary: primaryText, secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $realtimeVoiceEnabled, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex(isInputMenuOpen ? 50 : 0)

            // 2. Local Models
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("本机语音模型", "Local Models"))
                if !speechModelError.isEmpty {
                    Text(speechModelError)
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.red.opacity(0.85))
                        .padding(.bottom, 8)
                }
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ForEach(Array(LocalSpeechModel.catalog.enumerated()), id: \.element.id) { index, model in
                            if index > 0 { panelDivider }
                            localSpeechModelRow(model)
                        }
                    }
                }
            }

            // 3. Spoken Replies (simplified: no Voice Engine row, Voice dropdown + 5-stop Rate slider + downloadable voice models list with per-model sample)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音朗读回复", "Spoken Replies"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("朗读回复", "Speak replies"),
                            detail: t("默认开启；执行每一步和完成时将进行语音播报", "On by default; speaks step-by-step progress and replies"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $speakReplies, accent: accentColor, isDark: isDark)
                        }
                        panelDivider
                        SettingsRow(
                            title: t("语音音色", "Voice"),
                            detail: t("选择系统音色或已下载的语音库音色", "Choose a system voice or a downloaded library voice"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "spokenVoice",
                                openID: $openDropdownID,
                                options: availableSpokenVoices,
                                selection: $spokenVoiceName,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 200,
                                buttonWidth: 152
                            )
                        }
                        .zIndex(openDropdownID == "spokenVoice" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("语速", "Rate"),
                            detail: t("设置语音回复的朗读速度", "Set the playback speed for spoken replies"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 10) {
                                Text(t("慢速", "Slow"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(sectionHeaderText)
                                    .frame(width: 30, alignment: .trailing)
                                SpeedSlider(value: $spokenRate, accent: accentColor, isDark: isDark)
                                    .frame(width: 140, height: 22)
                                Text(t("快速", "Fast"))
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(sectionHeaderText)
                                    .frame(width: 30, alignment: .leading)
                            }
                        }
                    }
                }
            }
            .zIndex(isSpokenMenuOpen ? 50 : 0)

            // 4. Voice Library (unified flat divider rows)
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("语音库", "Voice Library"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ForEach(Array(LocalNeuralVoice.catalog.enumerated()), id: \.element.id) { index, voice in
                            if index > 0 { panelDivider }
                            localNeuralVoiceRow(voice)
                        }
                    }
                }
            }
        }
    }

    private var downloadedNeuralVoices: Set<String> {
        Set(downloadedNeuralVoicesCSV.split(separator: ",").map(String.init))
    }

    private var inUseBadge: some View {
        let activeGreen: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 48/255, green: 209/255, blue: 88/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 36/255, green: 138/255, blue: 61/255, alpha: 1))
        return HStack(alignment: .center, spacing: 5) {
            Image(systemName: "circle.fill")
                .font(.system(size: 5.5))
                .foregroundStyle(activeGreen)
                .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
            Text(t("正在使用", "In use"))
                .font(.system(size: 12))
                .foregroundStyle(activeGreen)
                .lineLimit(1)
                .offset(y: -1)
        }
        .frame(height: 26, alignment: .center)
        .fixedSize()
        .transition(.opacity)
    }

    private func localNeuralVoiceRow(_ voice: LocalNeuralVoice) -> some View {
        let isDownloaded = downloadedNeuralVoices.contains(voice.id)
        let isActive = spokenVoiceName == voice.id
        let isPlaying = playingSampleVoiceID == voice.id
        let progress = neuralDownloadProgress[voice.id]
        let parts = voice.name(isEnglish: isEnglish).components(separatedBy: " · ")
        let displayTitle = parts.first ?? voice.name(isEnglish: isEnglish)
        let displayStyle = parts.count > 1 ? parts[1] : ""

        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(displayTitle)
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(voice.sizeText)
                        .font(.system(size: 11))
                        .foregroundStyle(secondaryText)

                    Button {
                        if isPlaying {
                            VoicePreviewPlayer.shared.stop()
                            playingSampleVoiceID = nil
                        } else {
                            playingSampleVoiceID = voice.id
                            VoicePreviewPlayer.shared.preview(
                                engine: "neural",
                                voiceKey: voice.id,
                                rateValue: spokenRate,
                                sampleText: voice.sample(isEnglish: isEnglish),
                                isEnglish: isEnglish
                            ) { speaking in
                                if !speaking && playingSampleVoiceID == voice.id {
                                    playingSampleVoiceID = nil
                                }
                            }
                        }
                    } label: {
                        Image(systemName: isPlaying ? "speaker.wave.2.fill" : "speaker.wave.2")
                            .font(.system(size: 11.5))
                            .foregroundStyle(isPlaying ? accentColor : secondaryText)
                            .symbolEffect(.variableColor.iterative, isActive: isPlaying)
                            .frame(width: 22, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(isPlaying ? t("停止试听", "Stop sample") : t("试听样板", "Play sample"))
                }
                if !displayStyle.isEmpty {
                    Text(displayStyle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondaryText)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 10)

            HStack(spacing: 10) {
                if let progress {
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(accentColor)
                            .frame(width: 52)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryText)
                            .frame(width: 32, alignment: .trailing)
                    }
                    .frame(width: 96, height: 28)
                } else if isDownloaded {
                    if isActive {
                        inUseBadge
                    }

                    Button {
                        deleteNeuralVoice(voice.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                            Text(t("删除", "Delete"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        startDownloadNeuralVoice(voice.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5))
                            Text(t("下载", "Download"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(primaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(height: 64)
    }

    private func startDownloadNeuralVoice(_ id: String) {
        var current = downloadedNeuralVoices
        current.insert(id)
        downloadedNeuralVoicesCSV = current.sorted().joined(separator: ",")
        spokenVoiceName = id
    }

    private func deleteNeuralVoice(_ id: String) {
        var current = downloadedNeuralVoices
        current.remove(id)
        downloadedNeuralVoicesCSV = current.sorted().joined(separator: ",")
        if spokenVoiceName == id {
            spokenVoiceName = "default"
        }
    }

    private var downloadedSpeechModels: Set<String> {
        Set(downloadedSpeechModelsCSV.split(separator: ",").map(String.init))
    }

    private func localSpeechModelRow(_ model: LocalSpeechModel) -> some View {
        let isDownloaded = downloadedSpeechModels.contains(model.id)
        let isActive = voiceRecognitionSource == "local" && activeLocalSpeechModelID == model.id
        let progress = downloadingProgress[model.id]

        return HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(model.name)
                        .font(.system(size: 13))
                        .foregroundStyle(primaryText)
                        .lineLimit(1)
                    Text(model.sizeText)
                        .font(.system(size: 11))
                        .foregroundStyle(secondaryText)
                }
                Text(smallCopy(model.desc(isEnglish: isEnglish)))
                    .font(.system(size: 11.5))
                    .foregroundStyle(secondaryText)
                    .lineLimit(1)
            }
            Spacer(minLength: 10)

            HStack(spacing: 10) {
                if let progress {
                    HStack(spacing: 6) {
                        ProgressView(value: progress)
                            .progressViewStyle(.linear)
                            .tint(accentColor)
                            .frame(width: 52)
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 11))
                            .foregroundStyle(secondaryText)
                            .frame(width: 32, alignment: .trailing)
                    }
                    .frame(width: 96, height: 28)
                } else if isDownloaded {
                    if isActive {
                        inUseBadge
                    }

                    Button {
                        deleteLocalSpeechModel(model.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash")
                                .font(.system(size: 11))
                            Text(t("删除", "Delete"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(secondaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        startDownloadLocalSpeechModel(model.id)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.down.circle")
                                .font(.system(size: 11.5))
                            Text(t("下载", "Download"))
                                .font(.system(size: 12))
                                .lineLimit(1)
                        }
                        .foregroundStyle(primaryText)
                        .padding(.horizontal, 6)
                        .frame(height: 26)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(height: 64)
    }

    private func startDownloadLocalSpeechModel(_ id: String) {
        guard downloadingProgress[id] == nil else { return }
        speechModelError = ""
        downloadingProgress[id] = 0.02
        Task {
            do {
                try await LocalSpeechModelManager.download(id: id, onProgress: { progress in
                    Task { @MainActor in
                        self.downloadingProgress[id] = progress
                    }
                })
                await MainActor.run {
                    downloadingProgress.removeValue(forKey: id)
                    let installed = LocalSpeechModelManager.installedModelIDs()
                    downloadedSpeechModelsCSV = installed.sorted().joined(separator: ",")
                    withAnimation(.spring(response: 0.30, dampingFraction: 0.80)) {
                        voiceRecognitionSource = "local"
                        activeLocalSpeechModelID = id
                    }
                }
            } catch {
                await MainActor.run {
                    downloadingProgress.removeValue(forKey: id)
                    speechModelError = error.localizedDescription
                }
            }
        }
    }

    private func deleteLocalSpeechModel(_ id: String) {
        speechModelError = ""
        do {
            try LocalSpeechModelManager.delete(id: id)
        } catch {
            speechModelError = error.localizedDescription
        }
        let installed = LocalSpeechModelManager.installedModelIDs()
        downloadedSpeechModelsCSV = installed.sorted().joined(separator: ",")
        if activeLocalSpeechModelID == id {
            activeLocalSpeechModelID = installed.sorted().first ?? ""
            if activeLocalSpeechModelID.isEmpty { voiceRecognitionSource = "cloud" }
        }
    }

    private func refreshAudioInputDevices() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone],
            mediaType: .audio,
            position: .unspecified
        )
        audioInputDevices = discovery.devices.map { ($0.uniqueID, $0.localizedName) }
        if voiceInputDeviceID != "default", !audioInputDevices.contains(where: { $0.value == voiceInputDeviceID }) {
            voiceInputDeviceID = "default"
        }
    }

    private var modelPage: some View {
        let preset = ModelProviderPreset.find(modelProvider)
        let isCustomProvider = modelProvider == "custom"
        let providerOptions: [(value: String, label: String)] = ModelProviderPreset.catalog.map {
            ($0.id, $0.name(isEnglish: isEnglish))
        }
        let providerBinding = Binding<String>(
            get: { modelProvider },
            set: { newID in
                guard newID != modelProvider else { return }
                let oldID = modelProvider
                let defaults = UserDefaults.standard
                // Persist current provider's settings before switching
                defaults.set(agent.endpoint, forKey: "providerEndpoint_\(oldID)")
                defaults.set(agent.model, forKey: "providerModel_\(oldID)")
                Keychain.write(agent.apiKey, account: oldID)

                withAnimation(.easeInOut(duration: 0.16)) {
                    modelProvider = newID
                    connectionTestStatus = .idle
                    modelFetchStatus = .idle
                    let next = ModelProviderPreset.find(newID)
                    let savedEndpoint = defaults.string(forKey: "providerEndpoint_\(newID)")
                    let savedModel = defaults.string(forKey: "providerModel_\(newID)")
                    agent.endpoint = savedEndpoint ?? next.defaultEndpoint
                    agent.model = savedModel ?? (next.models.first ?? "")
                    agent.apiKey = Keychain.read(account: newID) ?? ""
                }
            }
        )
        let availableCloudModels: [String] = {
            if let fetched = fetchedModelsByProvider[modelProvider], !fetched.isEmpty {
                return fetched
            }
            return preset.models
        }()
        let isPresetModel = availableCloudModels.contains(agent.model)
        let modelDropdownOptions: [(value: String, label: String)] =
            availableCloudModels.map { modelID in
                let label = modelProvider == "openrouter"
                    ? String(modelID.split(separator: "/").last ?? Substring(modelID))
                    : modelID
                return (modelID, label)
            } + [("__custom__", t("自定义", "Custom"))]
        let modelDropdownBinding = Binding<String>(
            get: { isPresetModel ? agent.model : "__custom__" },
            set: { newValue in
                connectionTestStatus = .idle
                if newValue == "__custom__" {
                    if isPresetModel { agent.model = "" }
                } else {
                    agent.model = newValue
                }
            }
        )
        let isProviderMenuOpen = openDropdownID == "modelProvider"
        let isModelMenuOpen = openDropdownID == "activeModel"
        let activeGreen: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 48/255, green: 209/255, blue: 88/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 36/255, green: 138/255, blue: 61/255, alpha: 1))
        let errorRed: Color = isDark
            ? Color(nsColor: NSColor(srgbRed: 255/255, green: 69/255, blue: 58/255, alpha: 1))
            : Color(nsColor: NSColor(srgbRed: 215/255, green: 0/255, blue: 21/255, alpha: 1))

        return VStack(alignment: .leading, spacing: 32) {
            // 1. Provider & Connection
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("服务商与连接", "Provider & Connection"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("服务商", "Provider"),
                            detail: t("选择云端服务商或兼容 OpenAI 的自定义接口", "Choose a cloud provider or a custom OpenAI-compatible endpoint"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "modelProvider",
                                openID: $openDropdownID,
                                options: providerOptions,
                                selection: providerBinding,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 224,
                                buttonWidth: 224
                            )
                        }
                        .zIndex(isProviderMenuOpen ? 100 : 0)

                        if isCustomProvider {
                            panelDivider

                            SettingsRow(
                                title: t("接口地址", "Endpoint URL"),
                                detail: t("输入兼容 API 的基础 URL", "Enter the base URL for the compatible API"),
                                primary: primaryText,
                                secondary: secondaryText
                            ) {
                                TextField("https://api.openai.com/v1", text: $agent.endpoint)
                                    .textFieldStyle(.plain)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(primaryText)
                                    .padding(.horizontal, 10)
                                    .frame(width: 224, height: 28)
                                    .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                    .onChange(of: agent.endpoint) { _, _ in
                                        connectionTestStatus = .idle
                                        modelFetchStatus = .idle
                                        fetchedModelsByProvider[modelProvider] = nil
                                    }
                            }
                        }

                        panelDivider

                        SettingsRow(
                            title: "API Key",
                            detail: t("API Key 加密保存在本机 macOS 钥匙串中", "API keys are stored in the local macOS Keychain"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(spacing: 6) {
                                Group {
                                    if showAPIKey {
                                        TextField(t("粘贴 API Key", "Paste API Key"), text: $agent.apiKey)
                                    } else {
                                        SecureField(t("粘贴 API Key", "Paste API Key"), text: $agent.apiKey)
                                    }
                                }
                                .textFieldStyle(.plain)
                                .font(.system(size: 12.5))
                                .foregroundStyle(primaryText)
                                .onChange(of: agent.apiKey) { _, _ in
                                    connectionTestStatus = .idle
                                    modelFetchStatus = .idle
                                }

                                Button {
                                    showAPIKey.toggle()
                                } label: {
                                    Image(systemName: showAPIKey ? "eye.slash" : "eye")
                                        .font(.system(size: 11))
                                        .foregroundStyle(secondaryText)
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .help(showAPIKey ? t("隐藏密钥", "Hide key") : t("显示密钥", "Show key"))
                            }
                            .padding(.horizontal, 10)
                            .frame(width: 224, height: 28)
                            .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                        }

                        panelDivider

                        SettingsRow(
                            title: t("连通性测试", "Connection test"),
                            detail: t("测试当前服务配置是否可连接", "Test connectivity with the current service settings"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(alignment: .center, spacing: 10) {
                                switch connectionTestStatus {
                                case .idle:
                                    EmptyView()
                                case .testing:
                                    HStack(spacing: 5) {
                                        ProgressView()
                                            .controlSize(.small)
                                            .scaleEffect(0.75)
                                        Text(t("测试中", "Testing"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(secondaryText)
                                            .offset(y: -0.5)
                                    }
                                    .frame(height: 26)
                                case .success(let ms):
                                    HStack(alignment: .center, spacing: 5) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5.5))
                                            .foregroundStyle(activeGreen)
                                            .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
                                        Text(t("已连通 · \(ms) ms", "Connected · \(ms) ms"))
                                            .font(.system(size: 12))
                                            .foregroundStyle(activeGreen)
                                            .lineLimit(1)
                                            .offset(y: -1)
                                    }
                                    .frame(height: 26)
                                case .failure(let msg):
                                    HStack(alignment: .center, spacing: 5) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5.5))
                                            .foregroundStyle(errorRed)
                                        Text(msg)
                                            .font(.system(size: 12))
                                            .foregroundStyle(errorRed)
                                            .lineLimit(1)
                                            .offset(y: -1)
                                    }
                                    .frame(height: 26)
                                }

                                Button {
                                    testModelConnection()
                                } label: {
                                    Text(t("测试连接", "Test"))
                                        .font(.system(size: 12))
                                        .foregroundStyle(primaryText)
                                        .padding(.horizontal, 4)
                                        .frame(height: 26)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(connectionTestStatus == .testing)
                                .opacity(connectionTestStatus == .testing ? 0.55 : 1.0)
                            }
                            .fixedSize()
                            .layoutPriority(1)
                        }
                    }
                }
            }
            .zIndex(isProviderMenuOpen ? 50 : 0)

            // 2. Model Configuration
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("模型配置", "Model"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("当前模型", "Active model"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            HStack(alignment: .center, spacing: 6) {
                                switch modelFetchStatus {
                                case .idle, .fetching:
                                    EmptyView()
                                case .success(let count):
                                    HStack(spacing: 4) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5))
                                            .foregroundStyle(activeGreen)
                                            .shadow(color: activeGreen.opacity(isDark ? 0.6 : 0.35), radius: 3)
                                        Text(t("\(count) 个", "\(count)"))
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(activeGreen)
                                            .lineLimit(1)
                                    }
                                    .padding(.trailing, 4)
                                    .frame(height: 28)
                                case .failure(let msg):
                                    HStack(spacing: 4) {
                                        Image(systemName: "circle.fill")
                                            .font(.system(size: 5))
                                            .foregroundStyle(errorRed)
                                        Text(msg)
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(errorRed)
                                            .lineLimit(1)
                                    }
                                    .padding(.trailing, 4)
                                    .frame(height: 28)
                                }

                                if availableCloudModels.isEmpty {
                                    TextField("gpt-4.1-mini", text: $agent.model)
                                        .textFieldStyle(.plain)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(primaryText)
                                        .padding(.horizontal, 10)
                                        .frame(width: 176, height: 28)
                                        .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                } else {
                                    if !isPresetModel {
                                        TextField(t("输入模型 ID", "Model ID"), text: $agent.model)
                                            .textFieldStyle(.plain)
                                            .font(.system(size: 12.5))
                                            .foregroundStyle(primaryText)
                                            .padding(.horizontal, 10)
                                            .frame(width: 132, height: 28)
                                            .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
                                    }
                                    CapsuleDropdown(
                                        id: "activeModel",
                                        openID: $openDropdownID,
                                        options: modelDropdownOptions,
                                        selection: modelDropdownBinding,
                                        isDark: isDark,
                                        primaryText: primaryText,
                                        secondaryText: secondaryText,
                                        menuWidth: 268,
                                        buttonWidth: isPresetModel ? 176 : 88
                                    )
                                }

                                ModelFetchButton(
                                    title: t("获取模型列表", "Fetch Models"),
                                    isFetching: modelFetchStatus == .fetching,
                                    isDark: isDark,
                                    primaryText: primaryText,
                                    secondaryText: secondaryText,
                                    action: { refreshProviderModels() }
                                )
                                .help(t("从当前服务商拉取可用模型列表", "Fetch available models from provider"))
                            }
                        }
                        .zIndex(isModelMenuOpen ? 100 : 0)

                        panelDivider

                        SettingsRow(
                            title: t("截图清晰度", "Screenshot detail"),
                            detail: t("更高的图像细节有助于识别界面内容，但会增加 Token 用量", "Higher image detail can improve interface recognition and increase token usage"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentSegmentedControl(
                                options: [
                                    ("自动", t("自动", "Auto")),
                                    ("标准", t("标准", "Low")),
                                    ("高清", t("高清", "High"))
                                ],
                                selection: $visionDetail,
                                accent: accentColor,
                                isDark: isDark,
                                itemWidth: 58
                            )
                        }
                    }
                }
            }
            .zIndex(isModelMenuOpen ? 50 : 0)
        }
    }

    private func refreshProviderModels() {
        let preset = ModelProviderPreset.find(modelProvider)
        let key = agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.requiresKey && key.isEmpty {
            modelFetchStatus = .failure(t("缺少密钥", "Key required"))
            return
        }

        modelFetchStatus = .fetching
        let providerID = modelProvider
        let eng = isEnglish
        let config = ProviderConfig(
            providerID: providerID,
            endpoint: agent.endpoint,
            model: agent.model,
            apiKey: key,
            visionDetail: visionDetail,
            privateMode: false
        )

        Task {
            do {
                let provider = ProviderRegistry.resolve(for: providerID)
                let models = try await provider.fetchModels(config: config)
                    .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                await MainActor.run {
                    fetchedModelsByProvider[providerID] = models
                    guard modelProvider == providerID else { return }
                    if (agent.model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !models.contains(agent.model)),
                       let first = models.first {
                        agent.model = first
                    }
                    modelFetchStatus = .success(models.count)
                }
            } catch let err as ProviderError {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    modelFetchStatus = .failure(err.shortBadgeText(isEnglish: eng))
                }
            } catch {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    modelFetchStatus = .failure(eng ? "Failed" : "拉取失败")
                }
            }
        }
    }

    private func testModelConnection() {
        let preset = ModelProviderPreset.find(modelProvider)
        let key = agent.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if preset.requiresKey && key.isEmpty {
            connectionTestStatus = .failure(t("缺少密钥", "Key required"))
            return
        }

        connectionTestStatus = .testing
        let providerID = modelProvider
        let eng = isEnglish
        let config = ProviderConfig(
            providerID: providerID,
            endpoint: agent.endpoint,
            model: agent.model,
            apiKey: key,
            visionDetail: visionDetail,
            privateMode: false
        )

        Task {
            do {
                let provider = ProviderRegistry.resolve(for: providerID)
                let result = try await provider.testConnection(config: config)
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .success(result.latencyMs)
                }
            } catch let err as ProviderError {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .failure(err.shortBadgeText(isEnglish: eng))
                }
            } catch {
                await MainActor.run {
                    guard modelProvider == providerID else { return }
                    connectionTestStatus = .failure(eng ? "Failed" : "连接失败")
                }
            }
        }
    }

    private var safetyPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("操作安全", "Action Safety"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("高风险操作确认", "Confirm high-risk actions"),
                            detail: t("高风险操作需确认；普通操作直接执行", "Confirm high-risk actions; run ordinary actions immediately"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $confirmHighRiskActions, accent: accentColor, isDark: isDark)
                        }
                        panelDivider
                        SettingsRow(
                            title: t("确认等待时间", "Confirmation timeout"),
                            detail: t("仅适用于高风险操作；确认后立即执行，超时自动取消", "Applies only to high-risk actions; confirmation runs immediately, timeout cancels"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "confirmationTimeout",
                                openID: $openDropdownID,
                                options: (1...10).map { (String($0), "\($0) \(t("秒", "seconds"))") },
                                selection: Binding(
                                    get: { String(highRiskCountdownSeconds) },
                                    set: { highRiskCountdownSeconds = Int($0) ?? 3 }
                                ),
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 140,
                                buttonWidth: 120,
                                visibleItemCount: 5
                            )
                        }
                        .zIndex(openDropdownID == "confirmationTimeout" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("移动指针时暂停", "Pause when pointer moves"),
                            detail: t("检测到鼠标移动时立即暂停助手并交还控制权", "Pause the assistant and yield control when mouse movement is detected"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $pauseWhenPointerMoves, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
        }
    }

    private var shortcutsPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("助手快捷键", "Assistant Shortcuts"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        ShortcutSettingRow(
                            title: t("显示或隐藏悬浮窗", "Show or hide assistant"),
                            detail: t("在任意应用中显示或隐藏助手输入窗口", "Show or hide the assistant input window from any app"),
                            value: $assistantToggleShortcut,
                            otherValues: [assistantVoiceShortcut, assistantMicShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                        panelDivider
                        ShortcutSettingRow(
                            title: t("按住说话", "Push to Talk"),
                            detail: t("按住快捷键下达语音指令，松开后结束本次输入", "Hold the shortcut to give a voice command, release to finish input"),
                            value: $assistantVoiceShortcut,
                            otherValues: [assistantToggleShortcut, assistantMicShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                        panelDivider
                        ShortcutSettingRow(
                            title: t("语音输入开关", "Toggle voice input"),
                            detail: t("开启后持续接收语音输入，再次按下结束输入", "Enable ongoing voice input, press again to finish"),
                            value: $assistantMicShortcut,
                            otherValues: [assistantToggleShortcut, assistantVoiceShortcut],
                            isEnglish: isEnglish, isDark: isDark, primary: primaryText, secondary: secondaryText
                        )
                    }
                }
            }
            if !AssistantShortcuts.shared.registrationError.isEmpty {
                Text(AssistantShortcuts.shared.registrationError)
                    .font(.system(size: 11.5)).foregroundStyle(.red)
            }
        }
        .onChange(of: assistantToggleShortcut) { _, _ in AssistantShortcuts.shared.register() }
        .onChange(of: assistantVoiceShortcut) { _, _ in AssistantShortcuts.shared.register() }
        .onChange(of: assistantMicShortcut) { _, _ in AssistantShortcuts.shared.register() }
    }

    private var privacyPage: some View {
        VStack(alignment: .leading, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("系统权限", "System Permissions"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        PermissionRow(
                            title: t("屏幕录制", "Screen Recording"),
                            detail: t("读取屏幕内容，为界面理解和操作定位提供依据", "Read screen content for interface understanding and action targeting"),
                            granted: hasScreenRecordingPermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            _ = CGRequestScreenCaptureAccess()
                            openPrivacy("Privacy_ScreenCapture")
                            refreshPermissionStates()
                        }
                        panelDivider
                        PermissionRow(
                            title: t("辅助功能", "Accessibility"),
                            detail: t("读取应用界面控件，并执行点击和文本输入", "Read interface controls and perform clicks and text entry"),
                            granted: hasAccessibilityPermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                            _ = AXIsProcessTrustedWithOptions(options)
                            openPrivacy("Privacy_Accessibility")
                            refreshPermissionStates()
                        }
                        panelDivider
                        PermissionRow(
                            title: t("麦克风", "Microphone"),
                            detail: t("采集语音输入，用于接收语音指令", "Capture voice input to receive spoken commands"),
                            granted: hasMicrophonePermission,
                            action: t("打开设置", "Open Settings"),
                            isEnglish: isEnglish,
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                                AVCaptureDevice.requestAccess(for: .audio) { _ in
                                    DispatchQueue.main.async { refreshPermissionStates() }
                                }
                            } else {
                                openPrivacy("Privacy_Microphone")
                            }
                            refreshPermissionStates()
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                sectionLabel(t("截图与隐私", "Capture Privacy"))
                SettingsPanel(surface: panelBackground, border: panelBorder) {
                    VStack(spacing: 0) {
                        SettingsRow(
                            title: t("共享范围", "Sharing scope"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "sharedCaptureSource",
                                openID: $openDropdownID,
                                options: [("screen", t("整个屏幕", "Entire screen")), ("app", t("单个 App", "One app"))],
                                selection: $sharedCaptureSource,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 180,
                                buttonWidth: 140
                            )
                        }
                        .zIndex(openDropdownID == "sharedCaptureSource" ? 100 : 0)
                        panelDivider
                        SettingsRow(
                            title: t("App", "App"),
                            detail: "",
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            CapsuleDropdown(
                                id: "sharedCaptureApp",
                                openID: $openDropdownID,
                                options: (sharedCaptureApp.isEmpty || agent.targetApps.contains(where: { $0.id == sharedCaptureApp })
                                    ? [] : [(sharedCaptureApp, t("所选 App 未运行", "Selected app is not running"))])
                                    + agent.targetApps.map { ($0.id, $0.name) },
                                selection: $sharedCaptureApp,
                                isDark: isDark,
                                primaryText: primaryText,
                                secondaryText: secondaryText,
                                menuWidth: 220,
                                buttonWidth: 180,
                                visibleItemCount: 5
                            )
                        }
                        .zIndex(openDropdownID == "sharedCaptureApp" ? 100 : 0)
                        panelDivider
                        sharingNote(t(
                            "生成操作方案时，任务指令、所选范围内的屏幕图像及目标应用的界面信息会发送至已配置的模型服务",
                            "When generating an action plan, task instructions, screen images within the selected scope and target-app interface information are sent to the configured model service"
                        ))
                        panelDivider
                        sharingNote(t(
                            "选择整个屏幕将采集屏幕内容，选择单个 App 仅采集该 App 的窗口内容",
                            "Selecting the entire screen captures screen content, selecting one app captures only that app’s windows"
                        ))
                        panelDivider
                        SettingsRow(
                            title: t("屏蔽敏感信息", "Mask sensitive info"),
                            detail: t("发送截图前自动遮挡密码输入框等敏感区域", "Mask password fields and sensitive areas before sending screenshots"),
                            primary: primaryText,
                            secondary: secondaryText
                        ) {
                            AccentToggle(isOn: $maskSensitiveInfo, accent: accentColor, isDark: isDark)
                        }
                    }
                }
            }
            .zIndex(["sharedCaptureSource", "sharedCaptureApp"].contains(openDropdownID ?? "") ? 100 : 0)
            .onAppear {
                agent.refreshApps()
                refreshPermissionStates()
                if sharedCaptureSource != "screen" && sharedCaptureSource != "app" {
                    sharedCaptureApp = sharedCaptureSource
                    sharedCaptureSource = "app"
                }
                if sharedCaptureApp.isEmpty { sharedCaptureApp = agent.targetBundleID }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                refreshPermissionStates()
            }
            .onChange(of: openDropdownID) { _, value in
                if value == "sharedCaptureSource" || value == "sharedCaptureApp" { agent.refreshApps() }
            }

        }
    }

    private func sharingNote(_ text: String) -> some View {
        Text(smallCopy(text))
            .font(.system(size: 11.5))
            .foregroundStyle(secondaryText)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 10)
    }

    private var aboutPage: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                if let icon = NSImage(contentsOf: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/skydive-lite-about-icon.png")) {
                    Image(nsImage: icon)
                        .interpolation(.high)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 38, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else {
                    Image(systemName: "macwindow")
                        .font(.system(size: 27))
                        .foregroundStyle(accentColor)
                        .frame(width: 38, height: 38)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text("Skydive Lite")
                        .font(.system(size: 14, weight: textWeight))
                        .foregroundStyle(primaryText)
                    Text(t("版本 1.0.0，原生 macOS 桌面助手", "Version 1.0.0, native macOS desktop assistant"))
                        .font(.system(size: 12))
                        .foregroundStyle(secondaryText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.035))
            )
        }
    }

    private func headerSubtitle(_ section: SettingsSection) -> String {
        switch section {
        case .general: t("设置应用语言及其他偏好", "Set app language and other preferences")
        case .voice: t("设置语音输入、识别语言和相关系统权限", "Configure voice input, recognition language, and required system permissions")
        case .model: t("配置用于屏幕理解和操作规划的模型服务", "Configure the model service for screen understanding and action planning")
        case .safety: t("配置桌面操作保护和风险确认策略", "Configure desktop action safeguards and risk confirmations")
        case .shortcuts: t("查看 Skydive Lite 的键盘快捷键", "View keyboard shortcuts for Skydive Lite")
        case .privacy: t("管理屏幕内容保护和本地凭据存储", "Manage screen-content privacy and local credential storage")
        case .about: ""
        }
    }

    private func footnote(_ text: String) -> some View {
        Label(smallCopy(text), systemImage: "info.circle").font(.caption).foregroundStyle(secondaryText)
    }

    private func refreshPermissionStates() {
        hasScreenRecordingPermission = CGPreflightScreenCaptureAccess()
        hasAccessibilityPermission = AXIsProcessTrusted()
        hasMicrophonePermission = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    private func openPrivacy(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}

struct SpeedSlider: View {
    @Binding var value: Double
    var accent: Color
    var isDark: Bool

    private let stops: [Double] = [0.0, 0.25, 0.5, 0.75, 1.0]
    @State private var isDragging = false
    @State private var dragValue: Double? = nil

    var body: some View {
        GeometryReader { geo in
            let trackHeight: CGFloat = 16
            let thumbSize: CGFloat = isDragging ? 19.5 : 18
            let dotSize: CGFloat = 3.5
            let centerY = geo.size.height / 2
            let inset: CGFloat = 9
            let usableWidth = max(1, geo.size.width - 18)
            let displayValue = min(max(dragValue ?? value, 0), 1)
            let thumbCenterX = inset + displayValue * usableWidth

            ZStack {
                // Chunky outer capsule track (restored thick pill style)
                Capsule()
                    .fill(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10))
                    .overlay(
                        Capsule()
                            .stroke(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06), lineWidth: 0.8)
                    )
                    .frame(width: geo.size.width, height: trackHeight)
                    .position(x: geo.size.width / 2, y: centerY)

                if displayValue > 0.002 {
                    let activeWidth = min(geo.size.width, thumbCenterX + trackHeight / 2)
                    Capsule()
                        .fill(accent)
                        .frame(width: activeWidth, height: trackHeight)
                        .position(x: activeWidth / 2, y: centerY)
                }

                // 5 crisp stop dots embedded in the chunky track
                ForEach(stops, id: \.self) { stop in
                    let dotX = inset + stop * usableWidth
                    let isCovered = displayValue >= stop
                    Circle()
                        .fill(
                            isCovered
                                ? Color.white.opacity(0.50)
                                : (isDark ? Color.white.opacity(0.28) : Color.black.opacity(0.22))
                        )
                        .frame(width: dotSize, height: dotSize)
                        .position(x: dotX, y: centerY)
                }

                Circle()
                    .fill(Color.white)
                    .frame(width: thumbSize, height: thumbSize)
                    .shadow(color: .black.opacity(isDark ? 0.34 : 0.20), radius: isDragging ? 3.5 : 2, y: 0.5)
                    .position(x: thumbCenterX, y: centerY)
            }
            .animation(.spring(duration: 0.28, bounce: 0.16), value: value)
            .animation(.interactiveSpring(response: 0.20, dampingFraction: 0.82), value: isDragging)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        if !isDragging { isDragging = true }
                        let raw = min(max((drag.location.x - inset) / usableWidth, 0), 1)
                        dragValue = raw
                    }
                    .onEnded { drag in
                        let raw = min(max((drag.location.x - inset) / usableWidth, 0), 1)
                        let nearest = stops.min(by: { abs($0 - raw) < abs($1 - raw) }) ?? raw
                        isDragging = false
                        withAnimation(.spring(duration: 0.30, bounce: 0.16)) {
                            dragValue = nil
                            value = nearest
                        }
                    }
            )
        }
    }
}

struct AccentToggle: View {
    @Binding var isOn: Bool
    var accent: Color
    var isDark: Bool

    @State private var isPressed = false

    var body: some View {
        let trackWidth: CGFloat = 36
        let trackHeight: CGFloat = 20
        let knobHeight: CGFloat = 16
        let knobWidth: CGFloat = isPressed ? 20 : 16
        let maxOffset = (trackWidth - knobWidth) / 2 - 2
        let knobOffset: CGFloat = isOn ? maxOffset : -maxOffset

        ZStack {
            Capsule()
                .fill(isOn ? accent : (isDark ? Color(white: 0.25) : Color.black.opacity(0.16)))
                .frame(width: trackWidth, height: trackHeight)
                .animation(.easeInOut(duration: 0.22), value: isOn)

            Capsule()
                .fill(Color.white)
                .frame(width: knobWidth, height: knobHeight)
                .shadow(color: .black.opacity(isDark ? 0.28 : 0.18), radius: 1.5, y: 0.5)
                .offset(x: knobOffset)
                .animation(.spring(duration: 0.30, bounce: 0.18), value: isOn)
                .animation(.spring(duration: 0.18, bounce: 0.0), value: isPressed)
        }
        .frame(width: trackWidth, height: trackHeight)
        .contentShape(Capsule())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    if !isPressed { isPressed = true }
                }
                .onEnded { value in
                    isPressed = false
                    let hitBounds = CGRect(x: -10, y: -10, width: trackWidth + 20, height: trackHeight + 20)
                    if hitBounds.contains(value.location) {
                        isOn.toggle()
                    }
                }
        )
        .accessibilityAddTraits(.isButton)
    }
}

struct AccentSegmentedControl: View {
    var options: [(value: String, label: String)]
    @Binding var selection: String
    var accent: Color
    var isDark: Bool
    var itemWidth: CGFloat = 64
    @Namespace private var segNS

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isSelected = selection == option.value
                Button {
                    withAnimation(.spring(duration: 0.28, bounce: 0.14)) {
                        selection = option.value
                    }
                } label: {
                    Text(option.label)
                        .font(.system(size: 12))
                        .foregroundStyle(
                            isSelected
                                ? Color.white
                                : (isDark ? Color.white.opacity(0.82) : Color.black.opacity(0.72))
                        )
                        .frame(width: itemWidth, height: 26)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(accent)
                                    .matchedGeometryEffect(id: "accentSegPill", in: segNS)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .background(
            isDark ? Color(red: 0.205, green: 0.205, blue: 0.220) : Color.black.opacity(0.07),
            in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        )
    }
}

struct AccentColorPickerControl: View {
    var id: String
    @Binding var openID: String?
    @Binding var customHex: String
    var defaultColor: Color
    var defaultHex: String
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var pillSurface: Color
    var pillBorder: Color

    @State private var hexInput: String = ""
    @State private var hue: Double = 0.58
    @State private var saturation: Double = 0.96
    @State private var brightness: Double = 1.0

    private var isOpen: Bool { openID == id }
    private var activeColor: Color {
        customHex.isEmpty ? defaultColor : Color(hex: customHex, fallback: defaultColor)
    }

    var body: some View {
        let menuFill: Color = isDark ? Color(nsColor: NSColor(srgbRed: 34/255, green: 34/255, blue: 36/255, alpha: 0.98)) : Color.white
        let menuStroke: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)

        HStack(spacing: 7) {
            Button {
                syncHSB(from: activeColor)
                withAnimation(.easeOut(duration: 0.14)) {
                    openID = isOpen ? nil : id
                }
            } label: {
                Circle()
                    .fill(activeColor)
                    .frame(width: 14, height: 14)
                    .overlay(Circle().stroke(Color.white.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)
            .help("打开调色盘")

            TextField(defaultHex, text: $hexInput)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(primaryText)
                .frame(width: 62)
                .onChange(of: hexInput) { _, newValue in
                    let cleaned = newValue.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
                    if cleaned.count == 6, UInt64(cleaned, radix: 16) != nil {
                        let formatted = "#\(cleaned)"
                        if customHex.uppercased() != formatted {
                            customHex = formatted
                            syncHSB(from: Color(hex: formatted, fallback: defaultColor))
                        }
                    }
                }
                .onSubmit {
                    normalizeInput()
                }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(pillSurface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillBorder, lineWidth: 1))
        .overlay(alignment: .bottomTrailing) {
            if isOpen {
                VStack(spacing: 10) {
                    // 2D Saturation x Brightness picker
                    GeometryReader { geo in
                        ZStack {
                            Color(hue: hue, saturation: 1, brightness: 1)
                            LinearGradient(colors: [.white, .clear], startPoint: .leading, endPoint: .trailing)
                            LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)

                            Circle()
                                .fill(Color(hue: hue, saturation: saturation, brightness: brightness))
                                .frame(width: 14, height: 14)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .shadow(color: .black.opacity(0.4), radius: 2, y: 1)
                                .position(
                                    x: min(max(saturation, 0), 1) * geo.size.width,
                                    y: (1 - min(max(brightness, 0), 1)) * geo.size.height
                                )
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .stroke(Color.white.opacity(0.10), lineWidth: 0.8)
                        )
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { drag in
                                    saturation = min(max(drag.location.x / max(1, geo.size.width), 0), 1)
                                    brightness = 1 - min(max(drag.location.y / max(1, geo.size.height), 0), 1)
                                    applyHSB()
                                }
                        )
                    }
                    .frame(width: 196, height: 122)

                    // Hue rainbow slider
                    GeometryReader { geo in
                        let thumbSize: CGFloat = 14
                        let usable = max(1, geo.size.width - thumbSize)
                        ZStack {
                            LinearGradient(
                                colors: [
                                    Color(hue: 0.0, saturation: 1, brightness: 1),
                                    Color(hue: 0.17, saturation: 1, brightness: 1),
                                    Color(hue: 0.33, saturation: 1, brightness: 1),
                                    Color(hue: 0.50, saturation: 1, brightness: 1),
                                    Color(hue: 0.67, saturation: 1, brightness: 1),
                                    Color(hue: 0.83, saturation: 1, brightness: 1),
                                    Color(hue: 1.0, saturation: 1, brightness: 1)
                                ],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(height: 10)
                            .clipShape(Capsule())

                            Circle()
                                .fill(Color(hue: hue, saturation: 1, brightness: 1))
                                .frame(width: thumbSize, height: thumbSize)
                                .overlay(Circle().stroke(Color.white, lineWidth: 2))
                                .shadow(color: .black.opacity(0.35), radius: 2, y: 0.5)
                                .position(x: thumbSize / 2 + hue * usable, y: geo.size.height / 2)
                        }
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { drag in
                                    hue = min(max((drag.location.x - thumbSize / 2) / usable, 0), 1)
                                    applyHSB()
                                }
                        )
                    }
                    .frame(width: 196, height: 16)
                }
                .padding(11)
                .background(menuFill, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(menuStroke, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.50 : 0.16), radius: 16, y: 6)
                .offset(y: -34)
                .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .bottomTrailing)))
                .onTapGesture {}
            }
        }
        .onAppear {
            hexInput = customHex.isEmpty ? defaultHex : customHex.uppercased()
            syncHSB(from: activeColor)
        }
        .onChange(of: defaultHex) { _, newDefault in
            if customHex.isEmpty { hexInput = newDefault }
        }
    }

    private func applyHSB() {
        let ns = NSColor(hue: hue, saturation: saturation, brightness: brightness, alpha: 1.0).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        let hex = String(
            format: "#%02X%02X%02X",
            Int(round(ns.redComponent * 255)),
            Int(round(ns.greenComponent * 255)),
            Int(round(ns.blueComponent * 255))
        )
        customHex = hex
        hexInput = hex
    }

    private func syncHSB(from color: Color) {
        let ns = NSColor(color).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ns.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
        hue = Double(h)
        saturation = Double(s)
        brightness = Double(b)
    }

    private func normalizeInput() {
        let cleaned = hexInput.trimmingCharacters(in: CharacterSet.alphanumerics.inverted).uppercased()
        if cleaned.count == 6, UInt64(cleaned, radix: 16) != nil {
            let formatted = "#\(cleaned)"
            customHex = formatted
            hexInput = formatted
            syncHSB(from: Color(hex: formatted, fallback: defaultColor))
        } else {
            hexInput = customHex.isEmpty ? defaultHex : customHex.uppercased()
        }
    }
}

@MainActor
final class VoicePreviewPlayer: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = VoicePreviewPlayer()
    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var activeUtterance: AVSpeechUtterance?
    private var onStateChange: ((Bool) -> Void)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func stop() {
        activeUtterance = nil
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if let player = audioPlayer, player.isPlaying {
            player.stop()
        }
        audioPlayer = nil
        let cb = onStateChange
        onStateChange = nil
        cb?(false)
    }

    func preview(engine: String, voiceKey: String, rateValue: Double, sampleText: String, isEnglish: Bool, onStateChange: @escaping (Bool) -> Void) {
        stop()
        self.onStateChange = onStateChange

        // Play bundled high-quality neural voice sample MP3 if available
        let langSuffix = isEnglish ? "en" : "zh"
        let sampleName = "\(voiceKey)_\(langSuffix)"
        if let url = Bundle.main.url(forResource: sampleName, withExtension: "mp3", subdirectory: "VoiceSamples") {
            do {
                let player = try AVAudioPlayer(contentsOf: url)
                player.delegate = self
                player.enableRate = true
                player.rate = Float(0.80 + min(max(rateValue, 0), 1) * 0.45)
                self.audioPlayer = player
                onStateChange(true)
                player.play()
                return
            } catch {}
        }

        // Fallback to macOS built-in synthesizer
        let utterance = AVSpeechUtterance(string: sampleText)
        utterance.rate = Float(0.42 + min(max(rateValue, 0), 1) * 0.20)
        utterance.voice = AVSpeechSynthesisVoice(language: isEnglish ? "en-US" : "zh-CN")
        self.activeUtterance = utterance
        onStateChange(true)
        synthesizer.speak(utterance)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            guard self.audioPlayer === player else { return }
            self.audioPlayer = nil
            self.onStateChange?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.onStateChange?(false)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            guard self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            self.onStateChange?(false)
        }
    }
}

private struct DropdownScrollView<Content: View>: NSViewRepresentable {
    let content: Content
    let contentWidth: CGFloat
    let contentHeight: CGFloat
    let initialOffset: CGFloat

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        let host = NSHostingView(rootView: AnyView(content.frame(width: contentWidth, height: contentHeight, alignment: .top)))
        host.sizingOptions = []
        host.safeAreaRegions = []
        host.frame = NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight)
        scroll.documentView = host
        DispatchQueue.main.async {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: initialOffset))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if let host = scroll.documentView as? NSHostingView<AnyView> {
            host.rootView = AnyView(content.frame(width: contentWidth, height: contentHeight, alignment: .top))
            let newFrame = NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight)
            if host.frame.size != newFrame.size {
                host.frame = newFrame
            }
        }
    }


}

struct OverlayScrollViewConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { configure(view) }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { configure(nsView) }
    }
    private func configure(_ view: NSView) {
        var current: NSView? = view
        while let parent = current?.superview {
            if let scrollView = parent as? NSScrollView {
                scrollView.scrollerStyle = .overlay
                scrollView.drawsBackground = false
                scrollView.hasHorizontalScroller = false
                break
            }
            current = parent
        }
    }
}

struct SidebarVisualEffectView: NSViewRepresentable {
    var isDark: Bool
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .sidebar
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
    }
}

struct ColorModePreviewCard: View {
    var mode: String // "system", "light", "dark"
    var isSelected: Bool
    var accent: Color
    var isEnglish: Bool = false
    var action: () -> Void

    private let cardW: CGFloat = 68
    private let cardH: CGFloat = 46

    var body: some View {
        Button(action: action) {
            ZStack {
                if mode == "system" {
                    HStack(spacing: 0) {
                        miniWindow(isDarkCard: false)
                            .frame(width: cardW / 2, height: cardH, alignment: .leading)
                            .clipped()
                        miniWindow(isDarkCard: true)
                            .frame(width: cardW / 2, height: cardH, alignment: .leading)
                            .clipped()
                    }
                } else {
                    miniWindow(isDarkCard: mode == "dark")
                }
            }
            .frame(width: cardW, height: cardH)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(isSelected ? accent : Color.gray.opacity(0.30), lineWidth: isSelected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(mode == "system" ? (isEnglish ? "Follow system" : "跟随系统") : (mode == "light" ? (isEnglish ? "Light mode" : "浅色模式") : (isEnglish ? "Dark mode" : "深色模式")))
    }

    private func miniWindow(isDarkCard: Bool) -> some View {
        let outerBg = isDarkCard ? Color(red: 0.145, green: 0.145, blue: 0.155) : Color(red: 0.945, green: 0.945, blue: 0.955)
        let sidebarBg = isDarkCard ? Color(red: 0.22, green: 0.22, blue: 0.23) : Color(red: 0.975, green: 0.975, blue: 0.98)
        let contentBg = isDarkCard ? Color(red: 0.075, green: 0.075, blue: 0.082) : Color.white
        let border = isDarkCard ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
        let lineSoft = isDarkCard ? Color.white.opacity(0.28) : Color.black.opacity(0.14)
        let lineAccent = accent.opacity(isDarkCard ? 0.95 : 0.85)

        return ZStack {
            outerBg
            HStack(spacing: 0) {
                VStack {
                    Image(systemName: "sparkles")
                        .font(.system(size: 5.5))
                        .foregroundStyle(lineSoft)
                        .padding(.top, 4.5)
                    Spacer()
                }
                .frame(width: 11)
                .background(sidebarBg)

                Rectangle().fill(border).frame(width: 0.5)

                VStack(alignment: .leading, spacing: 2.2) {
                    HStack {
                        Spacer()
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 17, height: 2)
                    }
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 22, height: 1.8)
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 15, height: 1.8)
                    RoundedRectangle(cornerRadius: 1).fill(lineSoft).frame(width: 26, height: 1.8)
                    VStack(alignment: .trailing, spacing: 1.8) {
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 24, height: 1.8)
                        RoundedRectangle(cornerRadius: 1).fill(lineAccent).frame(width: 14, height: 1.8)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    Spacer(minLength: 1)
                    HStack {
                        Spacer()
                        Circle().fill(lineAccent).frame(width: 3.5, height: 3.5)
                    }
                    .padding(.horizontal, 2)
                    .frame(height: 6.5)
                    .overlay(Capsule().stroke(border, lineWidth: 0.7))
                }
                .padding(.horizontal, 4.5)
                .padding(.vertical, 3.5)
                .background(contentBg)
            }
            .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 5.5, style: .continuous).stroke(border, lineWidth: 0.6))
            .shadow(color: Color.black.opacity(isDarkCard ? 0.35 : 0.08), radius: 2, y: 1)
            .padding(6)
        }
        .frame(width: cardW, height: cardH)
    }
}

struct ModelFetchButton: View {
    var title: String
    var isFetching: Bool
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let baseFill: Color = isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
        let hoverFill: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
        let baseBorder: Color = isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
        let hoverBorder: Color = isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.16)

        Button(action: action) {
            HStack(spacing: 5) {
                if isFetching {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.62)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "arrow.down.to.line")
                        .font(.system(size: 10.5))
                        .foregroundStyle(isHovered ? primaryText : secondaryText)
                }
                Text(title)
                    .font(.system(size: 12))
                    .foregroundStyle(primaryText)
                    .lineLimit(1)
            }
            .frame(width: 112, height: 28)
            .background(
                (isHovered && !isFetching) ? hoverFill : baseFill,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke((isHovered && !isFetching) ? hoverBorder : baseBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isFetching)
        .opacity(isFetching ? 0.6 : 1.0)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                isHovered = hovering
            }
        }
    }
}

struct CapsuleDropdown: View {
    var id: String
    @Binding var openID: String?
    var options: [(value: String, label: String)]
    @Binding var selection: String
    var isDark: Bool
    var primaryText: Color
    var secondaryText: Color
    var menuWidth: CGFloat = 152
    var buttonWidth: CGFloat = 104
    var visibleItemCount = 8

    @State private var hoveredValue: String? = nil

    private var isOpen: Bool { openID == id }
    private var currentLabel: String {
        options.first(where: { $0.value == selection })?.label ?? selection
    }

    var body: some View {
        let pillFill: Color = isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.045)
        let pillStroke: Color = isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.10)
        let menuFill: Color = isDark ? Color(nsColor: NSColor(srgbRed: 36/255, green: 36/255, blue: 38/255, alpha: 0.98)) : Color.white
        let menuStroke: Color = isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.09)
        let itemHighlight: Color = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.06)
        let itemHighlightStroke: Color = isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05)

        let estimatedLabelWidth = options.map { option -> CGFloat in
            let chars = option.label.reduce(CGFloat(0)) { sum, ch in
                sum + (ch.isASCII ? 7.5 : 13.0)
            }
            return chars + 52
        }.max() ?? buttonWidth
        let resolvedMenuWidth = max(buttonWidth, min(menuWidth, ceil(estimatedLabelWidth)))

        Button {
            withAnimation(.easeOut(duration: 0.14)) {
                openID = isOpen ? nil : id
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentLabel)
                    .font(.system(size: 12.5))
                    .lineLimit(1)
                    .foregroundStyle(primaryText)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5))
                    .foregroundStyle(secondaryText)
            }
            .padding(.horizontal, 12)
            .frame(width: buttonWidth, height: 28)
            .background(pillFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(pillStroke, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .onChange(of: isOpen) { _, open in
            if !open { hoveredValue = nil }
        }
        .overlay(alignment: .topTrailing) {
            if isOpen {
                let menuList = VStack(alignment: .leading, spacing: 0) {
                    ForEach(options, id: \.value) { option in
                        let isSelected = selection == option.value
                        let isHovered = hoveredValue == option.value
                        Button {
                            withAnimation(.easeOut(duration: 0.12)) {
                                selection = option.value
                                hoveredValue = nil
                                openID = nil
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Text(option.label)
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(primaryText)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11))
                                        .foregroundStyle(primaryText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .background(
                                isHovered ? itemHighlight : .clear,
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isHovered ? itemHighlightStroke : .clear, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .id(option.value)
                        .onHover { hovering in
                            withAnimation(.easeOut(duration: 0.08)) {
                                hoveredValue = hovering ? option.value : (hoveredValue == option.value ? nil : hoveredValue)
                            }
                        }
                    }
                }

                Group {
                    if options.count > visibleItemCount {
                        let selectedIndex = options.firstIndex(where: { $0.value == selection }) ?? 0
                        let firstVisibleIndex = min(
                            max(0, selectedIndex - visibleItemCount / 2),
                            options.count - visibleItemCount
                        )
                        DropdownScrollView(
                            content: menuList,
                            contentWidth: resolvedMenuWidth - 8,
                            contentHeight: CGFloat(options.count) * 28,
                            initialOffset: CGFloat(firstVisibleIndex) * 28
                        )
                        .frame(height: CGFloat(visibleItemCount) * 28)
                    } else {
                        menuList
                    }
                }
                .padding(4)
                .frame(width: resolvedMenuWidth)
                .background(menuFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(menuStroke, lineWidth: 1)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.48 : 0.14), radius: 14, y: 6)
                .offset(y: 32)
                .transition(.opacity)
            }
        }
    }
}

struct KeyCapBadge: View {
    var keys: [String]
    var isDark: Bool

    var body: some View {
        HStack(spacing: 4) {
            ForEach(keys, id: \.self) { key in
                Text(key)
                    .font(.system(size: 11.5))
                    .foregroundStyle(isDark ? Color(white: 0.84) : Color(white: 0.24))
                    .padding(.horizontal, 7)
                    .frame(minWidth: 24, minHeight: 22)
                    .background(
                        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08), lineWidth: 1)
                    )
            }
        }
    }
}

struct SettingsPanel<Content: View>: View {
    var surface: Color = .clear
    var border: Color = .clear
    @ViewBuilder var content: Content
    var body: some View {
        content
    }
}

struct SettingsRow<Control: View>: View {
    var title: String
    var detail: String
    var primary: Color = .primary
    var secondary: Color = .secondary
    @ViewBuilder var control: Control
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(primary)
                    .lineLimit(1)
                if !detail.isEmpty {
                    Text(smallCopy(detail))
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondary)
                        .lineSpacing(1.5)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control
        }
        .frame(height: 64)
    }
}

private func smallCopy(_ text: String) -> String {
    text
        .replacingOccurrences(of: "。", with: "，")
        .replacingOccurrences(of: "；", with: "，")
        .trimmingCharacters(in: CharacterSet(charactersIn: "，。.!！?？;"))
}

struct PermissionRow: View {
    var title: String
    var detail: String
    var granted: Bool
    var action: String
    var isEnglish: Bool = false
    var primary: Color = .primary
    var secondary: Color = .secondary
    var onOpen: () -> Void
    var body: some View {
        SettingsRow(title: title, detail: detail, primary: primary, secondary: secondary) {
            HStack(alignment: .firstTextBaseline, spacing: 16) {
                Text(granted ? (isEnglish ? "Authorized" : "已授权") : (isEnglish ? "Not authorized" : "未授权"))
                    .font(.system(size: 12))
                    .lineLimit(1)
                    .foregroundStyle(granted ? Color(red: 0.16, green: 0.72, blue: 0.50) : Color.red)
                    .frame(width: isEnglish ? 90 : 42, height: 28, alignment: .trailing)
                Button(action: onOpen) {
                    Text(action)
                        .font(.system(size: 12))
                        .foregroundStyle(primary)
                        .lineLimit(1)
                        .frame(height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PermissionActionStyle())
            }
        }
    }
}

private struct PermissionActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
