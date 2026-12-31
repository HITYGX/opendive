import Foundation

/// Centralized backend schema & semantic validator for model-emitted actions.
/// Runs before safety evaluation and execution so malformed actions (placeholder strings,
/// fabricated element IDs, out-of-bounds coordinates, missing values) are caught early
/// and fed back to the model for clean format recovery without touching pointer/keyboard.
enum ActionValidator {
    enum Result: Equatable, Sendable {
        case valid(PlannedAction)
        case invalid(String)
    }

    private static let placeholderTokens = [
        "observed-id",
        "exact observed label",
        "exact id",
        "element_id"
    ]

    private static let supportedKeys: Set<String> = [
        "return", "enter", "escape", "esc", "tab", "space",
        "backspace", "delete", "forwarddelete",
        "up", "down", "left", "right",
        "home", "end", "pageup", "pagedown",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"
    ]

    private static let validModifiers: Set<String> = [
        "cmd", "command", "meta", "super", "⌘",
        "shift", "⇧",
        "opt", "option", "alt", "⌥",
        "ctrl", "control", "⌃"
    ]

    private static let nullLikeTokens: Set<String> = [
        "null", "none", "nil", "n/a", "undefined"
    ]

    private static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal", "com.googlecode.iterm2",
        "dev.warp.warp-stable", "net.kovidgoyal.kitty", "com.mitchellh.ghostty"
    ]

    private static let macStandardCommandKeys: Set<String> = [
        "a", "c", "v", "x", "z", "s", "f", "l", "n", "t", "w", "r"
    ]

    @MainActor
    static func validate(
        _ rawAction: PlannedAction,
        localApps: [LocalApplication],
        frontmostBundleID: String? = nil
    ) -> Result {
        var action = rawAction
        action.elementID = normalizedElementID(action.elementID)
        action.target = trimmedNonNull(action.target)
        action.expectTarget = trimmedNonNull(action.expectTarget)
        action.expectRole = trimmedNonNull(action.expectRole)
        if let exp = action.expectTarget, isPlaceholder(exp) {
            action.expectTarget = nil
        }
        if let role = action.expectRole, isPlaceholder(role) {
            action.expectRole = nil
        }
        if action.kind != .type {
            action.value = trimmedNonEmpty(action.value)
        }

        // Promote `key` containing modifier `+` combos (e.g. "cmd+l", "ctrl+l") to `hotkey`.
        if action.kind == .key, let val = action.value, val.contains("+"), val.count > 1 {
            action.kind = .hotkey
            action.type = ActionKind.hotkey.rawValue
        }

        // Normalize 0..1000 VLM grid coordinates (common in Gemma 4 / Qwen-VL) to 0.0..1.0.
        // Only scale when values clearly belong to the 0..1000 grid (> 1.5); clamp slight overshoot.
        if let x = action.x, let y = action.y, x.isFinite, y.isFinite {
            if (x > 1.5 || y > 1.5), (0.0...1000.0).contains(x), (0.0...1000.0).contains(y) {
                action.x = x / 1000.0
                action.y = y / 1000.0
            } else {
                if x > 1.0 && x <= 1.05 { action.x = 1.0 }
                else if x < 0.0 && x >= -0.05 { action.x = 0.0 }
                if y > 1.0 && y <= 1.05 { action.y = 1.0 }
                else if y < 0.0 && y >= -0.05 { action.y = 0.0 }
            }
        }
        if let fx = action.fromX, let fy = action.fromY, fx.isFinite, fy.isFinite {
            if (fx > 1.5 || fy > 1.5), (0.0...1000.0).contains(fx), (0.0...1000.0).contains(fy) {
                action.fromX = fx / 1000.0
                action.fromY = fy / 1000.0
            } else {
                if fx > 1.0 && fx <= 1.05 { action.fromX = 1.0 }
                else if fx < 0.0 && fx >= -0.05 { action.fromX = 0.0 }
                if fy > 1.0 && fy <= 1.05 { action.fromY = 1.0 }
                else if fy < 0.0 && fy >= -0.05 { action.fromY = 0.0 }
            }
        }
        if let tx = action.toX, let ty = action.toY, tx.isFinite, ty.isFinite {
            if (tx > 1.5 || ty > 1.5), (0.0...1000.0).contains(tx), (0.0...1000.0).contains(ty) {
                action.toX = tx / 1000.0
                action.toY = ty / 1000.0
            } else {
                if tx > 1.0 && tx <= 1.05 { action.toX = 1.0 }
                else if tx < 0.0 && tx >= -0.05 { action.toX = 0.0 }
                if ty > 1.0 && ty <= 1.05 { action.toY = 1.0 }
                else if ty < 0.0 && ty >= -0.05 { action.toY = 0.0 }
            }
        }

        // 1. Reject obvious prompt placeholder leakage from small models
        if let id = action.elementID, isPlaceholder(id) {
            return .invalid("element_id '\(id)' is a placeholder. Copy a real ID verbatim from the current [id=...] list.")
        }
        if let target = action.target, isPlaceholder(target) {
            action.target = nil
        }

        // 2. Validate numeric bounds if present
        if let x = action.x, (!x.isFinite || !(0.0...1.0).contains(x)) {
            return .invalid("x coordinate '\(x)' must be a normalized number in [0.0, 1.0].")
        }
        if let y = action.y, (!y.isFinite || !(0.0...1.0).contains(y)) {
            return .invalid("y coordinate '\(y)' must be a normalized number in [0.0, 1.0].")
        }
        if let deltaY = action.deltaY, !deltaY.isFinite {
            return .invalid("delta_y must be a finite number.")
        }
        if let seconds = action.seconds {
            guard seconds.isFinite, seconds >= 0 else {
                return .invalid("wait seconds '\(seconds)' must be a non-negative finite number.")
            }
            if seconds > 15.0 {
                action.seconds = 15.0
            }
        }

        // 3. Per-action-kind contract checks
        switch action.kind {
        case .openApp:
            guard let rawVal = action.value, !rawVal.isEmpty else {
                return .invalid("open_app requires a non-empty local application bundle ID in 'value'.")
            }
            if isPlaceholder(rawVal) {
                return .invalid("open_app value '\(rawVal)' is a placeholder; use an exact bundle ID from the local app list.")
            }
            if let resolved = LocalApplications.resolve(rawVal, in: localApps) {
                if let frontmost = frontmostBundleID, !frontmost.isEmpty,
                   resolved.bundleID.caseInsensitiveCompare(frontmost) == .orderedSame {
                    return .invalid("App '\(resolved.bundleID)' is ALREADY the frontmost app. Do NOT call open_app again; use press_element or click(x, y) on its UI instead.")
                }
                action.value = resolved.bundleID
            } else {
                return .invalid("open_app value '\(rawVal)' does not match any installed local application bundle ID.")
            }

        case .pressElement, .focusElement:
            guard let id = action.elementID else {
                return .invalid("\(action.kind.rawValue) requires an exact 'element_id' from the current [id=...] list.")
            }
            guard let binding = AccessibilityContext.binding(for: id) else {
                return .invalid("element_id '\(id)' does not exist in the current turn's [id=...] list. Copy an exact ID from this turn's list or use click with normalized (x, y).")
            }
            if let target = action.target,
               let conflictID = AccessibilityContext.conflictingElementID(matchingLabel: target, excluding: id) {
                return .invalid("element_id '\(id)' is '\(binding.label)', whereas '\(target)' belongs to [id=\(conflictID)]. Emit the matching element_id and target.")
            }
            action.target = binding.label

        case .click, .doubleClick, .rightClick:
            if let id = action.elementID {
                if let binding = AccessibilityContext.binding(for: id) {
                    if let target = action.target,
                       let conflictID = AccessibilityContext.conflictingElementID(matchingLabel: target, excluding: id) {
                        return .invalid("element_id '\(id)' is '\(binding.label)', whereas '\(target)' belongs to [id=\(conflictID)].")
                    }
                    action.target = binding.label
                } else if action.x != nil && action.y != nil {
                    // If the model also provided valid (x, y), clear the stale element_id and allow coordinate click.
                    action.elementID = nil
                } else {
                    return .invalid("element_id '\(id)' is not in the current observation and no (x, y) coordinates were provided.")
                }
            } else if action.x == nil || action.y == nil {
                return .invalid("\(action.kind.rawValue) requires either a valid 'element_id' or normalized (x, y) coordinates in [0, 1].")
            }

        case .type:
            guard let val = action.value, !val.isEmpty else {
                return .invalid("type requires non-empty text in 'value'.")
            }
            if let id = action.elementID {
                guard let binding = AccessibilityContext.binding(for: id) else {
                    return .invalid("type element_id '\(id)' is not in the current observation's [id=...] list. Use an exact text-field ID or null if already focused.")
                }
                if let target = action.target,
                   target.caseInsensitiveCompare(val.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame,
                   let conflictID = AccessibilityContext.conflictingElementID(matchingLabel: target, excluding: id) {
                    return .invalid("type element_id '\(id)' is '\(binding.label)', whereas '\(target)' belongs to [id=\(conflictID)].")
                }
                action.target = binding.label
            }

        case .key:
            guard let val = action.value?.lowercased(), !val.isEmpty else {
                return .invalid("key requires a key name in 'value' (e.g. return, escape, tab, backspace).")
            }
            guard supportedKeys.contains(val) || val.count == 1 else {
                return .invalid("Unsupported key '\(val)'. Use one of: return, escape, tab, space, backspace, up, down, left, right, or a single character.")
            }

        case .hotkey:
            guard let val = action.value, !val.isEmpty else {
                return .invalid("hotkey requires a combination in 'value' (e.g. cmd+a, cmd+l, cmd+s).")
            }
            let normalizedVal = val.lowercased()
                .replacingOccurrences(of: "++", with: "+plus")
            let parts = normalizedVal.split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard parts.count >= 2 else {
                return .invalid("hotkey '\(val)' must include at least one modifier and a key separated by '+' (e.g. cmd+a).")
            }
            for mod in parts.dropLast() {
                guard validModifiers.contains(mod) else {
                    return .invalid("hotkey '\(val)' contains unsupported modifier '\(mod)'. Use cmd, shift, opt, or ctrl.")
                }
            }
            let isTerminal = frontmostBundleID.map { terminalBundleIDs.contains($0.lowercased()) } ?? false
            if !isTerminal, parts.count == 2,
               (parts[0] == "ctrl" || parts[0] == "control"),
               macStandardCommandKeys.contains(parts[1]) {
                return .invalid("On macOS standard app shortcuts use 'cmd+\(parts[1])' instead of '\(val)'. Emit 'cmd+\(parts[1])' or use press_element on a visible UI control.")
            }

        case .drag:
            guard let fx = action.fromX, let fy = action.fromY, let tx = action.toX, let ty = action.toY,
                  fx.isFinite, fy.isFinite, tx.isFinite, ty.isFinite,
                  (0.0...1.0).contains(fx), (0.0...1.0).contains(fy),
                  (0.0...1.0).contains(tx), (0.0...1.0).contains(ty) else {
                return .invalid("drag requires normalized finite coordinates (from_x, from_y, to_x, to_y) in [0.0, 1.0].")
            }
            guard hypot(tx - fx, ty - fy) >= 0.002 else {
                return .invalid("drag start and end points are identical; provide a meaningful stroke or drag distance.")
            }

        case .scroll:
            if let id = action.elementID, AccessibilityContext.binding(for: id) == nil {
                action.elementID = nil
            }
            if action.deltaY == nil || action.deltaY == 0 {
                action.deltaY = -3
            }

        case .wait:
            if action.seconds == nil {
                action.seconds = 0.5
            }
        }

        return .valid(action)
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func trimmedNonNull(_ raw: String?) -> String? {
        guard let trimmed = trimmedNonEmpty(raw),
              !nullLikeTokens.contains(trimmed.lowercased()) else {
            return nil
        }
        return trimmed
    }

    /// Strips accidental prompt wrappers small models copy verbatim (e.g. `id=12`, `[id=12]`, `[12]`).
    private static func normalizedElementID(_ raw: String?) -> String? {
        guard var value = trimmedNonNull(raw) else { return nil }
        if value.hasPrefix("[") && value.hasSuffix("]") && value.count > 2 {
            value = String(value.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if value.lowercased().hasPrefix("id=") {
            value = String(value.dropFirst(3)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmedNonNull(value)
    }

    private static func isPlaceholder(_ text: String) -> Bool {
        let lower = text.lowercased()
        if (lower.hasPrefix("<") && lower.hasSuffix(">")) || (lower.hasPrefix("{") && lower.hasSuffix("}")) {
            return true
        }
        return placeholderTokens.contains(where: { lower.contains($0) })
    }
}
