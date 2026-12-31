import AppKit
import CoreGraphics
import SwiftUI

/// Native floating desktop buddy orb (`showBuddy` & `followCursorWhenIdle`).
/// Clicking toggles the assistant panel; when `followCursorWhenIdle` is enabled and no task is running,
/// it smoothly trails the cursor with a non-intrusive offset (event-driven, stopping when settled)
/// and hides automatically during execution.
@MainActor
final class DesktopBuddyOverlay {
    static let shared = DesktopBuddyOverlay()

    private var panel: NSPanel?
    private var hostingView: NSHostingView<DesktopBuddyView>?
    private var followTimer: Timer?
    private var mouseMonitor: Any?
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
        stopFollowLoop()
        panel?.orderOut(nil)
        updateHostView(visible: false)
    }

    func restoreAfterExecution() {
        suspendedForExecution = false
        refreshVisibility()
    }

    func hide() {
        stopFollowLoop()
        panel?.orderOut(nil)
        updateHostView(visible: false)
    }

    private func updateHostView(visible: Bool) {
        hostingView?.rootView = DesktopBuddyView(
            agent: agent,
            isVisible: visible,
            onTap: { AssistantShortcuts.shared.toggle() }
        )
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
                isVisible: true,
                onTap: { AssistantShortcuts.shared.toggle() }
            ))
            host.frame = NSRect(origin: .zero, size: size)
            host.wantsLayer = true
            host.layer?.backgroundColor = NSColor.clear.cgColor
            p.contentView = host
            self.hostingView = host
            self.panel = p
        } else {
            updateHostView(visible: true)
        }
        panel?.ignoresMouseEvents = false
        panel?.orderFrontRegardless()
    }

    private func updateFollowLoop() {
        guard isEnabled, shouldFollowCursor, !suspendedForExecution else {
            stopFollowLoop()
            return
        }
        if mouseMonitor == nil {
            mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged]) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.ensureLerpTimer()
                }
            }
        }
        ensureLerpTimer()
    }

    private func ensureLerpTimer() {
        guard isEnabled, shouldFollowCursor, !suspendedForExecution, followTimer == nil else { return }
        followTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.stepFollowCursor()
            }
        }
    }

    private func stopFollowLoop() {
        if let mouseMonitor {
            NSEvent.removeMonitor(mouseMonitor)
            self.mouseMonitor = nil
        }
        followTimer?.invalidate()
        followTimer = nil
    }

    private func stepFollowCursor() {
        guard let panel, isEnabled, shouldFollowCursor, !suspendedForExecution else {
            stopFollowLoop()
            return
        }
        if agent?.busy == true {
            followTimer?.invalidate()
            followTimer = nil
            return
        }
        let mouse = NSEvent.mouseLocation
        if panel.frame.insetBy(dx: -6, dy: -6).contains(mouse) {
            followTimer?.invalidate()
            followTimer = nil
            return
        }

        var target = NSPoint(x: mouse.x + 22, y: mouse.y - 54)
        // Clamp target inside the visible frame of the screen containing the mouse cursor.
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main {
            let vf = screen.visibleFrame
            let margin: CGFloat = 6
            target.x = min(max(target.x, vf.minX + margin), vf.maxX - panel.frame.width - margin)
            target.y = min(max(target.y, vf.minY + margin), vf.maxY - panel.frame.height - margin)
        }

        let current = panel.frame.origin
        let dx = target.x - current.x
        let dy = target.y - current.y
        if hypot(dx, dy) < 0.8 {
            panel.setFrameOrigin(target)
            followTimer?.invalidate()
            followTimer = nil
            return
        }
        let next = NSPoint(x: current.x + dx * 0.16, y: current.y + dy * 0.16)
        panel.setFrameOrigin(next)
    }
}

private struct DesktopBuddyView: View {
    var agent: AgentModel?
    var isVisible: Bool
    var onTap: () -> Void
    @State private var hovered = false

    private var orbState: OpenDiveOrbView.VisualState {
        if agent?.recording == true { return .listening }
        if agent?.sessionState.isBusy == true { return .active }
        return .idle
    }

    var body: some View {
        Button(action: onTap) {
            OpenDiveOrbView(state: orbState, size: 34, paused: !isVisible)
                .scaleEffect(hovered ? 1.08 : 1.0)
                .animation(.easeOut(duration: 0.14), value: hovered)
        }
        .buttonStyle(.plain)
        .frame(width: 56, height: 56)
        .onHover { hovered = $0 }
    }
}
