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

