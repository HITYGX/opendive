import Foundation

/// Zero-latency local fast-path router (inspired by Freefall's `instant.py`).
/// Matches deterministic, low-risk desktop commands so they execute in <10ms
/// without waiting for a cloud model round-trip.
enum InstantCommandRouter {
    enum Match: Sendable {
        case stop
        case immediatePlan(Plan)
    }

    static func match(_ rawTask: String, isEnglish: Bool) -> Match? {
        let normalized = rawTask
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: "。", with: "")
            .replacingOccurrences(of: "?", with: "")
            .replacingOccurrences(of: "？", with: "")
            .replacingOccurrences(of: "!", with: "")
            .replacingOccurrences(of: "！", with: "")
            .replacingOccurrences(of: "一下", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalized.isEmpty else { return nil }

        // 1. Immediate stop / cancel
        let stopWords: Set<String> = ["停", "停止", "暂停", "取消", "别动", "stop", "cancel", "pause", "halt"]
        if stopWords.contains(normalized) {
            return .stop
        }

        // 2. Local scroll commands
        let scrollDownWords: Set<String> = ["往下滚", "向下滚", "向下滚动", "往下滚动", "下滑", "下翻", "scroll down", "page down"]
        if scrollDownWords.contains(normalized) {
            let summary = isEnglish ? "Scroll down" : "向下滚动"
            return .immediatePlan(Plan(
                summary: summary,
                actions: [PlannedAction(kind: .scroll, deltaY: -6)],
                reply: summary,
                done: true
            ))
        }

        let scrollUpWords: Set<String> = ["往上滚", "向上滚", "向上滚动", "往上滚动", "上滑", "上翻", "scroll up", "page up"]
        if scrollUpWords.contains(normalized) {
            let summary = isEnglish ? "Scroll up" : "向上滚动"
            return .immediatePlan(Plan(
                summary: summary,
                actions: [PlannedAction(kind: .scroll, deltaY: 6)],
                reply: summary,
                done: true
            ))
        }

        // 3. Deterministic macOS keyboard shortcuts (zero model latency)
        let shortcuts: [(triggers: Set<String>, combo: String, zh: String, en: String)] = [
            (["撤销", "撤回", "undo"], "cmd+z", "已撤销", "Undo"),
            (["重做", "恢复", "redo"], "cmd+shift+z", "已重做", "Redo"),
            (["查找", "页内搜索", "find"], "cmd+f", "打开查找栏", "Open Find"),
            (["刷新", "重新加载", "reload", "refresh"], "cmd+r", "刷新当前页面", "Reload"),
            (["新建标签", "新建标签页", "new tab"], "cmd+t", "新建标签页", "New Tab"),
            (["关闭标签", "关闭标签页", "close tab"], "cmd+w", "关闭当前标签", "Close Tab"),
            (["返回", "后退", "go back", "back"], "cmd+[", "返回上一页", "Go Back"),
            (["前进", "go forward", "forward"], "cmd+]", "前进一页", "Go Forward"),
            (["复制", "copy"], "cmd+c", "已复制", "Copy"),
            (["粘贴", "paste"], "cmd+v", "已粘贴", "Paste"),
            (["全选", "select all"], "cmd+a", "已全选", "Select All")
        ]

        for entry in shortcuts where entry.triggers.contains(normalized) {
            let label = isEnglish ? entry.en : entry.zh
            return .immediatePlan(Plan(
                summary: label,
                actions: [PlannedAction(kind: .hotkey, value: entry.combo)],
                reply: label,
                done: true
            ))
        }

        return nil
    }
}
