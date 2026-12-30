import AppKit
import AVFoundation
import Foundation
import OSLog

struct PendingActionConfirmation: Equatable, Sendable {
    var actionIndex: Int
    var totalActions: Int
    var action: PlannedAction
    var reason: String
    var remainingSeconds: Int
}

enum TaskSessionState: Equatable, Sendable {
    case idle
    case planning
    case executing(step: Int, total: Int)
    case awaitingConfirmation(PendingActionConfirmation)
    case pausedByUser(nextStep: Int, total: Int)
    case maxTurnsReached
    case completed
    case completedUnverified
    case cancelled
    case failed(String)

    var isBusy: Bool {
        switch self {
        case .planning, .executing, .awaitingConfirmation:
            return true
        default:
            return false
        }
    }
}

/// Coordinates planning, safety confirmation, cancellable execution, and TTS replies.
/// Depends on service protocols for low coupling, testability, and lifecycle safety.
@MainActor
final class TaskSessionCoordinator {
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "TaskSession")

    typealias ActionRunner = @MainActor (
        PlannedAction,
        CGRect,
        CapturedTarget?,
        BackendSettings,
        UserTakeoverMonitor
    ) async throws -> Void

    typealias TargetValidator = @MainActor (CapturedTarget?) throws -> Void

    private let providerResolver: (String) -> ModelProvider
    private let screenCapturer: ScreenCapturing
    private let accessibilityProvider: AccessibilityProviding
    private let speechPlayback: SpeechSynthesizing
    private let permissions: PermissionChecking
    private let actionRunner: ActionRunner
    private let targetValidator: TargetValidator
    private let applicationInventory: @MainActor () -> [LocalApplication]

    private var activeTask: Task<Void, Never>?
    private var activeLivePlanCancel: (@Sendable () -> Void)?
    private var diagnosticTrace: ExecutionTrace?
    private var rejectedActionFeedback: [String] = []
    private var previousObservedSummary: String?
    private var consecutiveFormatFailures = 0
    private var consecutiveEmptyPlans = 0
    private var pendingAppSwitch: (signature: String, pid: pid_t)?
    private var ineffectiveAppSwitches: Set<String> = []
    private var pendingAPIVerification: String?
    private var lastTurnActionSignature: String?
    private var currentTurnFirstActionSignature: String?
    private var consecutiveNoOpRepeats = 0
    private var lastTurnHadUIChange = true

    static func actionRepeatSignature(_ action: PlannedAction) -> String {
        let target = (action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = (action.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let xStr = action.x.map { String(format: "%.2f", $0) } ?? ""
        let yStr = action.y.map { String(format: "%.2f", $0) } ?? ""
        return "\(action.kind.rawValue)|\(target)|\(value)|\(xStr),\(yStr)"
    }

    static func actionRequiresFreshObservation(_ action: PlannedAction) -> Bool {
        requiresObservation(after: action)
    }

    static func unverifiedAPIFeedback(target: String, observedChange: Bool) -> String? {
        guard !observedChange else { return nil }
        return "Execution feedback: the accessibility API call for \(target) returned, but the next observation shows no accessibility UI-state change. Treat it as not completed. Do not repeat the same action; choose another observed control or stop with the limitation."
    }

    static func shouldStopRepeatedExecutionFailure(previousFeedback: String?, detail: String) -> Bool {
        previousFeedback == "Execution feedback: \(detail). Re-observe before choosing another target."
    }

    static func appSwitchSignature(_ action: PlannedAction) -> String? {
        guard action.kind == .hotkey else { return nil }
        let value = (action.value ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "command", with: "cmd")
        return ["cmd+tab", "cmd+shift+tab"].contains(value) ? value : nil
    }

    var diagnosticDirectory: URL? { diagnosticTrace?.directory }
    private var confirmationContinuation: CheckedContinuation<ConfirmationChoice, Never>?
    private var takeoverMonitor: UserTakeoverMonitor?

    private(set) var taskRevision: Int = 0
    private(set) var lastCapturedBounds: CGRect = .zero
    private(set) var lastCapturedTarget: CapturedTarget?
    private(set) var lastCapturedAXSummary: String?
    private(set) var pausedActionIndex: Int = 0

    enum ConfirmationChoice: Sendable {
        case approve
        case skip
        case cancel
    }

    init(
        providerResolver: @escaping (String) -> ModelProvider = ProviderRegistry.resolve(for:),
        screenCapturer: ScreenCapturing = DefaultScreenCapturer(),
        accessibilityProvider: AccessibilityProviding = DefaultAccessibilityProvider(),
        speechPlayback: SpeechSynthesizing? = nil,
        permissions: PermissionChecking = PermissionService.shared,
        actionRunner: @escaping ActionRunner = ActionExecutor.perform,
        targetValidator: @escaping TargetValidator = ActionExecutor.validateCapturedTarget,
        applicationInventory: @escaping @MainActor () -> [LocalApplication] = { LocalApplications.inventory() }
    ) {
        self.providerResolver = providerResolver
        self.screenCapturer = screenCapturer
        self.accessibilityProvider = accessibilityProvider
        self.speechPlayback = speechPlayback ?? SpeechPlaybackService.shared
        self.permissions = permissions
        self.actionRunner = actionRunner
        self.targetValidator = targetValidator
        self.applicationInventory = applicationInventory
    }

    /// Only a named text input can retain the screenshot for an immediate typing sequence.
    static func requiresObservation(after action: PlannedAction) -> Bool {
        switch action.kind {
        case .pressElement: return true
        case .focusElement: return false
        case .openApp: return true
        case .click:
            let label = (action.target ?? "").lowercased()
            let inputLabels = ["axtextfield", "axtextarea", "axsearchfield", "输入框", "地址栏", "搜索框"]
            return !inputLabels.contains(where: label.contains)
        case .doubleClick, .rightClick, .scroll: return true
        case .key:
            return ["return", "enter", "escape", "esc"].contains((action.value ?? "").lowercased())
        case .hotkey:
            let keys = (action.value ?? "").lowercased().replacingOccurrences(of: " ", with: "")
            return !["cmd+l", "command+l", "cmd+a", "command+a", "cmd+c", "cmd+v"].contains(keys)
        case .type, .wait: return false
        }
    }

    func stopSpeech() {
        speechPlayback.stop()
    }

    func speakIfEnabled(_ text: String?, settings: BackendSettings, interrupt: Bool = true) {
        speechPlayback.speak(text, settings: settings, interrupt: interrupt)
    }

    private static func completionSpeech(for plan: Plan, isEnglish: Bool) -> String {
        if let raw = plan.reply?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           raw.count <= 40 {
            let lower = raw.lowercased()
            if (isEnglish && (lower.contains("done") || lower.contains("completed")))
                || (!isEnglish && raw.contains("完成")) {
                return raw
            }
            return isEnglish ? "Task completed. \(raw)" : "任务已完成，\(raw)"
        }
        return isEnglish ? "Task completed." : "任务已完成。"
    }

    private static func alreadyOpenRequestedAppName(
        task: String,
        frontmostBundleID: String?,
        localApps: [LocalApplication]
    ) -> String? {
        guard let bundleID = frontmostBundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else { return nil }
        let lowerTask = task.lowercased()
        let openIntents = ["打开", "启动", "切换", "open", "launch", "switch to"]
        guard openIntents.contains(where: { lowerTask.contains($0) }) else { return nil }
        guard let app = localApps.first(where: { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }) else {
            return nil
        }
        var aliases = app.aliases
        if app.bundleID == "com.openai.codex" { aliases.append("Codex") }
        let matched = aliases.contains { alias in
            let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard trimmed.count >= 2 else { return false }
            return lowerTask.contains(trimmed)
        }
        guard matched else { return nil }
        return app.bundleID == "com.openai.codex" ? "Codex" : app.name
    }

    /// Cleanly releases all active tasks, audio playback, capture ring, and event monitors on app quit.
    func shutdown() {
        diagnosticTrace?.record("cancel_requested")
        taskRevision += 1
        activeLivePlanCancel?()
        activeLivePlanCancel = nil
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        takeoverMonitor = nil
        speechPlayback.stop()
        ScreenCaptureRing.shared.stop()
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        Self.logger.info("TaskSessionCoordinator shut down cleanly.")
    }

    func cancelAll(
        settings: BackendSettings = BackendSettings.current(),
        onStateChange: @escaping (TaskSessionState, String) -> Void
    ) {
        diagnosticTrace?.record("cancel_requested")
        let wasActive = activeTask != nil || activeLivePlanCancel != nil || confirmationContinuation != nil
        taskRevision += 1
        activeLivePlanCancel?()
        activeLivePlanCancel = nil
        activeTask?.cancel()
        activeTask = nil
        takeoverMonitor?.stop()
        takeoverMonitor = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        if wasActive {
            self.speakIfEnabled(settings.isEnglish ? "Task stopped." : "任务已停止。", settings: settings, interrupt: true)
        } else {
            stopSpeech()
        }
        Self.logger.info("Cancelled active task rev=\(self.taskRevision)")
        onStateChange(.cancelled, "已停止当前任务。")
    }

    func respondToConfirmation(_ choice: ConfirmationChoice) {
        guard let cont = confirmationContinuation else { return }
        confirmationContinuation = nil
        cont.resume(returning: choice)
    }

    func startPlanning(
        taskText: String,
        settings: BackendSettings,
        apiKey: String,
        previousSteps: [String] = [],
        turnIndex: Int = 0,
        onStateChange: @escaping (TaskSessionState, String) -> Void,
        onPlanReady: @escaping (Plan) -> Void,
        onLog: @escaping (String) -> Void,
        onLivePlan: ((LivePlan) -> Void)? = nil
    ) {
        if turnIndex == 0 || diagnosticTrace == nil { diagnosticTrace = ExecutionTrace() }
        if turnIndex == 0 && previousSteps.isEmpty {
            rejectedActionFeedback = []
            previousObservedSummary = nil
            consecutiveFormatFailures = 0
            consecutiveEmptyPlans = 0
            pendingAppSwitch = nil
            ineffectiveAppSwitches = []
            pendingAPIVerification = nil
            lastTurnActionSignature = nil
            currentTurnFirstActionSignature = nil
            consecutiveNoOpRepeats = 0
            lastTurnHadUIChange = true
        }
        let trace = diagnosticTrace
        trace?.record("planning_started", ["task": taskText, "turn": turnIndex, "model": settings.model])
        let reportState = onStateChange
        let onStateChange: (TaskSessionState, String) -> Void = { state, message in
            trace?.record("state", ["state": String(describing: state), "message": message])
            reportState(state, message)
        }
        let trimmed = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStateChange(.idle, settings.isEnglish ? "Describe a task first." : "先描述要完成的任务。")
            return
        }

        // Cancel any previous in-flight work and bump revision
        activeTask?.cancel()
        if turnIndex == 0 { stopSpeech() }
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        taskRevision += 1
        activeTask = nil
        lastCapturedTarget = nil
        lastCapturedBounds = .zero
        lastCapturedAXSummary = nil

        // 0ms Local Instant Fast-Path (Freefall instant.py pattern)
        if turnIndex == 0, let instant = InstantCommandRouter.match(trimmed, isEnglish: settings.isEnglish) {
            switch instant {
            case .stop:
                cancelAll(onStateChange: onStateChange)
                return
            case .immediatePlan(let instantPlan):
                onLog("本地瞬时指令：\(instantPlan.summary)")
                self.speakIfEnabled(instantPlan.reply ?? instantPlan.summary, settings: settings)
                onPlanReady(instantPlan)
                return
            }
        }

        let revision = taskRevision

        let statusText = turnIndex == 0
            ? (settings.isEnglish ? "Observing screen…" : "正在看屏并规划…")
            : (settings.isEnglish ? "Observing next step (\(turnIndex + 1))…" : "正在观察下一步（第 \(turnIndex + 1) 轮）…")
        onStateChange(.planning, statusText)

        activeTask = Task { [weak self] in
            guard let self else { return }
            do {
                try self.permissions.verifyCapturePermission()
                try Task.checkCancellation()

                let axTarget = settings.sharedCaptureSource == "app" ? settings.sharedCaptureApp : ""
                let observationStarted = ProcessInfo.processInfo.systemUptime
                let axProvider = self.accessibilityProvider
                let initialAX: AccessibilitySnapshotResult?
                if settings.maskSensitiveInfo {
                    initialAX = await Task.detached(priority: .userInitiated) {
                        axProvider.capture(bundleID: axTarget, screenBounds: nil)
                    }.value
                } else {
                    initialAX = nil
                }
                try Task.checkCancellation()

                // Use pre-warmed ScreenCaptureRing frame (0ms) ONLY on turn 0 in screen mode
                // AND only if the cached frame came from the currently active display.
                let frame: CapturedFrame
                if turnIndex == 0,
                   settings.sharedCaptureSource == "screen",
                   (initialAX?.secureFieldRects.isEmpty ?? true),
                   let cached = ScreenCaptureRing.shared.latestFreshFrame(maxAge: 0.75, expectedDisplayID: ScreenCaptureService.currentActiveDisplayID()) {
                    frame = cached
                } else {
                    frame = try await self.screenCapturer.capture(
                        settings: settings,
                        secureFieldRects: initialAX?.secureFieldRects ?? []
                    )
                }
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }

                let localApps = self.applicationInventory()
                if turnIndex == 0 {
                    let frontmostBundleID = frame.target.appPID.flatMap {
                        NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
                    }
                    if let openAppName = Self.alreadyOpenRequestedAppName(
                        task: trimmed,
                        frontmostBundleID: frontmostBundleID,
                        localApps: localApps
                    ) {
                        self.speakIfEnabled(
                            settings.isEnglish
                                ? "\(openAppName) is already open. Working on it."
                                : "\(openAppName)已打开，正在继续操作。",
                            settings: settings
                        )
                    } else {
                        self.speakIfEnabled(settings.isEnglish ? "On it." : "好的，正在处理。", settings: settings)
                    }
                }

                // Re-normalize AX & Dock coordinates against the exact captured display bounds (critical for dual monitors)
                let capturedBounds = frame.screenBounds
                let ax = await Task.detached(priority: .userInitiated) {
                    axProvider.capture(bundleID: axTarget, screenBounds: capturedBounds)
                }.value
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }

                if let previous = self.pendingAppSwitch {
                    if frame.target.appPID == previous.pid {
                        self.ineffectiveAppSwitches.insert("\(previous.pid)|\(previous.signature)")
                        let feedback = "Observed app-switch failure: \(previous.signature) did NOT change the foreground application (pid \(previous.pid)). Do not repeat it. Use open_app with an exact local bundle ID from the app list instead."
                        self.rejectedActionFeedback.append(feedback)
                        trace?.record("app_switch_ineffective", ["pid": previous.pid, "shortcut": previous.signature])
                    }
                    self.pendingAppSwitch = nil
                }
                let appContext = LocalApplications.context(self.applicationInventory())
                // Place the static app list BEFORE the dynamic AX tree so local models
                // can KV-cache the invariant prefix across turns.
                let modelContext = appContext + "\n\n" + ax.summaryText

                let uiChanges = self.previousObservedSummary.flatMap {
                    AccessibilityContext.changes(from: $0, to: ax.summaryText)
                }
                self.previousObservedSummary = ax.summaryText
                self.lastTurnHadUIChange = (uiChanges != nil)
                if uiChanges != nil {
                    self.consecutiveNoOpRepeats = 0
                }
                if let prevTurnSig = self.currentTurnFirstActionSignature {
                    self.lastTurnActionSignature = prevTurnSig
                    self.currentTurnFirstActionSignature = nil
                }
                if let pending = self.pendingAPIVerification {
                    self.pendingAPIVerification = nil
                    if let message = Self.unverifiedAPIFeedback(target: pending, observedChange: uiChanges != nil) {
                        self.rejectedActionFeedback.append(message)
                        trace?.record("api_effect_unobserved", ["target": pending])
                    }
                }
                let planningEvidence = previousSteps + self.rejectedActionFeedback.suffix(8)
                    + (uiChanges.map { [$0] } ?? [])
                if let uiChanges { trace?.record("observed_changes", ["changes": uiChanges]) }
                trace?.observation(frame, ax: ax, label: "observation")
                self.lastCapturedBounds = frame.screenBounds
                self.lastCapturedTarget = frame.target
                self.lastCapturedAXSummary = ax.summaryText
                let config = ProviderConfig(
                    providerID: settings.providerID,
                    endpoint: settings.endpoint,
                    model: settings.model,
                    apiKey: apiKey,
                    visionDetail: settings.visionDetail,
                    privateMode: false
                )

                let requestStarted = ProcessInfo.processInfo.systemUptime
                Self.logger.notice("Observation prepared in \(Int((requestStarted - observationStarted) * 1000)) ms")
                let provider = self.providerResolver(settings.providerID)
                if let onLivePlan, let streaming = provider as? OpenAICompatibleProvider {
                    onLivePlan(streaming.streamActions(config: config, task: trimmed,
                        accessibilityTree: modelContext, screenshotJPEG: frame.jpegData, previousSteps: planningEvidence, trace: trace))
                    return
                }
                let plan = try await provider.planStreaming(
                    config: config,
                    task: trimmed,
                    accessibilityTree: modelContext,
                    screenshotJPEG: frame.jpegData,
                    previousSteps: planningEvidence,
                    onPartialFeedback: { [weak self] partial in
                        Task { @MainActor [weak self] in
                            guard let self, self.taskRevision == revision else { return }
                            onStateChange(.planning, partial)
                        }
                    }
                )
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }

                Self.logger.info("Plan received in \(Int((ProcessInfo.processInfo.systemUptime - requestStarted) * 1000)) ms")
                onLog("已生成方案（\(plan.actions.count) 步）：\(plan.summary)")
                self.speakIfEnabled(plan.reply ?? plan.summary, settings: settings)
                for action in plan.actions { trace?.action(action, event: "model_action", step: 0) }
                onPlanReady(plan)
            } catch is CancellationError {
                guard self.taskRevision == revision else { return }
                self.stopSpeech()
                onStateChange(.cancelled, settings.isEnglish ? "Planning cancelled." : "已取消规划。")
            } catch {
                guard self.taskRevision == revision else { return }
                Self.logger.error("Planning failed rev=\(revision): \(error.localizedDescription, privacy: .public)")
                self.speakIfEnabled(settings.isEnglish ? "Task failed. Please check your model settings." : "任务失败，请检查模型配置。", settings: settings)
                onStateChange(.failed(error.localizedDescription), "规划失败：\(error.localizedDescription)")
            }
        }
    }

    func executePlan(
        _ plan: Plan,
        startingAt startIndex: Int = 0,
        livePlan: LivePlan? = nil,
        isFirstTurn: Bool = false,
        settings: BackendSettings,
        onBeforeActionExecution: (() -> Void)? = nil,
        onAfterActionExecution: (() -> Void)? = nil,
        onActionExecuted: ((String) -> Void)? = nil,
        onStateChange: @escaping (TaskSessionState, String) -> Void,
        onLog: @escaping (String) -> Void,
        onContinueNextTurn: (() -> Void)? = nil
    ) {
        let trace = diagnosticTrace
        let reportState = onStateChange
        let onStateChange: (TaskSessionState, String) -> Void = { state, message in
            trace?.record("state", ["state": String(describing: state), "message": message])
            reportState(state, message)
        }
        guard livePlan != nil || !plan.actions.isEmpty else {
            if plan.isTaskComplete {
                self.consecutiveEmptyPlans = 0
                self.speakIfEnabled(
                    Self.completionSpeech(for: plan, isEnglish: settings.isEnglish),
                    settings: settings
                )
                onStateChange(.completed, plan.summary.isEmpty ? "无需执行操作。" : plan.summary)
            } else if self.consecutiveEmptyPlans < 1, let onContinueNextTurn {
                self.consecutiveEmptyPlans += 1
                self.rejectedActionFeedback.append(
                    "Empty plan error: you returned actions=[] with done=false. Pick the next concrete UI control from [id=...] (or click normalized x,y) to advance the user's task, or set done=true if the task is already finished."
                )
                trace?.record("empty_plan_recovery", ["attempt": self.consecutiveEmptyPlans, "summary": plan.summary])
                ScreenCaptureRing.shared.invalidate()
                onLog("模型未返回动作，正在重新观察并重试（1/1）")
                onStateChange(.planning, settings.isEnglish ? "No action returned; retrying…" : "模型未返回动作，正在重试规划…")
                onContinueNextTurn()
            } else {
                self.speakIfEnabled(
                    settings.isEnglish ? "Task incomplete. Reached the step limit." : "任务未完成，已达到执行步数上限。",
                    settings: settings
                )
                onStateChange(.maxTurnsReached, plan.summary.isEmpty ? "任务尚未完成。" : plan.summary)
            }
            return
        }

        activeTask?.cancel()
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        taskRevision += 1
        let revision = taskRevision
        pausedActionIndex = startIndex

        activeTask = Task { [weak self] in
            guard let self else {
                livePlan?.cancel()
                return
            }
            self.activeLivePlanCancel = livePlan?.cancel
            defer {
                self.activeLivePlanCancel = nil
                livePlan?.cancel()
            }
            let monitor = UserTakeoverMonitor(enabled: settings.pauseWhenPointerMoves)
            self.takeoverMonitor = monitor
            var panelSuspended = false
            defer {
                monitor.stop()
                if self.takeoverMonitor === monitor { self.takeoverMonitor = nil }
                if panelSuspended { onAfterActionExecution?() }
            }

            do {
                var events = livePlan?.events.makeAsyncIterator()
                var finalPlan = plan
                var delayedMonitorTask: Task<Void, Never>?
                monitor.onInput = { livePlan?.cancel() }
                if isFirstTurn {
                    delayedMonitorTask = Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(450))
                        guard !Task.isCancelled, self.taskRevision == revision else { return }
                        monitor.start()
                    }
                } else {
                    monitor.start()
                }
                var nextEvent = try await events?.next()
                delayedMonitorTask?.cancel()
                delayedMonitorTask = nil
                monitor.onInput = nil
                if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }
                if livePlan != nil && nextEvent == nil {
                    throw ProviderError.invalidResponse("Action stream ended unexpectedly")
                }
                if case .finished(let end) = nextEvent {
                    if end.isTaskComplete {
                        self.consecutiveEmptyPlans = 0
                        self.speakIfEnabled(Self.completionSpeech(for: end, isEnglish: settings.isEnglish), settings: settings)
                        onStateChange(.completed, end.reply ?? end.summary)
                    } else if self.consecutiveEmptyPlans < 1, let onContinueNextTurn {
                        self.consecutiveEmptyPlans += 1
                        self.rejectedActionFeedback.append(
                            "Empty plan error: you returned actions=[] with done=false. Pick the next concrete UI control from [id=...] (or click normalized x,y) to advance the user's task, or set done=true if the task is already finished."
                        )
                        trace?.record("empty_plan_recovery", ["attempt": self.consecutiveEmptyPlans, "summary": end.summary])
                        ScreenCaptureRing.shared.invalidate()
                        onLog("模型未返回动作，正在重新观察并重试（1/1）")
                        onStateChange(.planning, settings.isEnglish ? "No action returned; retrying…" : "模型未返回动作，正在重试规划…")
                        onContinueNextTurn()
                    } else {
                        self.speakIfEnabled(
                            settings.isEnglish ? "Task incomplete. Reached the step limit." : "任务未完成，已达到执行步数上限。",
                            settings: settings
                        )
                        let msg = (end.reply ?? end.summary).isEmpty
                            ? (settings.isEnglish ? "Model returned no actions." : "模型未返回可执行操作。")
                            : (end.reply ?? end.summary)
                        onStateChange(.maxTurnsReached, msg)
                    }
                    return
                }
                try self.permissions.verifyAutomationPermission()
                onBeforeActionExecution?()
                panelSuspended = true
                // Accessibility APIs target the captured PID/window directly; requiring
                // foreground focus here blocks valid background AX operations.
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }
                monitor.start()

                var performedMutatingAction = false
                var previousKind: ActionKind?
                var previousDispatchFinished: TimeInterval?
                var needsFreshObservation = false
                var index = startIndex
                while true {
                    try Task.checkCancellation()
                    guard self.taskRevision == revision else { return }
                    let action: PlannedAction
                    if livePlan != nil {
                        guard let event = nextEvent else {
                            throw ProviderError.invalidResponse("Action stream ended before END")
                        }
                        if case .finished(let end) = event {
                            finalPlan = end
                            break
                        }
                        guard case .action(let next) = event else { break }
                        action = next
                        nextEvent = nil
                    } else {
                        guard index < plan.actions.count else { break }
                        action = plan.actions[index]
                    }
                    if livePlan != nil && needsFreshObservation {
                        throw AgentError.targetContextChanged("上一动作后需要刷新画面")
                    }
                    let total = livePlan == nil ? plan.actions.count : index + 1
                    self.pausedActionIndex = index
                    if let previousKind, let previousDispatchFinished {
                        let configured = settings.stepDelay(after: previousKind, before: action.kind)
                        let delay = configured
                        let elapsed = ProcessInfo.processInfo.systemUptime - previousDispatchFinished
                        try await ActionExecutor.sleepCheckingTakeover(
                            seconds: max(0, delay - elapsed), monitor: monitor
                        )
                    }
                    if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                    trace?.action(action, event: "action_received", step: index + 1)
                    let frontmostBundleID: String? = self.lastCapturedTarget?.appPID.flatMap {
                        NSRunningApplication(processIdentifier: $0)?.bundleIdentifier
                    }
                    let validatedAction: PlannedAction
                    switch ActionValidator.validate(action, localApps: self.applicationInventory(), frontmostBundleID: frontmostBundleID) {
                    case .valid(let clean):
                        validatedAction = clean
                    case .invalid(let reason):
                        trace?.record("action_validation_failed", ["step": index + 1, "reason": reason])
                        throw ProviderError.invalidResponse(reason)
                    }
                    let decision = SafetyPolicy.evaluate(validatedAction, settings: settings)
                    trace?.record("safety_decision", ["step": index + 1, "decision": String(describing: decision)])

                    switch decision {
                    case .block(let reason):
                        onLog("已拦截第 \(index + 1)/\(total) 步：\(reason)")
                        self.speakIfEnabled(settings.isEnglish ? "Task failed. Blocked by safety policy." : "任务失败，安全策略已拦截该操作。", settings: settings)
                        onStateChange(.failed(reason), "安全拦截：\(reason)")
                        return

                    case .requireConfirmation(let reason, let countdown):
                        monitor.stop()
                        if panelSuspended {
                            onAfterActionExecution?()
                            panelSuspended = false
                        }
                        let choice = await self.awaitUserConfirmation(
                            actionIndex: index,
                            total: total,
                            action: validatedAction,
                            reason: reason,
                            countdownSeconds: countdown,
                            revision: revision,
                            settings: settings,
                            onStateChange: onStateChange
                        )
                        guard self.taskRevision == revision else { return }
                        switch choice {
                        case .approve:
                            onLog("用户已确认高风险步骤 \(index + 1)/\(total)")
                            onBeforeActionExecution?()
                            panelSuspended = true
                            try Task.checkCancellation()
                            monitor.start()
                        case .skip:
                            onLog("用户已跳过第 \(index + 1)/\(total) 步")
                            if livePlan != nil {
                                throw AgentError.targetContextChanged("已跳过当前动作，需重新观察")
                            }
                            self.pausedActionIndex = index + 1
                            index += 1
                            onBeforeActionExecution?()
                            panelSuspended = true
                            monitor.start()
                            continue
                        case .cancel:
                            self.stopSpeech()
                            onStateChange(.cancelled, "已取消执行。")
                            return
                        }

                    case .allow:
                        break
                    }

                    // Validate that the captured process/window still exists and is
                    // unchanged. The validator does not require frontmost keyboard focus.
                    if validatedAction.kind != .wait, validatedAction.kind != .openApp, self.lastCapturedTarget != nil {
                        try self.targetValidator(self.lastCapturedTarget)
                    }

                    if let signature = Self.appSwitchSignature(validatedAction), let pid = self.lastCapturedTarget?.appPID,
                       self.ineffectiveAppSwitches.contains("\(pid)|\(signature)") {
                        throw AgentError.invalidAction("\(signature) 未能切换本机应用，已停止重复操作；请直接指定应用名称")
                    }

                    // Cross-turn identical no-op action breaker (excludes scroll/wait and allows same-turn repeated keys).
                    if index == startIndex, validatedAction.kind != .scroll && validatedAction.kind != .wait {
                        let repeatSig = Self.actionRepeatSignature(validatedAction)
                        self.currentTurnFirstActionSignature = repeatSig
                        if !self.lastTurnHadUIChange && repeatSig == self.lastTurnActionSignature {
                            self.consecutiveNoOpRepeats += 1
                            if self.consecutiveNoOpRepeats >= 2 {
                                trace?.record("repeated_noop_action_stopped", ["signature": repeatSig, "repeats": self.consecutiveNoOpRepeats + 1])
                                let msg = settings.isEnglish
                                    ? "Stopped: repeated the same ineffective action across turns without any UI change."
                                    : "执行停止：连续多轮重复同一无效操作且界面无变化，已自动熔断。"
                                self.speakIfEnabled(settings.isEnglish ? "Task failed. The screen did not change." : "任务失败，界面持续没有变化。", settings: settings)
                                onStateChange(.failed(msg), msg)
                                return
                            } else {
                                self.rejectedActionFeedback.append(
                                    "Warning: repeating '\(validatedAction.briefDescription(isEnglish: true))' produced no UI change. Do not repeat it again; pick a different control or stop."
                                )
                            }
                        } else {
                            self.consecutiveNoOpRepeats = 0
                        }
                    }

                    onStateChange(
                        .executing(step: index + 1, total: total),
                        livePlan == nil
                            ? "正在执行 \(index + 1)/\(total)：\(validatedAction.briefDescription(isEnglish: settings.isEnglish))"
                            : "正在执行第 \(index + 1) 步：\(validatedAction.briefDescription(isEnglish: settings.isEnglish))"
                    )
                    if let stepSpeech = validatedAction.spokenDescription(
                        isEnglish: settings.isEnglish,
                        localApps: self.applicationInventory()
                    ) {
                        self.speakIfEnabled(stepSpeech, settings: settings, interrupt: false)
                    }

                    let actionStarted = ProcessInfo.processInfo.systemUptime
                    Self.logger.notice("Dispatching step \(index + 1), kind=\(validatedAction.kind.rawValue, privacy: .public)")
                    trace?.action(validatedAction, event: "dispatch_started", step: index + 1)
                    if let signature = Self.appSwitchSignature(validatedAction), let pid = self.lastCapturedTarget?.appPID {
                        self.pendingAppSwitch = (signature, pid)
                    }
                    var actualClickFeedback: String?
                    try await ActionExecutor.$onClickFeedback.withValue({ feedback in actualClickFeedback = feedback }) {
                        try await ExecutionTrace.$current.withValue(trace) {
                            try await self.actionRunner(validatedAction, self.lastCapturedBounds, self.lastCapturedTarget, settings, monitor)
                        }
                    }
                    trace?.record("dispatch_finished", ["step": index + 1,
                        "duration_ms": Int((ProcessInfo.processInfo.systemUptime - actionStarted) * 1000)])
                    // Advance resume index & persist history immediately so neither takeover pause nor turn limits lose completed steps.
                    guard self.taskRevision == revision else { return }
                    Self.logger.info("Action \(validatedAction.kind.rawValue, privacy: .public) dispatched in \(Int((ProcessInfo.processInfo.systemUptime - actionStarted) * 1000)) ms")
                    self.consecutiveEmptyPlans = 0
                    self.consecutiveFormatFailures = 0
                    self.pausedActionIndex = index + 1
                    if validatedAction.kind == .pressElement || validatedAction.kind == .click {
                        self.pendingAPIVerification = validatedAction.target ?? validatedAction.elementID ?? "控件"
                    }
                    if validatedAction.kind != .wait { performedMutatingAction = true }

                    let desc = validatedAction.briefDescription(isEnglish: settings.isEnglish)
                    onActionExecuted?(actualClickFeedback.map { "\(desc). \($0)" } ?? desc)
                    onLog("完成 \(index + 1)/\(total)：\(desc)")

                    // The next planning turn captures the changed screen. Diagnostic
                    // screenshots must not serialize every key of a same-focus batch.

                    needsFreshObservation = Self.requiresObservation(after: validatedAction)
                    previousKind = validatedAction.kind
                    previousDispatchFinished = ProcessInfo.processInfo.systemUptime
                    index += 1
                    await Task.yield()
                    try Task.checkCancellation()
                    guard self.taskRevision == revision else { return }
                    if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                    if needsFreshObservation, let onContinueNextTurn {
                        // The screen has changed. Do not wait for stale remaining
                        // actions or summary tokens before observing the new UI.
                        livePlan?.cancel()
                        self.consecutiveFormatFailures = 0
                        ScreenCaptureRing.shared.invalidate()
                        trace?.record("transition_reobserve", ["step": index])
                        try await ActionExecutor.sleepCheckingTakeover(seconds: 0.12, monitor: monitor)
                        guard self.taskRevision == revision, !Task.isCancelled else { return }
                        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                        onContinueNextTurn()
                        return
                    }
                    if let livePlan {
                        onStateChange(.planning, settings.isEnglish
                            ? "Waiting for the model's next action…"
                            : "当前动作已发送，正在等待模型的下一步…")
                        monitor.onInput = livePlan.cancel
                        defer { monitor.onInput = nil }
                        nextEvent = try await events?.next()
                        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                    }
                }

                guard self.taskRevision == revision else { return }
                self.consecutiveFormatFailures = 0
                ScreenCaptureRing.shared.invalidate()
                if !finalPlan.isTaskComplete {
                    if let onContinueNextTurn {
                        let settlingDelay = previousKind == .wait ? 0 : 0.15
                        try await ActionExecutor.sleepCheckingTakeover(seconds: settlingDelay, monitor: monitor)
                        guard self.taskRevision == revision else { return }
                        onContinueNextTurn()
                    } else {
                        self.speakIfEnabled(settings.isEnglish ? "Task incomplete. Reached the step limit." : "任务未完成，已达到执行步数上限。", settings: settings)
                        onStateChange(
                            .maxTurnsReached,
                            settings.isEnglish
                                ? "Reached automatic turn limit; task is not finished yet."
                                : "已达到单次自动执行轮次上限，任务尚未完成，可点击继续。"
                        )
                    }
                } else if performedMutatingAction, let preAX = self.lastCapturedAXSummary {
                    // Report UI changes as observations, never as proof of the requested result.
                    try await Task.sleep(for: .milliseconds(100))
                    try Task.checkCancellation()
                    guard self.taskRevision == revision else { return }
                    let axTarget = settings.sharedCaptureSource == "app" ? settings.sharedCaptureApp : ""
                    let axProvider = self.accessibilityProvider
                    let bounds = self.lastCapturedBounds
                    let postAX = await Task.detached(priority: .userInitiated) {
                        axProvider.capture(bundleID: axTarget, screenBounds: bounds)
                    }.value
                    guard self.taskRevision == revision, !Task.isCancelled else { return }
                    let spoken = Self.completionSpeech(for: finalPlan, isEnglish: settings.isEnglish)
                    self.speakIfEnabled(spoken, settings: settings)
                    if AccessibilityContext.changes(from: preAX, to: postAX.summaryText) != nil {
                        onStateChange(.completedUnverified, settings.isEnglish
                            ? "Actions sent and UI changed; please verify the task result."
                            : "动作已发送，界面已变化；请确认任务结果。")
                    } else {
                        onStateChange(
                            .completedUnverified,
                            settings.isEnglish
                                ? "Actions were sent; no structural UI change detected—please verify result."
                                : "动作已发送，但未检测到控件状态变化，请确认操作是否生效。"
                        )
                    }
                } else if performedMutatingAction || plan.actions.contains(where: { $0.kind != .wait }) {
                    let spoken = Self.completionSpeech(for: finalPlan, isEnglish: settings.isEnglish)
                    self.speakIfEnabled(spoken, settings: settings)
                    onStateChange(.completedUnverified, settings.isEnglish
                        ? "Actions sent; please verify the task result."
                        : "动作已发送，请确认任务结果。")
                } else {
                    let spoken = Self.completionSpeech(for: finalPlan, isEnglish: settings.isEnglish)
                    self.speakIfEnabled(spoken, settings: settings)
                    onStateChange(.completed, settings.isEnglish ? "All steps completed." : "步骤执行完毕。")
                }
            } catch AgentError.targetWindowMoved(let detail), AgentError.targetContextChanged(let detail) {
                guard self.taskRevision == revision else { return }
                if Self.shouldStopRepeatedExecutionFailure(previousFeedback: self.rejectedActionFeedback.last, detail: detail) {
                    trace?.record("repeated_execution_failure_stopped", ["detail": detail])
                    self.speakIfEnabled(settings.isEnglish ? "Task failed after repeated failures." : "任务失败，操作连续失败。", settings: settings)
                    onStateChange(.failed("同一控件操作连续失败：\(detail)"), "执行停止：同一控件操作连续失败，已阻止重复规划。")
                    return
                }
                self.rejectedActionFeedback.append("Execution feedback: \(detail). Re-observe before choosing another target.")
                trace?.record("replan_feedback", ["detail": detail])
                ScreenCaptureRing.shared.invalidate()
                if let onContinueNextTurn {
                    onLog("检测到操作目标变化（\(detail)），重新观察规划")
                    onStateChange(.planning, settings.isEnglish ? "Target changed; re-observing…" : "操作目标已变化，正在重新观察…")
                    if livePlan != nil {
                        livePlan?.cancel()
                        try? await ActionExecutor.sleepCheckingTakeover(seconds: 0.15, monitor: monitor)
                        guard !Task.isCancelled, self.taskRevision == revision else { return }
                        if monitor.checkTakeover() {
                            self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                            onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                                settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                            return
                        }
                    }
                    onContinueNextTurn()
                } else {
                    self.speakIfEnabled(settings.isEnglish ? "Task incomplete. Reached the step limit." : "任务未完成，已达到执行步数上限。", settings: settings)
                    onStateChange(.maxTurnsReached, settings.isEnglish
                        ? "Target changed; continue to observe and plan again."
                        : "操作目标已变化，请点击继续以重新观察规划。")
                }
            } catch ExecutionInterruption.userTakeover {
                guard self.taskRevision == revision else { return }
                self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                if livePlan != nil {
                    onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                        settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                    return
                }
                let clampedNext = min(self.pausedActionIndex, plan.actions.count)
                self.pausedActionIndex = clampedNext
                onLog("检测到用户操作，已暂停执行")
                if clampedNext >= plan.actions.count {
                    if plan.isTaskComplete {
                        onStateChange(.completedUnverified, settings.isEnglish
                            ? "Actions sent; please verify the task result."
                            : "动作已发送，请确认任务结果。")
                    } else {
                        onStateChange(
                            .pausedByUser(nextStep: plan.actions.count, total: plan.actions.count),
                            settings.isEnglish
                                ? "Paused after current step; click Resume to continue."
                                : "当前步骤已完成并已暂停，可点击继续执行下一轮。"
                        )
                    }
                } else {
                    onStateChange(
                        .pausedByUser(nextStep: clampedNext + 1, total: plan.actions.count),
                        settings.isEnglish
                            ? "Paused because you moved the mouse or pressed a key."
                            : "检测到鼠标或键盘操作，已暂停执行并交还控制权。"
                    )
                }
            } catch ProviderError.invalidResponse(let detail) {
                guard self.taskRevision == revision, !Task.isCancelled else { return }
                if monitor.checkTakeover() {
                    self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                    onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                        settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                    return
                }
                self.consecutiveFormatFailures += 1
                if self.consecutiveFormatFailures <= 2, let onContinueNextTurn {
                    livePlan?.cancel()
                    ScreenCaptureRing.shared.invalidate()
                    self.rejectedActionFeedback.append("Action validation error: \(detail). Fix the schema/fields and use only real [id=...] values from the current observation.")
                    trace?.record("format_recovery", ["attempt": self.consecutiveFormatFailures, "detail": detail])
                    onLog("模型格式异常，正在重新观察并继续（\(self.consecutiveFormatFailures)/2）")
                    onStateChange(.planning, settings.isEnglish ? "Refreshing after model format error…" : "正在重新观察并继续…")
                    onContinueNextTurn()
                } else {
                    let error = ProviderError.invalidResponse(detail)
                    self.speakIfEnabled(settings.isEnglish ? "Task failed. Execution interrupted." : "任务失败，执行已中断。", settings: settings)
                    onStateChange(.failed(error.localizedDescription), "执行中断：\(error.localizedDescription)")
                }
            } catch is CancellationError {
                guard self.taskRevision == revision else { return }
                if monitor.checkTakeover() {
                    self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                    onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                        settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                    return
                }
                self.stopSpeech()
                onStateChange(.cancelled, settings.isEnglish ? "Execution stopped." : "已停止执行。")
            } catch {
                guard self.taskRevision == revision else { return }
                if monitor.checkTakeover() {
                    self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                    onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                        settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                    return
                }
                Self.logger.error("Execution failed rev=\(revision): \(error.localizedDescription, privacy: .public)")
                self.speakIfEnabled(settings.isEnglish ? "Task failed. Execution interrupted." : "任务失败，执行已中断。", settings: settings)
                onStateChange(.failed(error.localizedDescription), "执行中断：\(error.localizedDescription)")
            }
        }
    }

    private func awaitUserConfirmation(
        actionIndex: Int,
        total: Int,
        action: PlannedAction,
        reason: String,
        countdownSeconds: Int,
        revision: Int,
        settings: BackendSettings,
        onStateChange: @escaping (TaskSessionState, String) -> Void
    ) async -> ConfirmationChoice {
        guard self.taskRevision == revision else { return .cancel }
        self.speakIfEnabled(
            settings.isEnglish ? "Confirmation needed: \(reason)" : "高风险操作需要你确认：\(reason)",
            settings: settings
        )
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = settings.isEnglish ? "Confirm High-Risk Action" : "高风险操作确认"
        alert.informativeText = "\(reason)\n\(action.briefDescription(isEnglish: settings.isEnglish))"
        alert.addButton(withTitle: settings.isEnglish ? "Confirm" : "确认执行")
        alert.addButton(withTitle: settings.isEnglish ? "Skip" : "跳过")
        alert.addButton(withTitle: settings.isEnglish ? "Cancel" : "取消")
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn: return .approve
        case .alertSecondButtonReturn: return .skip
        default: return .cancel
        }
    }
}
