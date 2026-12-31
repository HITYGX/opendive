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
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"

    private var isEnglish: Bool { appLanguage == "en-US" }
    private func t(_ zh: String, _ en: String) -> String { isEnglish ? en : zh }

    var body: some Scene {
        WindowGroup(t("设置", "Settings"), id: "settings") {
            MainView(agent: agent)
                .onAppear { AssistantShortcuts.shared.start(agent: agent) }
                .background(WindowSizeEnforcer(fixedSize: NSSize(width: 760, height: 520)))
        }
            .defaultSize(width: 760, height: 520)
            .windowResizability(.contentSize)
            .windowStyle(.hiddenTitleBar)
            .commands {
                SettingsCommandGroup(isEnglish: isEnglish)
            }
        MenuBarExtra("OpenDive", systemImage: "sparkles") {
            MenuBarMenu()
        }.menuBarExtraStyle(.menu)
    }
}

private struct SettingsCommandGroup: Commands {
    @Environment(\.openWindow) private var openWindow
    var isEnglish: Bool

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            Button(isEnglish ? "Open Assistant" : "打开助手") {
                AssistantShortcuts.shared.show()
            }
            Button(isEnglish ? "Open Settings" : "打开设置") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "settings")
            }
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

struct MenuBarMenu: View {
    @Environment(\.openWindow) private var openWindow
    @AppStorage("appLanguage") private var appLanguage = "zh-CN"
    private var isEnglish: Bool { appLanguage == "en-US" }

    var body: some View {
        Button(isEnglish ? "Open Settings…" : "打开设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }
        Divider()
        Button(isEnglish ? "Quit OpenDive" : "退出 OpenDive") {
            NSApp.terminate(nil)
        }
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
