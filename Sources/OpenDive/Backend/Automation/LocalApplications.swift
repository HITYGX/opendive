import AppKit
import Foundation

struct LocalApplication: Equatable, Sendable {
    let bundleID: String
    let name: String
    let url: URL
    var localizedDisplayName: String = ""

    var aliases: [String] {
        var names = [name, localizedDisplayName, url.deletingPathExtension().lastPathComponent, bundleID]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if bundleID == "com.openai.codex" { names.append("Codex") }
        return names
    }
}

enum LocalApplications {
    @MainActor private static var cachedApps: [LocalApplication] = []
    @MainActor private static var lastScanUptime: TimeInterval = -1000
    @MainActor private static var observersInstalled = false
    private static let cacheTTL: TimeInterval = 30.0

    @MainActor private static func installObserversIfNeeded() {
        guard !observersInstalled else { return }
        observersInstalled = true
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { lastScanUptime = -1000 }
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { lastScanUptime = -1000 }
        }
    }

    @MainActor static func inventory(forceRefresh: Bool = false) -> [LocalApplication] {
        installObserversIfNeeded()
        let now = ProcessInfo.processInfo.systemUptime
        if !forceRefresh, !cachedApps.isEmpty, (now - lastScanUptime) < cacheTTL {
            return cachedApps
        }

        var apps: [String: LocalApplication] = [:]
        let ownID = Bundle.main.bundleIdentifier
        let roots = [
            URL(fileURLWithPath: "/Applications"),
            URL(fileURLWithPath: "/Applications/Utilities"),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications"),
            URL(fileURLWithPath: "/System/Applications"),
            URL(fileURLWithPath: "/System/Applications/Utilities")
        ]
        var urls = roots.flatMap { (try? FileManager.default.contentsOfDirectory(at: $0,
            includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? [] }
            .filter { $0.pathExtension == "app" }
        urls += NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.bundleURL)
        for url in urls {
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, id != ownID else { continue }
            let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let localizedFSName = FileManager.default.displayName(atPath: url.path)
                .replacingOccurrences(of: ".app", with: "", options: [.backwards, .caseInsensitive])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (displayName?.isEmpty == false ? displayName : nil)
                ?? (bundleName?.isEmpty == false ? bundleName : nil)
                ?? url.deletingPathExtension().lastPathComponent
            apps[id] = LocalApplication(bundleID: id, name: name, url: url, localizedDisplayName: localizedFSName)
        }
        let sorted = apps.values.sorted { $0.bundleID < $1.bundleID }
        cachedApps = sorted
        lastScanUptime = now
        return sorted
    }

    static func resolve(_ nameOrID: String, in apps: [LocalApplication]) -> LocalApplication? {
        let query = nameOrID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        // Prioritize exact bundleID match before checking name aliases.
        if let exactBundle = apps.first(where: { $0.bundleID.caseInsensitiveCompare(query) == .orderedSame }) {
            return exactBundle
        }
        let matches = apps.filter { $0.aliases.contains { $0.caseInsensitiveCompare(query) == .orderedSame } }
        return matches.count == 1 ? matches[0] : nil
    }

    static func context(_ apps: [LocalApplication]) -> String {
        let entries = apps.map { app -> String in
            if app.bundleID == "com.openai.codex" && app.name.caseInsensitiveCompare("Codex") != .orderedSame {
                return "\(app.name)/Codex (\(app.bundleID))"
            }
            return "\(app.name) (\(app.bundleID))"
        }
        return "Local macOS apps (bundle_id for open_app): " + entries.joined(separator: "; ")
    }

    @MainActor static func open(_ nameOrID: String) async throws {
        guard let target = resolve(nameOrID, in: inventory()) else { throw AgentError.targetNotFound(nameOrID) }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.hidesOthers = false
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: target.bundleID).first {
            if running.isHidden { _ = running.unhide() }
            NSApp?.yieldActivation(to: running)
        }
        let app = try await NSWorkspace.shared.openApplication(at: target.url, configuration: config)
        if app.isHidden { _ = app.unhide() }
        NSApp?.yieldActivation(to: app)
        _ = app.activate(options: [.activateAllWindows])

        // Raise the app's main window via AX if available (helps on multi-display & Spaces).
        if AXIsProcessTrusted() {
            let appAX = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(appAX, 0.4)
            AXUIElementSetAttributeValue(appAX, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            var windowsRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(appAX, kAXWindowsAttribute as CFString, &windowsRef) == .success,
               let windows = windowsRef as? [AXUIElement],
               let firstWin = windows.first {
                AXUIElementSetAttributeValue(firstWin, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementPerformAction(firstWin, kAXRaiseAction as CFString)
            }
        }

        // Wait briefly for WindowServer to complete activation before re-observing.
        for _ in 0..<25 {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
                break
            }
            try await Task.sleep(for: .milliseconds(30))
        }
        ExecutionTrace.current?.record("local_app_open_requested", ["bundle_id": target.bundleID, "pid": app.processIdentifier,
            "is_frontmost": NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier])
    }
}
