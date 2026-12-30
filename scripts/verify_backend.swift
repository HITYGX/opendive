import AppKit
import Foundation

// In-repo backend regression suite for Skydive Lite.
// Run via: ./scripts/run_backend_tests.sh

enum InputModeOption: String, CaseIterable { case dryRun = "预演", background = "后台", drive = "接管", guide = "引导" }
enum ExecutionDelayOption: String, CaseIterable { case adaptive = "智能", none = "无延迟", ms200 = "0.2 秒", ms500 = "0.5 秒", s1 = "1.0 秒", s2 = "2.0 秒", s3 = "3.0 秒", custom = "自定义" }
enum PointerSpeedOption: String, CaseIterable { case slow = "慢速", normal = "标准", fast = "快速" }
struct ModelProviderPreset {
    let id: String; let requiresKey: Bool
    static func find(_ id: String) -> ModelProviderPreset {
        ModelProviderPreset(id: id, requiresKey: id != "local" && id != "custom")
    }
}

final class SequenceCapturer: ScreenCapturing, @unchecked Sendable {
    private let lock = NSLock()
    private var frames: [Data]
    private let delayNs: UInt64
    init(_ frames: [Data], delayNs: UInt64 = 0) { self.frames = frames; self.delayNs = delayNs }
    func capture(settings: BackendSettings, secureFieldRects: [CGRect]) async throws -> CapturedFrame {
        if delayNs > 0 { try await Task.sleep(nanoseconds: delayNs) }
        let bytes = lock.withLock { () -> Data in
            if frames.count > 1 { return frames.removeFirst() }
            return frames.first ?? Data([0xFF, 0xD8, 0xFF, 0xD9])
        }
        return CapturedFrame(
            jpegData: bytes,
            imageSize: CGSize(width: 100, height: 100),
            screenBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
            timestamp: Date(),
            target: CapturedTarget(displayID: 1, appPID: 1234, windowNumber: 42, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
        )
    }
}

struct StaticProvider: ModelProvider {
    let planToReturn: Plan
    func testConnection(config: ProviderConfig) async throws -> ConnectionCheckResult { .init(latencyMs: 1) }
    func fetchModels(config: ProviderConfig) async throws -> [String] { ["mock"] }
    func plan(config: ProviderConfig, task: String, accessibilityTree: String, screenshotJPEG: Data) async throws -> Plan { planToReturn }
}

final class SequenceAX: AccessibilityProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var texts: [String]
    init(_ texts: [String]) { self.texts = texts }
    func capture(bundleID: String, screenBounds: CGRect?) -> AccessibilitySnapshotResult {
        let t = lock.withLock { () -> String in
            if texts.count > 1 { return texts.removeFirst() }
            return texts.first ?? "App: Test"
        }
        return AccessibilitySnapshotResult(summaryText: t, secureFieldRects: [])
    }
}

@MainActor final class MockTTS: SpeechSynthesizing {
    func speak(_ text: String?, settings: BackendSettings) {}
    func stop() {}
}

struct MockPerms: PermissionChecking {
    var hasAccessibility = true
    var hasScreenRecording = true
    func verifyCapturePermission() throws {}
    func verifyAutomationPermission() throws {}
}

final class FeedbackProvider: ModelProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    var receivedSteps: [String] { lock.withLock { steps } }
    func testConnection(config: ProviderConfig) async throws -> ConnectionCheckResult { .init(latencyMs: 0) }
    func fetchModels(config: ProviderConfig) async throws -> [String] { [] }
    func plan(config: ProviderConfig, task: String, accessibilityTree: String, screenshotJPEG: Data) async throws -> Plan {
        Plan(summary: "fixture", actions: [], done: true)
    }
    func planStreaming(config: ProviderConfig, task: String, accessibilityTree: String, screenshotJPEG: Data,
                       previousSteps: [String], onPartialFeedback: @escaping @Sendable (String) -> Void) async throws -> Plan {
        lock.withLock { steps = previousSteps }
        return Plan(summary: "fixture", actions: [], done: true)
    }
}

@main
struct BackendRegressionRunner {
    @MainActor
    static func main() async {
        var pass = 0
        var fail = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            if ok { pass += 1; print("  [PASS] \(name)") }
            else { fail += 1; print("  [FAIL] \(name) \(detail)") }
        }

        var settings = BackendSettings.current()
        settings.inputMode = InputModeOption.drive.rawValue
        settings.allowDriveMode = true
        settings.executionDelay = ExecutionDelayOption.none.rawValue
        settings.pauseWhenPointerMoves = false
        settings.privateMode = true

        // 1. Panel hide/restore + maxTurnsReached + step history preserved on turn limit
        var hideCalled = 0; var restoreCalled = 0
        var recordedHistory: [String] = []
        let s1 = TaskSessionCoordinator(
            screenCapturer: SequenceCapturer([Data([1, 2]), Data([3, 4])]),
            accessibilityProvider: SequenceAX(["App: Test"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in },
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var state1: TaskSessionState = .idle
        let unfinishedPlan = Plan(summary: "step 1", actions: [PlannedAction(kind: .type, value: "FIRST")], reply: nil, done: false)
        s1.executePlan(
            unfinishedPlan,
            settings: settings,
            activateTarget: {},
            onBeforeActionExecution: { hideCalled += 1 },
            onAfterActionExecution: { restoreCalled += 1 },
            onActionExecuted: { recordedHistory.append($0) },
            onStateChange: { st, _ in state1 = st },
            onLog: { _ in },
            onContinueNextTurn: nil
        )
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("执行前隐藏悬浮窗 & 结束后恢复", hideCalled == 1 && restoreCalled == 1, "hide=\(hideCalled), restore=\(restoreCalled)")
        check("done=false 达上限进入 .maxTurnsReached", state1 == .maxTurnsReached, "got \(state1)")
        check("达到轮次上限时不丢失最后一轮执行历史", recordedHistory.count == 1, "history=\(recordedHistory)")

        // 2. Window moved -> triggers automatic re-observation instead of clicking stale coordinates
        var replanTriggered = 0
        var staleClicks = 0
        let sMoved = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: Plan(summary: "click", actions: [PlannedAction(kind: .click, x: 0.5, y: 0.5)], done: true)) },
            screenCapturer: SequenceCapturer([Data([1])]),
            accessibilityProvider: SequenceAX(["App: Test"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in staleClicks += 1 },
            targetFocuser: { _ in },
            targetValidator: { _ in throw AgentError.targetWindowMoved("窗口移动了 120pt") }
        )
        var pMoved: Plan?
        sMoved.startPlanning(taskText: "点击", settings: settings, apiKey: "k", activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { p, _ in pMoved = p }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let p = pMoved {
            sMoved.executePlan(p, settings: settings, activateTarget: {}, onStateChange: { _, _ in }, onLog: { _ in }, onContinueNextTurn: { replanTriggered += 1 })
            try? await Task.sleep(nanoseconds: 150_000_000)
        }
        check("P1#1 窗口移动触发重新观察规划且不点击旧坐标", replanTriggered == 1 && staleClicks == 0, "replan=\(replanTriggered), clicks=\(staleClicks)")

        // 3. Window closed BETWEEN step 1 and step 2 -> aborts step 2 cleanly
        var focusChecks = 0
        var stepsRan = 0
        let sMidClose = TaskSessionCoordinator(
            providerResolver: { _ in
                StaticProvider(planToReturn: Plan(
                    summary: "2 steps",
                    actions: [PlannedAction(kind: .click, x: 0.5, y: 0.5), PlannedAction(kind: .type, value: "HELLO")],
                    done: true
                ))
            },
            screenCapturer: SequenceCapturer([Data([1])]),
            accessibilityProvider: SequenceAX(["App: Test"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in stepsRan += 1 },
            targetFocuser: { _ in },
            targetValidator: { _ in
                focusChecks += 1
                // The first step is valid; the target disappears before the second.
                if focusChecks >= 2 { throw AgentError.targetWindowUnavailable("步骤间窗口关闭") }
            }
        )
        var midCloseState: TaskSessionState = .idle
        var pMid: Plan?
        sMidClose.startPlanning(taskText: "两步操作", settings: settings, apiKey: "k", activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { p, _ in pMid = p }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let p = pMid {
            sMidClose.executePlan(p, settings: settings, activateTarget: {}, onStateChange: { st, _ in midCloseState = st }, onLog: { _ in })
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        if case .failed = midCloseState {
            check("P1#2 步骤间窗口关闭立即中止后续动作", stepsRan == 1, "stepsRan=\(stepsRan)")
        } else {
            check("P1#2 步骤间窗口关闭立即中止后续动作", false, "state=\(midCloseState), stepsRan=\(stepsRan)")
        }

        // 4. Pause & resume strictly executes FIRST -> SECOND without repeating FIRST
        var seq: [String] = []
        var pauseHistory: [String] = []
        let sResume = TaskSessionCoordinator(
            screenCapturer: SequenceCapturer([Data([1]), Data([2])]),
            accessibilityProvider: SequenceAX(["App: Test"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { action, _, _, _, _ in seq.append(action.value ?? "") },
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var twoStepSettings = settings
        twoStepSettings.executionDelay = ExecutionDelayOption.ms500.rawValue
        let twoStepPlan = Plan(
            summary: "two steps",
            actions: [PlannedAction(kind: .type, value: "FIRST"), PlannedAction(kind: .type, value: "SECOND")],
            reply: nil,
            done: true
        )
        sResume.executePlan(twoStepPlan, settings: twoStepSettings, activateTarget: {}, onActionExecuted: { pauseHistory.append($0) }, onStateChange: { _, _ in }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 120_000_000)
        let resumeIdx = sResume.pausedActionIndex
        sResume.cancelAll { _, _ in }
        let historyAtPause = pauseHistory.count
        sResume.executePlan(twoStepPlan, startingAt: resumeIdx, settings: settings, activateTarget: {}, onActionExecuted: { pauseHistory.append($0) }, onStateChange: { _, _ in }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 150_000_000)
        check("暂停恢复严格顺序 FIRST -> SECOND", seq == ["FIRST", "SECOND"], "got \(seq)")
        check("暂停前已完成动作已即时写入历史", historyAtPause == 1 && pauseHistory.count == 2, "atPause=\(historyAtPause), total=\(pauseHistory.count)")

        // 5. Pixel-only noise (JPEG changed, AX unchanged) -> .completedUnverified (NOT .completed)
        let sPixelNoise = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: Plan(summary: "click", actions: [PlannedAction(kind: .click, x: 0.5, y: 0.5)], done: true)) },
            screenCapturer: SequenceCapturer([Data([0x01]), Data([0x02])]),
            accessibilityProvider: SequenceAX(["SameAX", "SameAX", "SameAX"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in },
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var noiseState: TaskSessionState = .idle
        var pNoise: Plan?
        sPixelNoise.startPlanning(taskText: "时钟跳动", settings: settings, apiKey: "k", activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { p, _ in pNoise = p }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let p = pNoise {
            sPixelNoise.executePlan(p, settings: settings, activateTarget: {}, onStateChange: { st, _ in noiseState = st }, onLog: { _ in })
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        check("P2#3 仅像素变化但控件结构未变 -> .completedUnverified", noiseState == .completedUnverified, "got \(noiseState)")

        // 6. AX changes (including error dialogs) do not prove task completion
        let sAXChanged = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: Plan(summary: "click", actions: [PlannedAction(kind: .click, x: 0.5, y: 0.5)], done: true)) },
            screenCapturer: SequenceCapturer([Data([0x01]), Data([0x02])]),
            accessibilityProvider: SequenceAX(["BeforeAX", "BeforeAX", "AfterAX: Dialog Opened"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in },
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var axChangedState: TaskSessionState = .idle
        var pAX: Plan?
        sAXChanged.startPlanning(taskText: "点击打开对话框", settings: settings, apiKey: "k", activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { p, _ in pAX = p }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 100_000_000)
        if let p = pAX {
            sAXChanged.executePlan(p, settings: settings, activateTarget: {}, onStateChange: { st, _ in axChangedState = st }, onLog: { _ in })
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        check("AX 变化仍需确认任务结果 -> .completedUnverified", axChangedState == .completedUnverified, "got \(axChangedState)")

        // 7. Stop after dispatch while the task is waiting to sample AX.
        let sCancelVerify = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: Plan(summary: "click", actions: [PlannedAction(kind: .click, x: 0.5, y: 0.5)], done: true)) },
            screenCapturer: SequenceCapturer([Data([0x01])]),
            accessibilityProvider: SequenceAX(["BeforeAX", "BeforeAX", "AfterAX"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in },
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var cancelVerifyState: TaskSessionState = .idle
        var pCancel: Plan?
        sCancelVerify.startPlanning(taskText: "慢验证取消", settings: settings, apiKey: "k", activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { p, _ in pCancel = p }, onLog: { _ in })
        try? await Task.sleep(nanoseconds: 450_000_000)
        if let p = pCancel {
            sCancelVerify.executePlan(p, settings: settings, activateTarget: {}, onStateChange: { st, _ in cancelVerifyState = st }, onLog: { _ in })
            try? await Task.sleep(for: .milliseconds(30))
            sCancelVerify.cancelAll { st, _ in cancelVerifyState = st }
            try? await Task.sleep(nanoseconds: 450_000_000)
        }
        check("P2#4 动作发送后停止，状态不会被结果提示覆盖", cancelVerifyState == .cancelled, "got \(cancelVerifyState)")

        // 8. Unsupported key throws error
        let sBadKey = TaskSessionCoordinator(
            screenCapturer: SequenceCapturer([Data([1])]),
            accessibilityProvider: SequenceAX(["App"]),
            speechPlayback: MockTTS(),
            permissions: MockPerms(),
            targetFocuser: { _ in },
            targetValidator: { _ in }
        )
        var badKeyState: TaskSessionState = .idle
        sBadKey.executePlan(
            Plan(summary: "bad key", actions: [PlannedAction(kind: .key, value: "NON_EXISTENT_KEY")], done: true),
            settings: settings,
            activateTarget: {},
            onStateChange: { st, _ in badKeyState = st },
            onLog: { _ in }
        )
        try? await Task.sleep(nanoseconds: 150_000_000)
        if case .failed = badKeyState { check("不支持的按键抛出错误", true) }
        else { check("不支持的按键抛出错误", false, "got \(badKeyState)") }

        // Opening a window or switching apps must never focus the old target again or
        // send the next planned input before a fresh observation.
        for scenario in ["新窗口", "切换应用"] {
            var changedTarget = false
            var focuses = 0
            var replans = 0
            var sent: [ActionKind] = []
            var history: [String] = []
            let switchedPlan = Plan(summary: scenario, actions: [
                PlannedAction(kind: .hotkey, value: scenario == "新窗口" ? "cmd+n" : "cmd+tab"),
                PlannedAction(kind: .type, value: "must re-observe first")
            ], done: true)
            let switched = TaskSessionCoordinator(
                providerResolver: { _ in StaticProvider(planToReturn: switchedPlan) },
                screenCapturer: SequenceCapturer([Data([1])]),
                accessibilityProvider: SequenceAX(["Original window"]),
                speechPlayback: MockTTS(), permissions: MockPerms(),
                actionRunner: { action, _, _, _, _ in
                    sent.append(action.kind)
                    changedTarget = true
                },
                targetFocuser: { _ in focuses += 1 },
                targetValidator: { _ in
                    if changedTarget { throw AgentError.targetContextChanged(scenario) }
                }
            )
            var ready: Plan?
            switched.startPlanning(taskText: "open then type", settings: settings, apiKey: "k",
                activateTarget: {}, onStateChange: { _, _ in },
                onPlanReady: { p, _ in ready = p }, onLog: { _ in })
            try? await Task.sleep(for: .milliseconds(100))
            if let ready {
                switched.executePlan(ready, settings: settings, activateTarget: {},
                    onActionExecuted: { history.append($0) }, onStateChange: { _, _ in },
                    onLog: { _ in }, onContinueNextTurn: { replans += 1 })
                try? await Task.sleep(for: .milliseconds(300))
            }
            check("\(scenario)后重新观察，不抢回旧焦点或发送旧输入",
                focuses == 0 && sent == [.hotkey] && replans == 1 && history.count == 1,
                "focuses=\(focuses), sent=\(sent), replans=\(replans)")
            switched.shutdown()
        }

        var fastPathInvoked = false
        var fastPathTarget: CapturedTarget?
        var focusedWindows: [CGWindowID] = []
        let fast = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: unfinishedPlan) },
            screenCapturer: SequenceCapturer([Data([1])]),
            accessibilityProvider: SequenceAX(["Original window"]),
            speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { _, _, target, _, _ in
                fastPathInvoked = true
                fastPathTarget = target
            },
            targetFocuser: { target in
                if let id = target?.windowNumber { focusedWindows.append(id) }
            },
            targetValidator: { _ in }
        )
        await withCheckedContinuation { (ready: CheckedContinuation<Void, Never>) in
            fast.startPlanning(taskText: "observe current document", settings: settings, apiKey: "",
                activateTarget: {}, onStateChange: { _, _ in },
                onPlanReady: { _, _ in ready.resume() }, onLog: { _ in })
        }
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            fast.startPlanning(taskText: "copy", settings: settings, apiKey: "", activateTarget: {},
                onStateChange: { _, _ in }, onPlanReady: { plan, _ in
                    fast.executePlan(plan, settings: settings, activateTarget: {},
                        onStateChange: { state, _ in
                            if !state.isBusy { finished.resume() }
                        }, onLog: { _ in })
                }, onLog: { _ in })
        }
        check("瞬时复制不继承上轮窗口", fastPathInvoked && fastPathTarget == nil && focusedWindows.isEmpty)
        fast.shutdown()

        var adaptiveSettings = settings
        adaptiveSettings.executionDelay = ExecutionDelayOption.adaptive.rawValue
        check("智能延迟按动作调整，保留手动配置",
            adaptiveSettings.stepDelay(after: .click, before: .type) > adaptiveSettings.stepDelay(after: .type, before: .key)
            && adaptiveSettings.stepDelay(after: .wait, before: .click) == 0
            && twoStepSettings.stepDelay(after: .click, before: .type) == 0.5)

        // 9. Non-empty ScreenCaptureRing cache: mismatched display returns nil, matching display returns frame
        let fakeFrame = CapturedFrame(
            jpegData: Data([0xFF, 0xD8]),
            imageSize: CGSize(width: 1280, height: 720),
            screenBounds: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            timestamp: Date(),
            target: CapturedTarget(displayID: 77, appPID: 555, windowNumber: 88, windowFrame: CGRect(x: 10, y: 10, width: 500, height: 400))
        )
        ScreenCaptureRing.shared.setCachedFrameForTesting(fakeFrame)
        let mismatch = ScreenCaptureRing.shared.latestFreshFrame(maxAge: 2.5, expectedDisplayID: 99)
        let exactHit = ScreenCaptureRing.shared.latestFreshFrame(maxAge: 2.5, expectedDisplayID: 77)
        ScreenCaptureRing.shared.setCachedFrameForTesting(nil)
        check("非空缓存显示器不匹配返回 nil", mismatch == nil)
        check("非空缓存显示器匹配命中且保留窗口绑定", exactHit?.target.windowNumber == 88 && exactHit?.target.appPID == 555)

        // An action can run before the result metadata arrives.
        let (events, feed) = PlanEventStream.makeStream()
        let live = LivePlan(events: events, cancel: { feed.finish() })
        let click = PlannedAction(kind: .click, x: 0.5, y: 0.5)
        let placeholder = Plan(summary: "", actions: [], done: false)
        let (executed, record) = AsyncStream<ActionKind>.makeStream()
        var dispatches: [ActionKind] = []
        let streamSession = TaskSessionCoordinator(
            speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { action, _, _, _, _ in
                dispatches.append(action.kind)
                record.yield(action.kind)
            }, targetFocuser: { _ in }, targetValidator: { _ in }
        )
        var streamingState: TaskSessionState = .planning
        streamSession.executePlan(placeholder, livePlan: live, settings: settings, activateTarget: {},
            onStateChange: { state, _ in streamingState = state }, onLog: { _ in })
        var decoder = PlanDocumentDecoder()
        let send: (PlanStreamEvent) throws -> Void = { _ = feed.yield($0) }
        try! decoder.append(#"{ "actions" : [{"type":"click","x":0.5"#, emit: send)
        check("流式动作分片不会提前入队", decoder.actionCount == 0)
        try! decoder.append(",\"y\":0.5}", emit: send)
        check("完整对象仍须等到数组分隔符", decoder.actionCount == 0)
        try! decoder.append("]", emit: send)
        var acknowledgements = executed.makeAsyncIterator()
        // Cut off the wait if the consumer is broken, so a failed test exits.
        let watchdog = Task {
            try? await Task.sleep(for: .seconds(2))
            record.finish()
        }
        let first = await acknowledgements.next()
        check("首条完整动作在结果字段到达前执行", first == .click && streamingState.isBusy)
        streamSession.cancelAll { state, _ in streamingState = state }
        feed.yield(.action(click))
        feed.yield(.finished(Plan(summary: "done", actions: [], done: true)))
        feed.finish()
        try? await Task.sleep(for: .milliseconds(50))
        check("流式任务停止后不会执行剩余动作", dispatches == [.click] && streamingState == .cancelled)
        watchdog.cancel()
        var truncated = PlanDocumentDecoder()
        try! truncated.append(#"{"actions":[{"type":"key","value":"return"}"#, emit: send)
        check("缺少数组分隔符的动作不会执行", (try? truncated.finish()) == nil && truncated.actionCount == 0)

        let document = #"{"actions":[{"type":"type","value":"说 \"ok\" [ } ]"}],"result":{"done":false,"summary":"继续"}}"#
        var escaped = PlanDocumentDecoder()
        var values: [String] = []
        for character in document {
            try! escaped.append(String(character)) { event in
                if case .action(let action) = event, let value = action.value { values.append(value) }
            }
        }
        check("逐字符分块正确处理中文、转义引号及括号",
              values == ["说 \"ok\" [ } ]"] && (try? escaped.finish().done) == false)

        for (name, source) in [
            ("双层动作数组", #"{"actions":[[{"type":"key","value":"tab"}]],"result":{"done":false,"summary":"继续"}}"#),
            ("多个嵌套动作组", #"{"actions":[[],[{"type":"key","value":"tab"}],[[{"type":"type","value":"你好"}]]],"result":{"done":false,"summary":"继续"}}"#)
        ] {
            var parser = PlanDocumentDecoder()
            var kinds: [ActionKind] = []
            do {
                for character in source {
                    try parser.append(String(character)) {
                        if case .action(let a) = $0 { kinds.append(a.kind) }
                    }
                }
                let result = try parser.finish()
                check("\(name)逐字符流式兼容", kinds.first == .key && !result.isTaskComplete)
            } catch { check("\(name)逐字符流式兼容", false, error.localizedDescription) }
        }
        for source in [
            #"{"actions":[["tab"]],"result":{"done":true,"summary":"bad"}}"#,
            #"{"actions":[[{"type":"click","x":2,"y":0.5}]],"result":{"done":true,"summary":"bad"}}"#,
            #"{"actions":[[{"type":"key","value":""}]],"result":{"done":true,"summary":"bad"}}"#,
            #"{"actions":[[[[[]]]]],"result":{"done":true,"summary":"bad"}}"#
        ] {
            var parser = PlanDocumentDecoder()
            var emitted = 0
            do {
                try parser.append(source) { _ in emitted += 1 }
                _ = try parser.finish()
                check("异常嵌套动作不会执行", false)
            } catch { check("异常嵌套动作不会执行", emitted == 0) }
        }
        var bounded = PlanDocumentDecoder()
        var boundedActions = 0
        do {
            let action = #"{"type":"key","value":"tab"}"#
            try bounded.append("{\"actions\":[[" + Array(repeating: action, count: 7).joined(separator: ",") + "]]}") { _ in boundedActions += 1 }
            check("嵌套数组仍限制六个动作", false)
        } catch { check("嵌套数组仍限制六个动作", boundedActions == 6) }

        let schema = OpenAICompatibleProvider.actionResponseFormat
        let encodedSchema = try! JSONSerialization.data(withJSONObject: schema, options: .sortedKeys)
        let schemaString = String(decoding: encodedSchema, as: UTF8.self)
        check("结构化输出限制动作对象且 actions 排在 result 前",
              schemaString.contains("\"strict\":true") && schemaString.contains("\"anyOf\"")
              && schemaString.range(of: "\"actions\"")!.lowerBound < schemaString.range(of: "\"result\"")!.lowerBound)

        let (transitionEvents, transitionFeed) = PlanEventStream.makeStream()
        transitionFeed.yield(.action(PlannedAction(kind: .click, target: "新聊天", x: 0.1, y: 0.2)))
        // No result or EOF: a UI transition must not wait for the producer.
        var transitionReplans = 0
        var transitionHistory: [String] = []
        let transitionSession = TaskSessionCoordinator(speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in }, targetFocuser: { _ in }, targetValidator: { _ in })
        let transitionStart = ProcessInfo.processInfo.systemUptime
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            transitionSession.executePlan(placeholder,
                livePlan: LivePlan(events: transitionEvents, cancel: { transitionFeed.finish() }), settings: settings,
                activateTarget: {}, onActionExecuted: { transitionHistory.append($0) }, onStateChange: { _, _ in },
                onLog: { _ in }, onContinueNextTurn: { transitionReplans += 1; finished.resume() })
        }
        check("界面切换后立即刷新且不等模型总结或剩余动作",
              transitionReplans == 1 && transitionHistory.count == 1
                && ProcessInfo.processInfo.systemUptime - transitionStart < 0.5)
        transitionSession.shutdown()

        var recovered = 0
        var recoveryDispatches: [String] = []
        var recoveryHistory: [String] = []
        let recoverySession = TaskSessionCoordinator(speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { action, _, _, _, _ in recoveryDispatches.append(action.value ?? "") },
            targetFocuser: { _ in }, targetValidator: { _ in })
        let (brokenEvents, brokenFeed) = PlanEventStream.makeStream()
        brokenFeed.yield(.action(PlannedAction(kind: .key, value: "tab")))
        brokenFeed.finish(throwing: ProviderError.invalidResponse("fixture truncated result"))
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            recoverySession.executePlan(placeholder, livePlan: LivePlan(events: brokenEvents, cancel: {}), settings: settings,
                activateTarget: {}, onActionExecuted: { recoveryHistory.append($0) },
                onStateChange: { _, _ in }, onLog: { _ in }, onContinueNextTurn: {
                    recovered += 1; finished.resume()
                })
        }
        check("格式错误刷新观察且不重放已执行动作",
              recovered == 1 && recoveryDispatches == ["tab"] && recoveryHistory.count == 1)
        for attempt in 2...3 {
            let (failedEvents, failedFeed) = PlanEventStream.makeStream()
            failedFeed.finish(throwing: ProviderError.invalidResponse("fixture"))
            var terminalFailure = false
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                recoverySession.executePlan(placeholder, livePlan: LivePlan(events: failedEvents, cancel: {}), settings: settings,
                    activateTarget: {}, onStateChange: { state, _ in
                        if case .failed = state { terminalFailure = true; finished.resume() }
                    }, onLog: { _ in }, onContinueNextTurn: { recovered += 1; finished.resume() })
            }
            check("格式自动恢复第 \(attempt) 次有界", attempt == 2 ? recovered == 2 && !terminalFailure : recovered == 2 && terminalFailure)
        }
        recoverySession.shutdown()

        var traceSettings = settings
        traceSettings.privateMode = false
        let batch = Plan(summary: "batch", actions: [PlannedAction(kind: .type, value: "你好"),
            PlannedAction(kind: .key, value: "tab"), PlannedAction(kind: .key, value: "tab")], done: true)
        var batchTimes: [TimeInterval] = []
        let batchSession = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: batch) },
            screenCapturer: SequenceCapturer([Data([1])], delayNs: 300_000_000),
            accessibilityProvider: SequenceAX(["App: fixture"]), speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in batchTimes.append(ProcessInfo.processInfo.systemUptime) },
            targetFocuser: { _ in }, targetValidator: { _ in })
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            batchSession.startPlanning(taskText: "fixture batch", settings: traceSettings, apiKey: "", activateTarget: {},
                onStateChange: { _, _ in }, onPlanReady: { plan, _ in
                    batchSession.executePlan(plan, settings: traceSettings, activateTarget: {}, onStateChange: { state, _ in
                        if state == .completedUnverified { finished.resume() }
                    }, onLog: { _ in })
                }, onLog: { _ in })
        }
        check("开启日志后连续动作不等待每步截图或隐藏延迟",
              batchTimes.count == 3 && batchTimes.last! - batchTimes.first! < 0.12,
              "elapsed=\(batchTimes.last! - batchTimes.first!)")
        batchSession.shutdown()

        if let server = ProcessInfo.processInfo.environment["SKYDIVE_PLAN_FIXTURE_URL"] {
            for scenario in ["stream", "partial", "buffered", "legacy", "array", "messageArray", "nested", "rejectOptions", "rejectOptions"] {
                let config = ProviderConfig(providerID: "local", endpoint: "\(server)/\(scenario)",
                    model: "gpt-6-fixture", apiKey: "", visionDetail: "自动")
                let live = OpenAICompatibleProvider.shared.streamActions(config: config, task: "fixture",
                    accessibilityTree: "", screenshotJPEG: Data([0]), previousSteps: [])
                var keys: [String] = []
                var ended = false
                var failed = false
                do {
                    for try await event in live.events {
                        switch event {
                        case .action(let action): keys.append(action.value ?? "")
                        case .finished: ended = true
                        }
                    }
                } catch { failed = true }
                switch scenario {
                case "legacy":
                    check("HTTP 旧协议响应被拒绝且没有动作", keys.isEmpty && !ended && failed)
                case "partial":
                    check("HTTP 已入队动作后格式错误不重试或重放", keys == ["tab"] && !ended && failed)
                default:
                    check("HTTP 新协议正常完成（\(scenario)）", keys == ["tab"] && ended && !failed)
                }
            }
        }

        let codexApp = LocalApplication(bundleID: "com.openai.codex", name: "ChatGPT",
            url: URL(fileURLWithPath: "/Applications/ChatGPT.app"))
        let codeApp = LocalApplication(bundleID: "com.microsoft.VSCode", name: "Code",
            url: URL(fileURLWithPath: "/Applications/Visual Studio Code.app"))
        let appList = [codexApp, codeApp]
        check("Codex 名称映射到本机实际 bundle ID",
              LocalApplications.resolve("Codex", in: appList) == codexApp
              && LocalApplications.resolve("com.openai.codex", in: appList) == codexApp)
        check("本机多步任务先直接打开 Codex，不误匹配 Code",
              LocalApplications.openingTarget(in: "打开本机的Codex，新建一个会话然后选择本机", apps: appList) == codexApp
              && LocalApplications.openingTarget(in: "open Codex and create a chat", apps: appList) == codexApp
              && LocalApplications.openingTarget(in: "打开Code新建文件", apps: appList) == codeApp)
        check("远程任务与未知应用不套用本机打开规则",
              LocalApplications.openingTarget(in: "打开远程电脑的Codex", apps: appList) == nil
              && LocalApplications.openingTarget(in: "打开CodexPlus", apps: appList) == nil
              && LocalApplications.resolve("/tmp/unknown.app", in: appList) == nil)
        var openingDecoder = PlanDocumentDecoder()
        var openingActions: [PlannedAction] = []
        do {
            try openingDecoder.append(#"{"actions":[{"type":"open_app","value":"com.openai.codex","risk":"low"}],"result":{"done":false,"summary":"打开本机 Codex"}}"#) {
                if case .action(let a) = $0 { openingActions.append(a) }
            }
            _ = try openingDecoder.finish()
            check("流式协议支持本机应用激活并要求重新观察",
                  openingActions.first?.kind == .openApp && openingActions.first?.value == "com.openai.codex"
                  && TaskSessionCoordinator.requiresObservation(after: openingActions[0]))
        } catch { check("流式协议支持本机应用激活并要求重新观察", false, error.localizedDescription) }
        do {
            var dispatched = 0; var activationRequests = 0; var nextObservations = 0
            var appCaptureSettings = settings
            appCaptureSettings.sharedCaptureSource = "app"
            appCaptureSettings.sharedCaptureApp = "com.openai.codex"
            let openWithoutFocus = TaskSessionCoordinator(
                screenCapturer: SequenceCapturer([Data([1])]), accessibilityProvider: SequenceAX(["Codex"]),
                speechPlayback: MockTTS(), permissions: MockPerms(),
                actionRunner: { action, _, _, _, _ in if action.kind == .openApp { dispatched += 1 } },
                targetValidator: { _ in })
            openWithoutFocus.executePlan(
                Plan(summary: "open", actions: [PlannedAction(kind: .openApp, value: "com.openai.codex")], done: false),
                settings: appCaptureSettings,
                activateTarget: { activationRequests += 1; throw AgentError.targetWindowUnavailable("focus denied") },
                onStateChange: { _, _ in }, onLog: { _ in },
                onContinueNextTurn: { nextObservations += 1 })
            try? await Task.sleep(for: .milliseconds(180))
            check("app-scoped API task does not fail before open_app due to foreground focus",
                  dispatched == 1 && activationRequests == 0 && nextObservations == 1,
                  "dispatch=\(dispatched), activate=\(activationRequests), observe=\(nextObservations)")
            openWithoutFocus.shutdown()
        }

        do {
            var decoder = PlanDocumentDecoder()
            var actions: [PlannedAction] = []
            try decoder.append(#"{"actions":[{"type":"focus_element","element_id":"snapshot.1","target":"消息"},{"type":"type","element_id":"snapshot.1","target":"消息","value":"你好"}],"result":{"done":false,"summary":"输入后观察"}}"#) {
                if case .action(let action) = $0 { actions.append(action) }
            }
            _ = try decoder.finish()
            check("API 控件编号通过流式协议保留，聚焦后允许连续输入",
                  actions.count == 2 && actions.allSatisfy { $0.elementID == "snapshot.1" }
                  && !TaskSessionCoordinator.requiresObservation(after: actions[0]))
        } catch { check("API 动作协议", false, error.localizedDescription) }
        check("模型协议示例明确区分 key 和 hotkey",
            OpenAICompatibleProvider.actionResponseFormat["type"] != nil)
        do {
            let invalidKey = PlannedAction(kind: .key, value: "ctrl+l")
            if case .invalid(let message) = ActionValidator.validate(invalidKey, localApps: appList) {
                check("ctrl+l 被提示词协议和校验器拒绝为 key", message.contains("Unsupported key"))
            } else { check("ctrl+l 被提示词协议和校验器拒绝为 key", false) }
            let nullElement = PlannedAction(kind: .pressElement, elementID: "null")
            if case .invalid(let message) = ActionValidator.validate(nullElement, localApps: appList) {
                check("null 控件编号被拒绝", message.contains("placeholder") || message.contains("does not exist"))
            } else { check("null 控件编号被拒绝", false) }
        }
        do {
            var decoder = PlanDocumentDecoder()
            try decoder.append(#"{"actions":[{"type":"press_element","target":"确定"}],"result":{"done":false,"summary":""}}"#) { _ in }
            check("缺少控件编号的 API 操作被拒绝", false)
        } catch { check("缺少控件编号的 API 操作被拒绝", true) }

        do {
            check("API 操作切换界面后强制重新观察，不能执行旧计划",
            TaskSessionCoordinator.actionRequiresFreshObservation(PlannedAction(kind: .pressElement, target: "新聊天"))
            && TaskSessionCoordinator.actionRequiresFreshObservation(PlannedAction(kind: .openApp, value: "com.example.app")))
        check("API 输入按 UTF-16 选区替换，保留周围文字",
                try ActionExecutor.inserting("你好", into: "A😀B", selection: NSRange(location: 1, length: 2)) == "A你好B")
            check("AX 文本回读容忍 Electron contenteditable 的换行规范化",
                ActionExecutor.didInsertText("你好", before: "\n", after: "你好\n")
                && ActionExecutor.didInsertText("你好", before: "\n", after: "\n你好")
                && ActionExecutor.didInsertText("你好", before: "草稿", after: "草稿你好"))
            check("AX 文本回读拒绝未变化与重复旧文本",
                !ActionExecutor.didInsertText("你好", before: "草稿", after: "草稿")
                && !ActionExecutor.didInsertText("你好", before: "你好", after: "你好"))
            var value = "草稿"
            var insertCalls = 0; var setCalls = 0; var reads = 0
            try await ActionExecutor.insertText("你好", before: value, selection: NSRange(location: 2, length: 0),
                field: .init(canInsertSelection: true, read: {
                    reads += 1
                    if reads >= 3 { value = "草稿你好" }
                    return value
                }, insert: { _ in insertCalls += 1; return .success },
                setValue: { _ in setCalls += 1; return .success }, setCaret: { _ in }))
            check("已接受但延迟可见的文本只写入一次，不切换 API 重复输入",
                  value == "草稿你好" && insertCalls == 1 && setCalls == 0)
            var fallbackValue = "AB"; var caret = -1; var fallbackCalls = 0
            try await ActionExecutor.insertText("你好", before: fallbackValue, selection: NSRange(location: 1, length: 0),
                field: .init(canInsertSelection: true, read: { fallbackValue }, insert: { _ in .attributeUnsupported },
                    setValue: { fallbackValue = $0; fallbackCalls += 1; return .success }, setCaret: { caret = $0 }))
            check("选区 API 明确不支持时使用值 API，保留原文和插入位置",
                  fallbackValue == "A你好B" && caret == 3 && fallbackCalls == 1)
        } catch { check("API 文本写入回归", false, error.localizedDescription) }
        var unsafeWrites = 0
        do {
            try await ActionExecutor.insertText("你好", before: "已有草稿", selection: nil,
                field: .init(canInsertSelection: true, read: { "已有草稿" },
                    insert: { _ in unsafeWrites += 1; return .success },
                    setValue: { _ in unsafeWrites += 1; return .success }, setCaret: { _ in }))
            check("无法读取选区时不覆盖已有草稿", false)
        } catch { check("无法读取选区时不覆盖已有草稿", unsafeWrites == 0) }
        do {
            try await ActionExecutor.insertText("你好", before: "", selection: NSRange(location: 0, length: 0),
                field: .init(canInsertSelection: true, read: { "" }, insert: { _ in .cannotComplete },
                    setValue: { _ in unsafeWrites += 1; return .success }, setCaret: { _ in }))
            check("结果不确定的写入错误不会触发第二次写入", false)
        } catch { check("结果不确定的写入错误不会触发第二次写入", unsafeWrites == 0) }
        check("AX API 返回但下一轮没有界面变化时反馈未完成并禁止重复",
            TaskSessionCoordinator.unverifiedAPIFeedback(target: "新聊天", observedChange: false)?.contains("Do not repeat the same action") == true
            && TaskSessionCoordinator.unverifiedAPIFeedback(target: "新聊天", observedChange: true) == nil)
        check("API 编号目标和实际控件标签必须一致",
            ActionExecutor.bindingMatchesTarget("新聊天", label: "新聊天", title: "", detail: "")
            && !ActionExecutor.bindingMatchesTarget("删除", label: "新聊天", title: "", detail: ""))
        check("相同控件错误第二次出现时熔断重规划",
            TaskSessionCoordinator.shouldStopRepeatedExecutionFailure(
                previousFeedback: "Execution feedback: AXPress unsupported. Re-observe before choosing another target.",
                detail: "AXPress unsupported"))
        check("不同控件错误允许一次新观察",
            !TaskSessionCoordinator.shouldStopRepeatedExecutionFailure(
                previousFeedback: "Execution feedback: old. Re-observe before choosing another target.",
                detail: "new"))
        check("过期或未知控件编号不解析为其他控件", AccessibilityContext.binding(for: "old-observation.1") == nil)
        check("重新观察生成的新编号不被误判为 UI 状态变化",
            AccessibilityContext.changes(from: "[id=old.1] AXButton: 确定 @(0.1,0.2)",
                to: "[id=new.9] AXButton: 确定 @(0.1,0.2)") == nil)

        var openShortcutPlan: Plan?
        let directOpenSession = TaskSessionCoordinator(speechPlayback: MockTTS(), permissions: MockPerms(),
            applicationInventory: { appList })
        directOpenSession.startPlanning(taskText: "打开本机Codex新建会话", settings: settings, apiKey: "", activateTarget: {},
            onStateChange: { _, _ in }, onPlanReady: { p, _ in openShortcutPlan = p }, onLog: { _ in })
        check("显式打开本机应用无需模型往返即可生成第一步",
              openShortcutPlan?.actions.first?.kind == .openApp
              && openShortcutPlan?.actions.first?.value == "com.openai.codex"
              && openShortcutPlan?.done == false)
        directOpenSession.shutdown()

        let navFeedback = FeedbackProvider()
        var navDispatches = 0
        let navSession = TaskSessionCoordinator(providerResolver: { _ in navFeedback },
            screenCapturer: SequenceCapturer([Data([1])]), accessibilityProvider: SequenceAX(["UU远程 00:01", "UU远程 00:02"]),
            speechPlayback: MockTTS(), permissions: MockPerms(), actionRunner: { _, _, _, _, _ in navDispatches += 1 },
            targetFocuser: { _ in }, targetValidator: { _ in }, applicationInventory: { appList })
        for turn in 0...1 {
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                navSession.startPlanning(taskText: "fixture navigation", settings: settings, apiKey: "", turnIndex: turn,
                    activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { _, _ in finished.resume() }, onLog: { _ in })
            }
            let navPlan = Plan(summary: "switch", actions: [PlannedAction(kind: .hotkey, value: "cmd+tab")], done: false)
            var blocked = false
            await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
                navSession.executePlan(navPlan, settings: settings, activateTarget: {}, onStateChange: { state, _ in
                    if case .failed = state { blocked = true; finished.resume() }
                }, onLog: { _ in }, onContinueNextTurn: { finished.resume() })
            }
            if turn == 1 {
                check("UU 远程状态文字变化不被误判为应用切换成功，重复快捷键不会再次发送",
                      navDispatches == 1 && blocked)
                check("切换无效果反馈给下一轮，并附上可用本机应用定位方式",
                      navFeedback.receivedSteps.contains { $0.contains("did NOT change") && $0.contains("open_app") })
            }
        }
        navSession.shutdown()

        var openedFromOtherApp = false
        let nativeOpenSession = TaskSessionCoordinator(
            providerResolver: { _ in StaticProvider(planToReturn: Plan(summary: "fixture", actions: [], done: true)) },
            screenCapturer: SequenceCapturer([Data([1])]), accessibilityProvider: SequenceAX(["UU远程"]),
            speechPlayback: MockTTS(), permissions: MockPerms(), actionRunner: { _, _, _, _, _ in openedFromOtherApp = true },
            targetFocuser: { _ in throw AgentError.targetWindowUnavailable("旧远程窗口") },
            targetValidator: { _ in throw AgentError.targetContextChanged("旧远程窗口") }, applicationInventory: { appList })
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            nativeOpenSession.startPlanning(taskText: "fixture", settings: settings, apiKey: "", activateTarget: {},
                onStateChange: { _, _ in }, onPlanReady: { _, _ in
                    nativeOpenSession.executePlan(Plan(summary: "open", actions: [PlannedAction(kind: .openApp, value: "com.openai.codex")], done: false),
                        settings: settings, activateTarget: {}, onStateChange: { _, _ in }, onLog: { _ in },
                        onContinueNextTurn: { finished.resume() })
                }, onLog: { _ in })
        }
        check("打开本机应用不受旧远程窗口焦点校验阻断", openedFromOtherApp)
        nativeOpenSession.shutdown()

        check("Codex 新建及项目选择点击后必须重新观察",
            TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .click, target: "新建会话"))
            && TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .click, target: "本机"))
            && TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .click, target: "不在项目中")))
        check("已定位文本输入允许连续输入，地址栏快捷键允许批量执行",
            !TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .click, target: "AXTextArea: 消息"))
            && !TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .hotkey, value: "cmd+l"))
            && TaskSessionCoordinator.requiresObservation(after: PlannedAction(kind: .hotkey, value: "cmd+n")))

        check("隐私模式关闭任务内容记录", fast.diagnosticDirectory == nil)

        let diagnosticRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let diagnostic = ExecutionTrace(root: diagnosticRoot)
        diagnostic.record("fixture", ["step": 1])
        diagnostic.save(Data("screenshot-fixture".utf8), name: "fixture.jpg")
        await diagnostic.flush()
        let rows = try? String(contentsOf: diagnostic.directory.appendingPathComponent("events.jsonl"), encoding: .utf8)
        let screenshot = try? Data(contentsOf: diagnostic.directory.appendingPathComponent("fixture.jpg"))
        check("诊断事件及截图异步保存到同一任务目录",
            rows?.contains("fixture") == true && rows?.contains("elapsed_ms") == true
            && screenshot == Data("screenshot-fixture".utf8))
        try? FileManager.default.removeItem(at: diagnosticRoot)

        check("新聊天误落插件时拒绝点击",
            !ActionExecutor.clickTargetMatches(expected: "新聊天", actualLabels: ["插件", ""]))
        check("Codex 图标误落 Skydive Lite 或 UU远程时拒绝点击",
            !ActionExecutor.clickTargetMatches(expected: "Codex", actualLabels: ["Skydive Lite"])
            && !ActionExecutor.clickTargetMatches(expected: "Skydive Lite", actualLabels: ["UU远程"]))
        check("点击目标支持 AX 前缀、大小写及空描述",
            ActionExecutor.clickTargetMatches(expected: "AXButton: 新聊天", actualLabels: ["", "新聊天"])
            && ActionExecutor.clickTargetMatches(expected: "CODEX", actualLabels: ["Codex"])
            && ActionExecutor.clickTargetMatches(expected: nil, actualLabels: ["新聊天"]))
        let visibleScreen = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        check("隐藏或屏幕外菜单不进入观察，展开菜单可见",
            !AccessibilityContext.isVisibleMenu(frame: nil, screenBounds: visibleScreen)
            && !AccessibilityContext.isVisibleMenu(frame: .zero, screenBounds: visibleScreen)
            && !AccessibilityContext.isVisibleMenu(frame: CGRect(x: 0, y: 0, width: 100, height: 100), screenBounds: visibleScreen)
            && AccessibilityContext.isVisibleMenu(frame: CGRect(x: 1600, y: 20, width: 200, height: 300), screenBounds: visibleScreen))
        check("控件摘要跳过无意义容器，保留按钮和输入框",
            !AccessibilityContext.shouldDescribe(role: "AXGroup")
            && AccessibilityContext.shouldDescribe(role: "AXButton")
            && AccessibilityContext.shouldDescribe(role: "AXTextArea"))

        var clickHistory: [String] = []
        let clickFeedbackSession = TaskSessionCoordinator(speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in
                ActionExecutor.onClickFeedback?("Actual click hit AXButton: 新聊天")
            }, targetFocuser: { _ in }, targetValidator: { _ in })
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            clickFeedbackSession.executePlan(Plan(summary: "fixture", actions: [click], done: false), settings: settings,
                activateTarget: {}, onActionExecuted: { clickHistory.append($0) },
                onStateChange: { state, _ in if !state.isBusy { finished.resume() } }, onLog: { _ in })
        }
        check("实际命中控件进入下一轮执行历史", clickHistory.first?.contains("Actual click hit AXButton: 新聊天") == true)
        clickFeedbackSession.shutdown()

        let feedbackProvider = FeedbackProvider()
        let rejectedSession = TaskSessionCoordinator(providerResolver: { _ in feedbackProvider },
            screenCapturer: SequenceCapturer([Data([1])]), accessibilityProvider: SequenceAX(["fixture"]),
            speechPlayback: MockTTS(), permissions: MockPerms(),
            actionRunner: { _, _, _, _, _ in throw AgentError.targetContextChanged("Expected 新聊天, hit 插件. Click was NOT sent.") },
            targetFocuser: { _ in }, targetValidator: { _ in })
        await withCheckedContinuation { (replanned: CheckedContinuation<Void, Never>) in
            rejectedSession.executePlan(Plan(summary: "fixture", actions: [click], done: false), settings: settings,
                activateTarget: {}, onStateChange: { _, _ in }, onLog: { _ in }, onContinueNextTurn: {
                    rejectedSession.startPlanning(taskText: "新建会话", settings: settings, apiKey: "", turnIndex: 1,
                        activateTarget: {}, onStateChange: { _, _ in }, onPlanReady: { _, _ in replanned.resume() }, onLog: { _ in })
                })
        }
        check("被拒绝点击的目标及实际控件反馈给下一轮模型",
            feedbackProvider.receivedSteps.contains { $0.contains("Expected 新聊天, hit 插件") && $0.contains("NOT sent") })
        rejectedSession.shutdown()

        check("中文、长文本和多行输入统一走 API，不使用剪贴板",
            !ActionExecutor.usesClipboard(for: "你好")
            && !ActionExecutor.usesClipboard(for: "hello")
            && !ActionExecutor.usesClipboard(for: "👨‍👩‍👧‍👦你好")
            && !ActionExecutor.usesClipboard(for: String(repeating: "文", count: 41))
            && !ActionExecutor.usesClipboard(for: "第一行\n第二行"))

        check("观察保留控件当前值及选中状态",
            AccessibilityContext.stateDetails(label: "区域", description: "配送范围", value: "华北", selected: true)
                .contains("value=华北")
            && AccessibilityContext.stateDetails(label: "选项", description: nil, value: nil, selected: false)
                .contains("selected=false"))
        check("通用状态差异识别依赖项重置且忽略坐标变化",
            AccessibilityContext.changes(from: "AXButton: 城市 [value=北京] @(0.1,0.2)",
                to: "AXButton: 城市 [value=请选择] @(0.3,0.4)")?.contains("value=请选择") == true
            && AccessibilityContext.changes(from: "AXButton: 确定 @(0.1,0.2)",
                to: "AXButton: 确定 @(0.3,0.4)") == nil)

        var requestedActivation = 0
        var focusPolls = 0
        do {
            try await ActionExecutor.awaitApplicationFocus(timeout: .milliseconds(200), isFocused: {
                focusPolls += 1
                return focusPolls >= 3
            }, requestActivation: { requestedActivation += 1 })
            check("激活请求后依据实际焦点异步确认", requestedActivation == 1 && focusPolls >= 3)
        } catch { check("激活请求后依据实际焦点异步确认", false) }
        do {
            try await ActionExecutor.awaitApplicationFocus(isFocused: { true }, requestActivation: { requestedActivation += 1 })
            check("应用已在前台时不重复激活", requestedActivation == 1)
        } catch { check("应用已在前台时不重复激活", false) }
        do {
            try await ActionExecutor.awaitApplicationFocus(timeout: .milliseconds(30),
                isFocused: { false }, requestActivation: {})
            check("未获得实际焦点时超时中止", false)
        } catch { check("未获得实际焦点时超时中止", true) }

        print("BACKEND REGRESSION SUMMARY: PASSED=\(pass), FAILED=\(fail)")
        exit(fail == 0 ? 0 : 1)
    }
}
