import AppKit
import CoreGraphics
import SwiftUI

/// Native floating desktop buddy orb (`showBuddy` & `followCursorWhenIdle`).
/// Clicking toggles the assistant panel; when `followCursorWhenIdle` is enabled and no task is running,
/// it smoothly trails the cursor with a non-intrusive offset and hides automatically during execution.
@MainActor
final class DesktopBuddyOverlay {
    static let shared = DesktopBuddyOverlay()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<DesktopBuddyView>?
    private var followTimer: Timer?
    private var suspendedForExecution = false
    private weak var agent: AgentModel?

    private var isEnabled: Bool { UserDefaults.standard.bool(forKey: "showBuddy") }
    private var shouldFollowCursor: Bool { UserDefaults.standard.bool(forKey: "followCursorWhenIdle") }

    private init() {}

    func attach(agent: AgentModel) {
        self.agent = agent
        refreshVisibility()
    }

    func refreshVisibility() {
        guard isEnabled, !suspendedForExecution else {
            hide()
            return
        }
        show()
        updateFollowLoop()
    }

    func suspendForExecution() {
        suspendedForExecution = true
        panel?.orderOut(nil)
        stopFollowLoop()
    }

    func restoreAfterExecution() {
        suspendedForExecution = false
        refreshVisibility()
    }

    func hide() {
        stopFollowLoop()
        panel?.orderOut(nil)
    }

    private func show() {
        let size = NSSize(width: 56, height: 56)
        if panel == nil {
            let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 800)
            let initialOrigin = NSPoint(x: screenFrame.maxX - 82, y: screenFrame.minY + 70)
            let p = NSPanel(
                contentRect: NSRect(origin: initialOrigin, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .floating
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            let host = NSHostingView(rootView: DesktopBuddyView(
                agent: agent,
                onTap: { AssistantShortcuts.shared.toggle() }
            ))
            host.frame = NSRect(origin: .zero, size: size)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            p.contentView = host
            self.hostingView = host
            self.panel = p
        } else if let agent {
            hostingView?.rootView = DesktopBuddyView(
                agent: agent,
                onTap: { AssistantShortcuts.shared.toggle() }
            )
        }
        panel?.ignoresMouseEvents = false
        panel?.orderFrontRegardless()
    }

    private func updateFollowLoop() {
        guard isEnabled, shouldFollowCursor, !suspendedForExecution else {
            stopFollowLoop()
            return
        }
        guard followTimer == nil else { return }
        followTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.stepFollowCursor()
            }
        }
    }

    private func stopFollowLoop() {
        followTimer?.invalidate()
        followTimer = nil
    }

    private func stepFollowCursor() {
        guard let panel, isEnabled, shouldFollowCursor, !suspendedForExecution else {
            stopFollowLoop()
            return
        }
        // Only follow when idle (not actively busy executing a task) and not hovered for clicking.
        if agent?.busy == true { return }
        let mouse = NSEvent.mouseLocation
        if panel.frame.insetBy(dx: -6, dy: -6).contains(mouse) { return }

        let target = NSPoint(x: mouse.x + 22, y: mouse.y - 54)
        let current = panel.frame.origin
        let dx = target.x - current.x
        let dy = target.y - current.y
        if hypot(dx, dy) < 0.8 { return }
        let next = NSPoint(x: current.x + dx * 0.16, y: current.y + dy * 0.16)
        panel.setFrameOrigin(next)
    }
}

private struct DesktopBuddyView: View {
    var agent: AgentModel?
    var onTap: () -> Void
    @State private var hovered = false

    private var orbState: SkydiveOrbView.VisualState {
        if agent?.recording == true { return .listening }
        switch agent?.sessionState {
        case .planning, .executing: return .active
        case .awaitingConfirmation, .pausedByUser, .maxTurnsReached, .completedUnverified: return .attention
        case .completed: return .success
        case .failed: return .error
        default: return .idle
        }
    }

    var body: some View {
        Button(action: onTap) {
            SkydiveOrbView(state: orbState, size: 34)
                .scaleEffect(hovered ? 1.08 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hovered)
        }
        .buttonStyle(.plain)
        .frame(width: 56, height: 56)
        .onHover { hovered = $0 }
    }
}
