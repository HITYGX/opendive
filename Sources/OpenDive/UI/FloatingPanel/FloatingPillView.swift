import AppKit
import SwiftUI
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

/// Minimalist 120Hz GPU-rendered liquid-glass OpenDive orb.
struct OpenDiveOrbView: View {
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
    var paused: Bool = false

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
        let interval: TimeInterval = (state == .listening || state == .active) ? (1.0 / 120.0) : (1.0 / 30.0)
        TimelineView(.animation(minimumInterval: interval, paused: paused)) { timeline in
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
                    .overlay(
                        Circle()
                            .stroke(isDark ? Color.clear : Color.black.opacity(0.12), lineWidth: 0.75)
                    )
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
    var isDark: Bool = true
    var accessibilityLabel: String
    var action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(enabled ? (hovered ? Color.white : Color.white.opacity(0.92)) : Color.white.opacity(0.78))
                    .overlay(
                        Circle()
                            .stroke(isDark ? Color.clear : Color.black.opacity(0.12), lineWidth: 0.75)
                    )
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

struct AssistantInputPanel: View {
    @Bindable var agent: AgentModel
    var isVisible: Bool = true
    var close: () -> Void
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    @AppStorage("appearanceMode") private var appearanceMode = "dark"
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

    private var orbState: OpenDiveOrbView.VisualState {
        if agent.recording { return .listening }
        if agent.sessionState.isBusy { return .active }
        return .idle
    }

    private let fixedPillWidth: CGFloat = 380

    var body: some View {
        ZStack {
            HStack(alignment: .center, spacing: 10) {
                OpenDiveOrbView(state: orbState, size: 30, paused: !isVisible)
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
                agent.recording ? t("正在聆听…", "Listening…") : t("输入指令…", "Ask OpenDive…"),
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
                    isDark: isDark,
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
