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

@MainActor
private final class LivePlanBuffer {
    private let livePlan: LivePlan
    private var pumpTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var queue: [Result<PlanStreamEvent, Error>] = []
    private var waiter: CheckedContinuation<Result<PlanStreamEvent, Error>?, Never>?
    private var finished = false
    private var cancelled = false

    init(_ livePlan: LivePlan) {
        self.livePlan = livePlan
        self.pumpTask = Task { @MainActor [weak self] in
            do {
                for try await event in livePlan.events {
                    guard let self, !self.cancelled else { return }
                    self.enqueue(.success(event))
                }
                self?.markFinished()
            } catch {
                guard let self, !self.cancelled else { return }
                self.enqueue(.failure(error))
                self.markFinished()
            }
        }
    }

    private func enqueue(_ item: Result<PlanStreamEvent, Error>) {
        if let cont = waiter {
            waiter = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            cont.resume(returning: item)
        } else {
            queue.append(item)
        }
    }

    private func markFinished() {
        finished = true
        if let cont = waiter {
            waiter = nil
            timeoutTask?.cancel()
            timeoutTask = nil
            cont.resume(returning: nil)
        }
    }

    private func resolveWaiter(_ value: Result<PlanStreamEvent, Error>?) {
        guard let cont = waiter else { return }
        waiter = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        cont.resume(returning: value)
    }

    func next(timeout: TimeInterval? = nil) async throws -> PlanStreamEvent? {
        if !queue.isEmpty {
            return try queue.removeFirst().get()
        }
        if finished || cancelled {
            return nil
        }
        let result: Result<PlanStreamEvent, Error>? = await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if !self.queue.isEmpty {
                    cont.resume(returning: self.queue.removeFirst())
                    return
                }
                if self.finished || self.cancelled {
                    cont.resume(returning: nil)
                    return
                }
                self.waiter = cont
                if let timeout, timeout > 0 {
                    let ms = max(1, Int((timeout * 1000).rounded()))
                    self.timeoutTask?.cancel()
                    self.timeoutTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .milliseconds(ms))
                        guard !Task.isCancelled else { return }
                        self?.resolveWaiter(nil)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveWaiter(nil)
            }
        }
        guard let result else { return nil }
        return try result.get()
    }

    func cancel() {
        guard !cancelled else { return }
        cancelled = true
        finished = true
        pumpTask?.cancel()
        pumpTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        queue.removeAll()
        livePlan.cancel()
        resolveWaiter(nil)
    }
}

/// Coordinates planning, safety confirmation, cancellable execution, and TTS replies.
/// Depends on service protocols for low coupling, testability, and lifecycle safety.
@MainActor
final class TaskSessionCoordinator {
    private static let logger = Logger(subsystem: "com.opendive.OpenDive", category: "TaskSession")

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
    private var activeConfirmationAlert: NSAlert?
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
    private var touchedAppsThisTask: [String] = []
    private var prefetchedAX: (snapshot: AccessibilitySnapshotResult, bundleID: String, bounds: CGRect, capturedAt: Date)?
    private var lastActionFinishedAt: Date?

    var currentTaskFeedbackNotes: [String] { Array(rejectedActionFeedback.suffix(6)) }
    var currentTaskAppsTouched: [String] { touchedAppsThisTask }

    private func recordTouchedApp(_ bundleID: String?) {
        guard let trimmed = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              !touchedAppsThisTask.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
            return
        }
        touchedAppsThisTask.append(trimmed)
    }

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
        case .type, .drag, .wait: return false
        }
    }

    static func isSpeculativelyEligible(_ action: PlannedAction) -> Bool {
        if action.riskHint?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "high" {
            return false
        }
        switch action.kind {
        case .pressElement, .focusElement:
            let hasTarget = !(action.expectTarget ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasRole = !(action.expectRole ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasTarget || hasRole
        case .click, .doubleClick, .rightClick:
            return !(action.expectTarget ?? action.target ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .type, .wait, .openApp:
            return true
        case .key:
            let key = (action.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let safeKeys: Set<String> = [
                "return", "enter", "tab", "escape", "esc", "backspace", "delete",
                "up", "down", "left", "right", "space"
            ]
            return safeKeys.contains(key)
        case .hotkey:
            let combo = (action.value ?? "").lowercased()
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "command", with: "cmd")
            let safeHotkeys: Set<String> = ["cmd+a", "cmd+c", "cmd+v", "cmd+l", "cmd+f"]
            return safeHotkeys.contains(combo)
        case .scroll, .drag:
            return false
        }
    }

    func stopSpeech() {
        speechPlayback.stop()
    }

    func speakIfEnabled(_ text: String?, settings: BackendSettings, interrupt: Bool = true) {
        speechPlayback.speak(text, settings: settings, interrupt: interrupt)
    }

    private static func completionSpeech(for plan: Plan, isEnglish: Bool) -> String {
        let inabilityMarkers = [
            "抱歉", "无法", "不可用", "没能", "尚未", "失败", "没有", "？", "?",
            "sorry", "cannot", "can't", "unavailable", "failed", "unable", "couldn't"
        ]
        let completionMarkers = ["完成", "done", "completed"]

        func truncateForSpeech(_ text: String, limit: Int = 160) -> String {
            guard text.count > limit else { return text }
            let prefix = String(text.prefix(limit))
            let boundaries: [Character] = ["。", "！", "？", ".", "!", "?"]
            if let lastBoundary = prefix.lastIndex(where: { boundaries.contains($0) }),
               prefix.distance(from: prefix.startIndex, to: lastBoundary) >= 24 {
                return String(prefix[...lastBoundary])
            }
            return prefix
        }

        if let raw = plan.reply?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let spoken = truncateForSpeech(raw)
            let lower = spoken.lowercased()
            if inabilityMarkers.contains(where: { lower.contains($0) })
                || completionMarkers.contains(where: { lower.contains($0) }) {
                return spoken
            }
            if spoken.count <= 40 {
                return isEnglish ? "Task completed. \(spoken)" : "任务已完成，\(spoken)"
            }
            return spoken
        }
        let summary = plan.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if !summary.isEmpty {
            let lowerSummary = summary.lowercased()
            if inabilityMarkers.contains(where: { lowerSummary.contains($0) }) {
                return truncateForSpeech(summary)
            }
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
            // Use word-boundary match for pure ASCII aliases so "arc" never matches "search".
            if trimmed.allSatisfy({ $0.isASCII }) {
                let pattern = "(?<![a-z0-9])" + NSRegularExpression.escapedPattern(for: trimmed) + "(?![a-z0-9])"
                if lowerTask.range(of: pattern, options: .regularExpression) == nil { return false }
                if lowerTask.contains("from \(trimmed) to") { return false }
                return true
            }
            if lowerTask.contains("从\(trimmed)切") || lowerTask.contains("从 \(trimmed) 切") { return false }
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
        if activeConfirmationAlert != nil {
            activeConfirmationAlert = nil
            NSApp.abortModal()
        }
        takeoverMonitor?.stop()
        takeoverMonitor = nil
        speechPlayback.stop()
        ScreenCaptureRing.shared.stop()
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        prefetchedAX = nil
        lastActionFinishedAt = nil
        Self.logger.info("TaskSessionCoordinator shut down cleanly.")
    }

    func cancelAll(
        settings: BackendSettings = BackendSettings.current(),
        onStateChange: @escaping (TaskSessionState, String) -> Void
    ) {
        diagnosticTrace?.record("cancel_requested")
        let wasActive = activeTask != nil || activeLivePlanCancel != nil || confirmationContinuation != nil || activeConfirmationAlert != nil
        taskRevision += 1
        activeLivePlanCancel?()
        activeLivePlanCancel = nil
        activeTask?.cancel()
        activeTask = nil
        if activeConfirmationAlert != nil {
            activeConfirmationAlert = nil
            NSApp.abortModal()
        }
        takeoverMonitor?.stop()
        takeoverMonitor = nil
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        prefetchedAX = nil
        lastActionFinishedAt = nil
        if wasActive {
            self.speakIfEnabled(settings.isEnglish ? "Task stopped." : "任务已停止。", settings: settings, interrupt: true)
        } else {
            stopSpeech()
        }
        Self.logger.info("Cancelled active task rev=\(self.taskRevision)")
        onStateChange(.cancelled, settings.isEnglish ? "Task stopped." : "已停止当前任务。")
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
        recentTaskMemory: [String] = [],
        longTermMemory: [String] = [],
        turnIndex: Int = 0,
        onStateChange: @escaping (TaskSessionState, String) -> Void,
        onPlanReady: @escaping (Plan) -> Void,
        onLog: @escaping (String) -> Void,
        onLivePlan: ((LivePlan) -> Void)? = nil
    ) {
        let trimmed = taskText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onStateChange(.idle, settings.isEnglish ? "Describe a task first." : "先描述要完成的任务。")
            return
        }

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
            touchedAppsThisTask = []
            prefetchedAX = nil
            lastActionFinishedAt = nil
        }
        let trace = diagnosticTrace
        trace?.record("planning_started", ["task": trimmed, "turn": turnIndex, "model": settings.model])
        let reportState = onStateChange
        let onStateChange: (TaskSessionState, String) -> Void = { state, message in
            trace?.record("state", ["state": String(describing: state), "message": message])
            reportState(state, message)
        }

        // Capture prior active state before cancelling so instant `.stop` speaks confirmation.
        let hadPriorActive = activeTask != nil || activeLivePlanCancel != nil || confirmationContinuation != nil || activeConfirmationAlert != nil

        // 0ms Local Instant Fast-Path
        if turnIndex == 0, let instant = InstantCommandRouter.match(trimmed, isEnglish: settings.isEnglish) {
            switch instant {
            case .stop:
                cancelAll(settings: settings, onStateChange: onStateChange)
                if !hadPriorActive {
                    self.speakIfEnabled(settings.isEnglish ? "Task stopped." : "任务已停止。", settings: settings, interrupt: true)
                }
                return
            case .immediatePlan(let instantPlan):
                activeLivePlanCancel?()
                activeLivePlanCancel = nil
                activeTask?.cancel()
                activeTask = nil
                taskRevision += 1
                onLog("本地瞬时指令：\(instantPlan.summary)")
                onPlanReady(instantPlan)
                return
            }
        }

        // Cancel any previous in-flight work and bump revision
        activeLivePlanCancel?()
        activeLivePlanCancel = nil
        activeTask?.cancel()
        if turnIndex == 0 { stopSpeech() }
        if activeConfirmationAlert != nil {
            activeConfirmationAlert = nil
            NSApp.abortModal()
        }
        if let cont = confirmationContinuation {
            confirmationContinuation = nil
            cont.resume(returning: .cancel)
        }
        taskRevision += 1
        activeTask = nil
        lastCapturedTarget = nil
        lastCapturedBounds = .zero
        lastCapturedAXSummary = nil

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

                let axTarget = settings.effectiveCaptureBundleID
                let observationStarted = ProcessInfo.processInfo.systemUptime
                let axProvider = self.accessibilityProvider
                let activeDisplayID = ScreenCaptureService.currentActiveDisplayID()
                let predictedBounds: CGRect? = settings.sharedCaptureSource == "screen"
                    ? CGDisplayBounds(activeDisplayID)
                    : nil
                let initialAX: AccessibilitySnapshotResult?
                if turnIndex > 0,
                   let prefetched = self.prefetchedAX,
                   prefetched.bundleID == axTarget,
                   (predictedBounds == nil || prefetched.bounds == predictedBounds),
                   Date().timeIntervalSince(prefetched.capturedAt) < 0.45 {
                    self.prefetchedAX = nil
                    initialAX = prefetched.snapshot
                    trace?.record("ax_prefetch_reused", ["age_ms": Int(Date().timeIntervalSince(prefetched.capturedAt) * 1000)])
                } else {
                    self.prefetchedAX = nil
                    if settings.maskSensitiveInfo {
                        initialAX = await Task.detached(priority: .userInitiated) {
                            axProvider.capture(bundleID: axTarget, screenBounds: predictedBounds)
                        }.value
                    } else {
                        initialAX = nil
                    }
                }
                try Task.checkCancellation()

                // Reuse pre-warmed ScreenCaptureRing frame (0ms) across turns in screen mode
                // as long as the cached frame is strictly newer than the last completed action
                // and matches the active display.
                let frame: CapturedFrame
                if settings.sharedCaptureSource == "screen",
                   (initialAX?.secureFieldRects.isEmpty ?? true),
                   let cached = ScreenCaptureRing.shared.latestFreshFrame(
                       maxAge: 0.75,
                       expectedDisplayID: activeDisplayID,
                       minTimestamp: self.lastActionFinishedAt
                   ) {
                    frame = cached
                    trace?.record("hot_frame_reused", ["turn": turnIndex])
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

                // Reuse the first AX capture when predicted display bounds match captured frame bounds.
                let capturedBounds = frame.screenBounds
                let ax: AccessibilitySnapshotResult
                if let initialAX, let predictedBounds, predictedBounds == capturedBounds {
                    ax = initialAX
                } else {
                    ax = await Task.detached(priority: .userInitiated) {
                        axProvider.capture(bundleID: axTarget, screenBounds: capturedBounds)
                    }.value
                }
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
                let appContext = LocalApplications.context(localApps)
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
                if settings.sharedCaptureSource == "screen",
                   let axPID = ax.appPID,
                   frame.target.appPID != axPID {
                    let reconciled = ScreenCaptureService.resolveFrontmostWindowTarget(
                        on: frame.target.displayID,
                        requiredPID: axPID
                    )
                    if reconciled.appPID == axPID {
                        self.lastCapturedTarget = reconciled
                    } else {
                        self.lastCapturedTarget = CapturedTarget(
                            displayID: frame.target.displayID,
                            appPID: axPID,
                            windowNumber: nil,
                            windowFrame: nil
                        )
                    }
                } else {
                    self.lastCapturedTarget = frame.target
                }
                self.lastCapturedAXSummary = ax.summaryText
                self.recordTouchedApp(ax.appBundleID)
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
                        accessibilityTree: modelContext, screenshotJPEG: frame.jpegData,
                        previousSteps: planningEvidence, recentMemory: recentTaskMemory,
                        longTermMemory: longTermMemory, trace: trace))
                    return
                }
                let plan = try await provider.planStreaming(
                    config: config,
                    task: trimmed,
                    accessibilityTree: modelContext,
                    screenshotJPEG: frame.jpegData,
                    previousSteps: planningEvidence,
                    recentMemory: recentTaskMemory,
                    longTermMemory: longTermMemory,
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
            let liveBuffer = livePlan.map { LivePlanBuffer($0) }
            let cancelLive: @Sendable () -> Void = { [weak liveBuffer] in
                Task { @MainActor in
                    liveBuffer?.cancel()
                }
            }
            self.activeLivePlanCancel = liveBuffer != nil ? cancelLive : livePlan?.cancel
            defer {
                self.activeLivePlanCancel = nil
                liveBuffer?.cancel()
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
                var finalPlan = plan
                // Do NOT start UserTakeoverMonitor while merely waiting for the first model token;
                // small mouse movement during VLM thinking must not cancel planning before any action begins.
                var nextEvent = try await liveBuffer?.next()
                try Task.checkCancellation()
                guard self.taskRevision == revision else { return }
                if liveBuffer != nil && nextEvent == nil {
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
                var speculativeStepsThisTurn = 0
                var pendingNextAction: PlannedAction?
                var index = startIndex
                while true {
                    try Task.checkCancellation()
                    guard self.taskRevision == revision else { return }
                    let action: PlannedAction
                    if let pending = pendingNextAction {
                        action = pending
                        pendingNextAction = nil
                    } else if liveBuffer != nil {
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
                    if liveBuffer != nil && needsFreshObservation {
                        throw AgentError.targetContextChanged("上一动作后需要刷新画面")
                    }
                    let total = liveBuffer == nil ? plan.actions.count : index + 1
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
                    let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                    let localApps = self.applicationInventory()
                    let validatedAction: PlannedAction
                    switch ActionValidator.validate(action, localApps: localApps, frontmostBundleID: frontmostBundleID) {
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

                    let preActionAXSummary = self.lastCapturedAXSummary ?? ""
                    let preActionPID = self.lastCapturedTarget?.appPID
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
                    if validatedAction.kind == .openApp {
                        self.recordTouchedApp(validatedAction.value)
                    }
                    if validatedAction.kind != .wait {
                        performedMutatingAction = true
                        let finishedAt = Date()
                        self.lastActionFinishedAt = finishedAt
                        ScreenCaptureRing.shared.markDirty(after: finishedAt)
                    }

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
                    if needsFreshObservation {
                        let candidateAction: PlannedAction?
                        if let liveBuffer {
                            monitor.onInput = cancelLive
                            let peeked = try await liveBuffer.next(timeout: 0.22)
                            monitor.onInput = nil
                            try Task.checkCancellation()
                            guard self.taskRevision == revision else { return }
                            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                            if case .finished(let end) = peeked {
                                finalPlan = end
                                break
                            }
                            if case .action(let next) = peeked {
                                candidateAction = next
                            } else {
                                candidateAction = nil
                            }
                        } else if index < plan.actions.count {
                            candidateAction = plan.actions[index]
                        } else {
                            candidateAction = nil
                        }

                        if let candidate = candidateAction,
                           let onContinueNextTurn,
                           speculativeStepsThisTurn < 3,
                           Self.isSpeculativelyEligible(candidate) {
                            if let resolved = try await self.resolveSpeculativeAction(
                                candidate,
                                after: validatedAction,
                                preAX: preActionAXSummary,
                                prePID: preActionPID,
                                settings: settings,
                                monitor: monitor
                            ) {
                                guard self.taskRevision == revision, !Task.isCancelled else { return }
                                if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                                let specDecision = SafetyPolicy.evaluate(resolved.action, settings: settings)
                                if case .requireConfirmation = specDecision {
                                    liveBuffer?.cancel()
                                    self.prefetchedAX = (resolved.snapshot, settings.effectiveCaptureBundleID, resolved.bounds, Date())
                                    trace?.record("speculative_high_risk_break", ["step": index + 1, "target": resolved.action.target ?? ""])
                                    onLog("预测步骤涉及高风险操作，切换为看屏确认")
                                    onContinueNextTurn()
                                    return
                                }
                                let activeDisplayID = ScreenCaptureService.currentActiveDisplayID()
                                let reqPID: pid_t? = (settings.sharedCaptureSource == "app" || validatedAction.kind == .openApp)
                                    ? resolved.snapshot.appPID
                                    : nil
                                self.lastCapturedBounds = resolved.bounds
                                self.lastCapturedAXSummary = resolved.snapshot.summaryText
                                self.previousObservedSummary = resolved.snapshot.summaryText
                                self.pendingAPIVerification = nil
                                self.lastCapturedTarget = ScreenCaptureService.resolveFrontmostWindowTarget(
                                    on: activeDisplayID,
                                    requiredPID: reqPID
                                )
                                speculativeStepsThisTurn += 1
                                needsFreshObservation = false
                                trace?.record("speculative_hit", ["step": index + 1, "target": resolved.action.target ?? "", "kind": resolved.action.kind.rawValue])
                                onLog("世界模型预测命中，无缝衔接：\(resolved.action.briefDescription(isEnglish: settings.isEnglish))")
                                pendingNextAction = resolved.action
                                continue
                            } else {
                                guard self.taskRevision == revision, !Task.isCancelled else { return }
                                if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                                trace?.record("speculative_miss", ["step": index + 1, "expect": candidate.expectTarget ?? candidate.target ?? ""])
                                onLog("预测控件未出现，切换为看屏重规划")
                                liveBuffer?.cancel()
                                self.consecutiveFormatFailures = 0
                                onContinueNextTurn()
                                return
                            }
                        }

                        if let onContinueNextTurn {
                            liveBuffer?.cancel()
                            self.consecutiveFormatFailures = 0
                            trace?.record("transition_reobserve", ["step": index])
                            try await self.awaitUITransitionSettle(
                                after: validatedAction,
                                preAX: preActionAXSummary,
                                prePID: preActionPID,
                                settings: settings,
                                monitor: monitor
                            )
                            guard self.taskRevision == revision, !Task.isCancelled else { return }
                            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                            onContinueNextTurn()
                            return
                        }
                    }
                    if let liveBuffer {
                        onStateChange(.planning, settings.isEnglish
                            ? "Waiting for the model's next action…"
                            : "当前动作已发送，正在等待模型的下一步…")
                        monitor.onInput = cancelLive
                        defer { monitor.onInput = nil }
                        nextEvent = try await liveBuffer.next()
                        if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
                    }
                }

                guard self.taskRevision == revision else { return }
                self.consecutiveFormatFailures = 0
                ScreenCaptureRing.shared.markDirty(after: Date())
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
                if livePlan != nil {
                    self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                    onStateChange(.pausedByUser(nextStep: self.pausedActionIndex + 1, total: self.pausedActionIndex + 1),
                        settings.isEnglish ? "Paused. Resume to observe again." : "已暂停，继续时将重新观察屏幕。")
                    return
                }
                let clampedNext = min(self.pausedActionIndex, plan.actions.count)
                self.pausedActionIndex = clampedNext
                onLog("检测到用户操作，已暂停执行")
                if clampedNext >= plan.actions.count {
                    if plan.isTaskComplete {
                        self.speakIfEnabled(Self.completionSpeech(for: plan, isEnglish: settings.isEnglish), settings: settings)
                        onStateChange(.completedUnverified, settings.isEnglish
                            ? "Actions sent; please verify the task result."
                            : "动作已发送，请确认任务结果。")
                    } else {
                        self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
                        onStateChange(
                            .pausedByUser(nextStep: plan.actions.count, total: plan.actions.count),
                            settings.isEnglish
                                ? "Paused after current step; click Resume to continue."
                                : "当前步骤已完成并已暂停，可点击继续执行下一轮。"
                        )
                    }
                } else {
                    self.speakIfEnabled(settings.isEnglish ? "Task paused." : "任务已暂停。", settings: settings)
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

    private func resolveSpeculativeAction(
        _ candidate: PlannedAction,
        after previousAction: PlannedAction,
        preAX: String,
        prePID: pid_t?,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws -> (action: PlannedAction, snapshot: AccessibilitySnapshotResult, bounds: CGRect)? {
        if candidate.kind == .wait || candidate.kind == .openApp {
            let bounds = self.lastCapturedBounds.isEmpty ? CGDisplayBounds(ScreenCaptureService.currentActiveDisplayID()) : self.lastCapturedBounds
            let snapshot = AccessibilitySnapshotResult(summaryText: self.lastCapturedAXSummary ?? "", secureFieldRects: [])
            return (candidate, snapshot, bounds)
        }

        let axTarget = settings.effectiveCaptureBundleID
        let requiredBundleID: String = previousAction.kind == .openApp
            ? (previousAction.value ?? "")
            : axTarget
        let budget: TimeInterval = previousAction.kind == .openApp ? 1.2 : 0.55
        let pollStart = ProcessInfo.processInfo.systemUptime
        if previousAction.kind != .openApp {
            try await ActionExecutor.sleepCheckingTakeover(seconds: 0.07, monitor: monitor)
        }

        var latestSnapshot: (snapshot: AccessibilitySnapshotResult, bounds: CGRect)?
        let expectedLabel = candidate.expectTarget ?? candidate.target
        let alreadyInPreAX = previousAction.kind != .openApp
            && expectedLabel.map { AccessibilityContext.summaryContainsTarget(preAX, target: $0) } == true

        while true {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
            let activeBounds = CGDisplayBounds(ScreenCaptureService.currentActiveDisplayID())
            let snapshot = await Task.detached(priority: .userInitiated) {
                AccessibilityContext.capture(
                    bundleID: axTarget,
                    screenBounds: activeBounds,
                    includeDock: false,
                    deadlineBudget: 0.22
                )
            }.value
            latestSnapshot = (snapshot, activeBounds)
            let elapsed = ProcessInfo.processInfo.systemUptime - pollStart
            let uiChanged = AccessibilityContext.changes(from: preAX, to: snapshot.summaryText) != nil
                || (prePID != nil && snapshot.appPID != nil && snapshot.appPID != prePID)

            let appMatches: Bool
            if previousAction.kind == .openApp, !requiredBundleID.isEmpty {
                appMatches = snapshot.appBundleID?.caseInsensitiveCompare(requiredBundleID) == .orderedSame
            } else {
                appMatches = true
            }

            if appMatches {
                switch candidate.kind {
                case .pressElement, .focusElement, .click, .doubleClick, .rightClick:
                    if let match = AccessibilityContext.resolveSpeculativeControl(
                        expectedTarget: expectedLabel,
                        expectedRole: candidate.expectRole,
                        kind: candidate.kind,
                        screenBounds: activeBounds
                    ) {
                        if !alreadyInPreAX || uiChanged || elapsed >= 0.22 {
                            try await ActionExecutor.sleepCheckingTakeover(seconds: 0.035, monitor: monitor)
                            var rebound = candidate
                            rebound.elementID = match.elementID
                            rebound.target = match.label
                            rebound.x = Double(match.normalizedCenter.x)
                            rebound.y = Double(match.normalizedCenter.y)
                            return (rebound, snapshot, activeBounds)
                        }
                    }
                case .type:
                    let hasTargetOrRole = !(expectedLabel ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        || !(candidate.expectRole ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasTargetOrRole {
                        if let match = AccessibilityContext.resolveSpeculativeControl(
                            expectedTarget: expectedLabel,
                            expectedRole: candidate.expectRole,
                            kind: .type,
                            screenBounds: activeBounds
                        ) {
                            if !alreadyInPreAX || uiChanged || elapsed >= 0.22 {
                                try await ActionExecutor.sleepCheckingTakeover(seconds: 0.035, monitor: monitor)
                                var rebound = candidate
                                rebound.elementID = match.elementID
                                rebound.target = match.label
                                rebound.x = Double(match.normalizedCenter.x)
                                rebound.y = Double(match.normalizedCenter.y)
                                return (rebound, snapshot, activeBounds)
                            }
                        }
                    } else if AccessibilityContext.hasFocusedNonSecureTextInput(bundleID: axTarget) && (uiChanged || elapsed >= 0.18) {
                        return (candidate, snapshot, activeBounds)
                    }
                case .key, .hotkey:
                    if let exp = candidate.expectTarget, !exp.isEmpty {
                        if AccessibilityContext.resolveSpeculativeControl(
                            expectedTarget: exp,
                            expectedRole: candidate.expectRole,
                            kind: candidate.kind,
                            screenBounds: activeBounds
                        ) != nil {
                            try await ActionExecutor.sleepCheckingTakeover(seconds: 0.035, monitor: monitor)
                            return (candidate, snapshot, activeBounds)
                        }
                    } else if uiChanged || elapsed >= 0.15 {
                        return (candidate, snapshot, activeBounds)
                    }
                default:
                    break
                }
            }

            if elapsed >= budget {
                if let latestSnapshot {
                    self.prefetchedAX = (latestSnapshot.snapshot, axTarget, latestSnapshot.bounds, Date())
                }
                return nil
            }
            try await ActionExecutor.sleepCheckingTakeover(seconds: 0.045, monitor: monitor)
        }
    }

    private func awaitUITransitionSettle(
        after action: PlannedAction,
        preAX: String,
        prePID: pid_t?,
        settings: BackendSettings,
        monitor: UserTakeoverMonitor
    ) async throws {
        let axTarget = settings.effectiveCaptureBundleID
        let budget: TimeInterval = action.kind == .openApp ? 0.55 : 0.24
        let start = ProcessInfo.processInfo.systemUptime
        let expectedBundle = action.kind == .openApp ? (action.value ?? "") : ""
        while true {
            try Task.checkCancellation()
            if monitor.checkTakeover() { throw ExecutionInterruption.userTakeover }
            let activeBounds = CGDisplayBounds(ScreenCaptureService.currentActiveDisplayID())
            let snapshot = await Task.detached(priority: .userInitiated) {
                AccessibilityContext.capture(
                    bundleID: axTarget,
                    screenBounds: activeBounds,
                    includeDock: false,
                    deadlineBudget: 0.18
                )
            }.value
            let changed: Bool
            if action.kind == .openApp && !expectedBundle.isEmpty {
                changed = snapshot.appBundleID?.caseInsensitiveCompare(expectedBundle) == .orderedSame
            } else {
                changed = AccessibilityContext.changes(from: preAX, to: snapshot.summaryText) != nil
                    || (prePID != nil && snapshot.appPID != nil && snapshot.appPID != prePID)
            }
            if changed {
                self.prefetchedAX = (snapshot, axTarget, activeBounds, Date())
                try await ActionExecutor.sleepCheckingTakeover(seconds: 0.04, monitor: monitor)
                return
            }
            if ProcessInfo.processInfo.systemUptime - start >= budget {
                self.prefetchedAX = (snapshot, axTarget, activeBounds, Date())
                return
            }
            try await ActionExecutor.sleepCheckingTakeover(seconds: 0.045, monitor: monitor)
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
        let baseConfirmTitle = settings.isEnglish ? "Confirm" : "确认执行"
        let confirmButton = alert.addButton(withTitle: countdownSeconds > 0 ? "\(baseConfirmTitle) (\(countdownSeconds)s)" : baseConfirmTitle)
        alert.addButton(withTitle: settings.isEnglish ? "Skip" : "跳过")
        alert.addButton(withTitle: settings.isEnglish ? "Cancel" : "取消")

        var countdownTimer: Timer?
        if countdownSeconds > 0 {
            confirmButton.isEnabled = false
            var remaining = countdownSeconds
            let timer = Timer(timeInterval: 1.0, repeats: true) { t in
                remaining -= 1
                if remaining > 0 {
                    confirmButton.title = "\(baseConfirmTitle) (\(remaining)s)"
                } else {
                    confirmButton.title = baseConfirmTitle
                    confirmButton.isEnabled = true
                    t.invalidate()
                }
            }
            RunLoop.main.add(timer, forMode: .modalPanel)
            countdownTimer = timer
        }

        self.activeConfirmationAlert = alert
        let response = alert.runModal()
        countdownTimer?.invalidate()
        self.activeConfirmationAlert = nil
        guard self.taskRevision == revision else { return .cancel }
        switch response {
        case .alertFirstButtonReturn: return .approve
        case .alertSecondButtonReturn: return .skip
        default: return .cancel
        }
    }
}
