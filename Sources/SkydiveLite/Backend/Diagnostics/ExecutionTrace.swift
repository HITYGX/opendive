import Foundation
import OSLog

/// Each task owns a directory. A serial writer keeps screenshots and events off the UI thread.
final class ExecutionTrace: @unchecked Sendable {
    static let rootURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/SkydiveLite/Tasks", isDirectory: true)
    @TaskLocal static var current: ExecutionTrace?
    private static let maxRetainedSessions = 25

    let directory: URL
    private let writer = DispatchQueue(label: "com.codex.SkydiveLite.diagnostics", qos: .utility)
    private let started = ProcessInfo.processInfo.systemUptime
    private static let logger = Logger(subsystem: "com.codex.SkydiveLite", category: "Diagnostics")

    // Accessed exclusively on `writer` queue.
    private var prepared = false
    private var eventsHandle: FileHandle?
    private let isoFormatter = ISO8601DateFormatter()

    init(root: URL = ExecutionTrace.rootURL) {
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        writer.async {
            Self.pruneOldSessions(in: root, keeping: Self.maxRetainedSessions)
        }
    }

    deinit {
        let handle = eventsHandle
        try? handle?.close()
    }

    func record(_ event: String, _ fields: [String: Any] = [:]) {
        let now = Date()
        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        var sanitized = Self.sanitizeDictionary(fields)
        sanitized["event"] = event
        sanitized["elapsed_ms"] = elapsedMs

        writer.async { [weak self] in
            guard let self else { return }
            sanitized["timestamp"] = self.isoFormatter.string(from: now)
            guard JSONSerialization.isValidJSONObject(sanitized),
                  let data = try? JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys]) else {
                return
            }
            do {
                let handle = try self.ensureEventsHandle()
                try handle.write(contentsOf: data + Data([10]))
            } catch {
                Self.logger.error("Diagnostic write failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func observation(_ frame: CapturedFrame, ax: AccessibilitySnapshotResult, label: String) {
        let stem = "\(label)-\(UUID().uuidString)"
        save(frame.jpegData, name: "\(stem).jpg")
        save(Data(ax.summaryText.utf8), name: "\(stem)-ax.txt")
        let frameTimestamp = frame.timestamp
        var fields: [String: Any] = [
            "image": "\(stem).jpg",
            "accessibility": "\(stem)-ax.txt",
            "screen_bounds": Self.rect(frame.screenBounds),
            "image_width": Self.finiteDouble(frame.imageSize.width),
            "image_height": Self.finiteDouble(frame.imageSize.height),
            "display_id": frame.target.displayID
        ]
        if let pid = frame.target.appPID { fields["app_pid"] = pid }
        if let id = frame.target.windowNumber { fields["window_id"] = id }
        if let bounds = frame.target.windowFrame { fields["window_frame"] = Self.rect(bounds) }
        writer.async { [weak self] in
            guard let self else { return }
            fields["frame_timestamp"] = self.isoFormatter.string(from: frameTimestamp)
            self.record(label, fields)
        }
    }

    func action(_ action: PlannedAction, event: String, step: Int) {
        var fields: [String: Any] = ["step": step, "action_id": action.id.uuidString, "kind": action.kind.rawValue]
        fields["element_id"] = action.elementID
        fields["target"] = action.target
        fields["value"] = action.value
        fields["x"] = action.x.map(Self.finiteDouble)
        fields["y"] = action.y.map(Self.finiteDouble)
        fields["delta_y"] = action.deltaY.map(Self.finiteDouble)
        fields["seconds"] = action.seconds.map(Self.finiteDouble)
        fields["risk_hint"] = action.riskHint
        record(event, fields)
    }

    func save(_ data: Data, name: String) {
        let directory = directory
        writer.async { [weak self] in
            guard let self else { return }
            do {
                try self.prepareDirectoryIfNeeded()
                let url = directory.appendingPathComponent(name)
                if !FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]) {
                    try data.write(to: url, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                }
            } catch {
                Self.logger.error("Diagnostic artifact failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func flush() async {
        await withCheckedContinuation { continuation in
            writer.async { [weak self] in
                try? self?.eventsHandle?.synchronize()
                continuation.resume()
            }
        }
    }

    private func prepareDirectoryIfNeeded() throws {
        guard !prepared else { return }
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        prepared = true
    }

    private func ensureEventsHandle() throws -> FileHandle {
        if let handle = eventsHandle { return handle }
        try prepareDirectoryIfNeeded()
        let url = directory.appendingPathComponent("events.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        eventsHandle = handle
        return handle
    }

    private static func pruneOldSessions(in root: URL, keeping limit: Int) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let dirs = items.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard dirs.count > limit else { return }
        let sorted = dirs.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate > rDate
        }
        for stale in sorted.dropFirst(limit) {
            try? fm.removeItem(at: stale)
        }
    }

    private static func finiteDouble(_ value: Double) -> Any {
        value.isFinite ? value : "\(value)"
    }

    private static func finiteDouble(_ value: CGFloat) -> Any {
        value.isFinite ? Double(value) : "\(value)"
    }

    private static func sanitizeValue(_ value: Any) -> Any {
        if let d = value as? Double {
            return finiteDouble(d)
        }
        if let f = value as? Float {
            return f.isFinite ? Double(f) : "\(f)"
        }
        if let cg = value as? CGFloat {
            return finiteDouble(cg)
        }
        if let dict = value as? [String: Any] {
            return sanitizeDictionary(dict)
        }
        if let arr = value as? [Any] {
            return arr.map(sanitizeValue)
        }
        return value
    }

    private static func sanitizeDictionary(_ dict: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        out.reserveCapacity(dict.count)
        for (k, v) in dict {
            out[k] = sanitizeValue(v)
        }
        return out
    }

    private static func rect(_ rect: CGRect) -> [String: Any] {
        [
            "x": finiteDouble(rect.minX),
            "y": finiteDouble(rect.minY),
            "width": finiteDouble(rect.width),
            "height": finiteDouble(rect.height)
        ]
    }
}
