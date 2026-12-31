import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Observation
import Security
import Speech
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
    var log: [String] = [] {
        didSet {
            if log.count > 200 {
                log.removeFirst(log.count - 200)
            }
        }
    }

    var shortTermMemoryCount: Int { MemoryStore.shared.shortTermCount }
    var longTermMemoryCount: Int { MemoryStore.shared.longTermCount }

    private let session = TaskSessionCoordinator()
    private var terminateObserver: NSObjectProtocol?
    private var executedHistory: [String] = []
    private var activeTaskRunID = UUID()
    private var previousTaskForActiveRun: ShortTermTaskMemory?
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
            MainActor.assumeIsolated {
                MemoryStore.shared.flushToDisk()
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
    private var realtimeLastSeenText = ""
    private var realtimeConsecutiveErrors = 0
    private var realtimeVoiceActive = false
    private let liveSession = LiveSessionCoordinator()

    func stopAllVoiceInput() {
        realtimeVoiceActive = false
        realtimeSilenceTask?.cancel()
        realtimeSilenceTask = nil
        realtimeCommittedPrefix = ""
        realtimeLastSeenText = ""
        realtimeConsecutiveErrors = 0
        voiceGeneration = UUID()
        liveSession.stop()
        SpeechInput.shared.stop()
        recording = false
        continuousVoiceInput = false
        LiveVoiceMeter.shared.reset()
    }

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
        realtimeLastSeenText = ""
        recording = true
        continuousVoiceInput = true
        status = "实时语音交互已开启，正在聆听…"
        SpeechInput.shared.start(onLevel: { level in
            LiveVoiceMeter.shared.push(level)
        }) { [weak self] text in
            Task { @MainActor in
                guard let self, self.realtimeVoiceActive, self.voiceGeneration == generation else { return }
                self.realtimeConsecutiveErrors = 0
                self.voiceTranscript = text
                // Ignore self-TTS echo while our own SpeechPlaybackService is actively reading aloud.
                if SpeechPlaybackService.shared.isSpeaking {
                    self.realtimeCommittedPrefix = text
                    self.realtimeLastSeenText = text
                    return
                }
                let delta = self.extractRealtimeDelta(from: text)
                self.realtimeLastSeenText = text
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
                let isPermanent = error.contains("允许") || error.contains("不可用") || error.contains("denied") || error.contains("不支持")
                if self.realtimeVoiceActive && !isPermanent && self.realtimeConsecutiveErrors < 3 {
                    self.realtimeConsecutiveErrors += 1
                    let delayMs = 450 * self.realtimeConsecutiveErrors
                    // Restart listening cleanly after transient/60s boundary errors.
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(delayMs))
                        guard let self, self.realtimeVoiceActive else { return }
                        self.startRealtimeListeningLoop()
                    }
                } else {
                    self.realtimeVoiceActive = false
                    self.continuousVoiceInput = false
                    self.status = "语音输入失败：\(error)"
                }
            }
        }
    }

    private func extractRealtimeDelta(from fullText: String) -> String {
        let trimmedFull = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = realtimeCommittedPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prefix.isEmpty else { return trimmedFull }
        if trimmedFull.hasPrefix(prefix) {
            return String(trimmedFull.dropFirst(prefix.count))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        // Guard against retroactive ASR punctuation/homophone edits re-submitting prior sentences.
        if trimmedFull.count <= prefix.count + 1 {
            return ""
        }
        // Find longest common prefix and avoid returning already-seen edited prefix text.
        let pChars = Array(prefix)
        let fChars = Array(trimmedFull)
        var common = 0
        while common < pChars.count && common < fChars.count && pChars[common] == fChars[common] {
            common += 1
        }
        if Double(common) / Double(max(1, pChars.count)) >= 0.70 {
            return String(fChars.dropFirst(min(fChars.count, pChars.count)))
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        }
        return ""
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

    private func currentProviderConfig() -> ProviderConfig {
        let settings = BackendSettings.current(endpoint: endpoint, model: model, targetBundleID: targetBundleID)
        return ProviderConfig(
            providerID: settings.providerID,
            endpoint: settings.endpoint,
            model: settings.model,
            apiKey: apiKey,
            visionDetail: settings.visionDetail,
            privateMode: false
        )
    }

    @discardableResult
    private func recordActiveTaskMemory(outcome: String, detail: String) -> ShortTermTaskMemory? {
        let trimmedTask = submittedTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTask.isEmpty else { return nil }
        let cleanDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let record = ShortTermTaskMemory(
            id: activeTaskRunID,
            task: trimmedTask,
            steps: Array(executedHistory.suffix(12)),
            feedbackNotes: session.currentTaskFeedbackNotes,
            appsTouched: session.currentTaskAppsTouched,
            outcome: outcome,
            resultSummary: String(cleanDetail.prefix(360)),
            timestamp: Date()
        )
        MemoryStore.shared.upsertShortTermTask(record)
        return record
    }

    private func handleSessionStateChange(_ newState: TaskSessionState, message: String) {
        sessionState = newState
        busy = newState.isBusy
        status = message
        switch newState {
        case .completed:
            if let rec = recordActiveTaskMemory(outcome: "completed", detail: message) {
                MemoryStore.shared.reflectOnCompletedTask(rec, previousTask: previousTaskForActiveRun, config: currentProviderConfig())
            }
        case .completedUnverified:
            if let rec = recordActiveTaskMemory(outcome: "completed_unverified", detail: message) {
                MemoryStore.shared.reflectOnCompletedTask(rec, previousTask: previousTaskForActiveRun, config: currentProviderConfig())
            }
        case .failed(let reason):
            if let rec = recordActiveTaskMemory(outcome: "failed", detail: reason.isEmpty ? message : reason) {
                MemoryStore.shared.reflectOnCompletedTask(rec, previousTask: previousTaskForActiveRun, config: currentProviderConfig())
            }
        case .cancelled:
            if let rec = recordActiveTaskMemory(outcome: "cancelled", detail: message) {
                MemoryStore.shared.reflectOnCompletedTask(rec, previousTask: previousTaskForActiveRun, config: currentProviderConfig())
            }
        case .maxTurnsReached:
            if let rec = recordActiveTaskMemory(outcome: "incomplete_turn_limit", detail: message) {
                MemoryStore.shared.reflectOnCompletedTask(rec, previousTask: previousTaskForActiveRun, config: currentProviderConfig())
            }
        case .pausedByUser:
            recordActiveTaskMemory(outcome: "paused_by_user", detail: message)
        default:
            break
        }
    }

    func openMemoryFolder() {
        let dir = MemoryStore.shared.storageDirectoryURL
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    func clearAllMemory() {
        MemoryStore.shared.clearAll()
    }

    func compactMemoryNow() {
        MemoryStore.shared.compactNow(config: currentProviderConfig())
    }

    func submitTask(overrideText: String? = nil) {
        if recording && !realtimeVoiceActive {
            toggleVoice()
        }
        if sessionState.isBusy || !executedHistory.isEmpty {
            recordActiveTaskMemory(outcome: "interrupted_by_new_task", detail: status)
        }
        let nextTask = overrideText ?? task
        previousTaskForActiveRun = MemoryStore.shared.latestShortTermTask
        activeTaskRunID = UUID()
        submittedTask = nextTask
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

        let memoryBundle = MemoryStore.shared.buildPromptMemory(
            for: submittedTask,
            frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        )

        session.startPlanning(
            taskText: submittedTask,
            settings: settings,
            apiKey: apiKey,
            previousSteps: executedHistory,
            recentTaskMemory: memoryBundle.shortTermLines,
            longTermMemory: memoryBundle.longTermLines,
            turnIndex: turnIndex,
            onStateChange: { [weak self] newState, message in
                self?.handleSessionStateChange(newState, message: message)
            },
            onPlanReady: { [weak self] generatedPlan in
                guard let self else { return }
                self.plan = generatedPlan
                if !generatedPlan.actions.isEmpty {
                    self.executePlan()
                } else {
                    let msg = generatedPlan.reply ?? generatedPlan.summary
                    self.handleSessionStateChange(.completed, message: msg)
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
                self?.handleSessionStateChange(newState, message: message)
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
            self?.handleSessionStateChange(newState, message: message)
        }
    }
}

