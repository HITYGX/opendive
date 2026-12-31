import Foundation

enum RiskLevel: String, Sendable {
    case low
    case medium
    case high
    case blocked
}

enum SafetyDecision: Equatable, Sendable {
    case allow
    case requireConfirmation(reason: String, countdownSeconds: Int)
    case block(reason: String)
}

enum SafetyPolicy {
    private static let highRiskASCIIKeywords: [String] = [
        "delete", "empty trash", "move to trash",
        "buy now", "place order", "pay now", "checkout", "complete purchase",
        "uninstall", "erase", "format disk",
        "sign out", "log out"
    ]

    private static let highRiskCJKKeywords: [String] = [
        "删除", "移到废纸篓", "清空废纸篓",
        "立即购买", "确认购买", "去结算", "立即支付", "确认支付", "付款", "结账", "下单",
        "卸载", "抹掉", "格式化",
        "退出登录", "注销"
    ]

    private static let blockedSecretASCIIKeywords: [String] = [
        "password", "passcode", "keychain",
        "credit card", "cvv", "otp", "2fa",
        "axsecuretextfield", "securetextfield"
    ]

    private static let blockedSecretCJKKeywords: [String] = [
        "密码", "口令", "钥匙串", "银行卡", "验证码"
    ]

    /// Canonicalized high-risk hotkey combinations (sorted modifiers + normalized key).
    private static let highRiskHotkeys: Set<String> = [
        "cmd+delete",
        "cmd+opt+delete",
        "cmd+shift+delete",
        "cmd+shift+opt+delete",
        "cmd+q",
        "cmd+opt+esc",
        "cmd+return",
        "cmd+shift+d"
    ]

    private static let modifierOrder = ["cmd", "ctrl", "opt", "shift"]

    /// Normalize text with NFKC, strip invisible format/zero-width characters, and lowercase
    /// to prevent homoglyph / invisible-character evasion.
    private static func normalize(_ raw: String) -> String {
        let compat = raw.precomposedStringWithCompatibilityMapping.lowercased()
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(compat.unicodeScalars.count)
        for scalar in compat.unicodeScalars {
            if scalar.properties.generalCategory == .format {
                continue
            }
            scalars.append(scalar)
        }
        return String(scalars)
    }

    /// Word-boundary match for ASCII keywords (avoids matching "pay" in "display" or "otp" in "footpath").
    private static func containsASCIIWord(_ text: String, keyword: String) -> Bool {
        guard !keyword.isEmpty else { return false }
        var searchStart = text.startIndex
        while let range = text.range(of: keyword, range: searchStart..<text.endIndex) {
            let beforeOK: Bool
            if range.lowerBound == text.startIndex {
                beforeOK = true
            } else {
                let prev = text[text.index(before: range.lowerBound)]
                beforeOK = !(prev.isASCII && (prev.isLetter || prev.isNumber))
            }
            let afterOK: Bool
            if range.upperBound == text.endIndex {
                afterOK = true
            } else {
                let next = text[range.upperBound]
                afterOK = !(next.isASCII && (next.isLetter || next.isNumber))
            }
            if beforeOK && afterOK { return true }
            searchStart = range.upperBound
        }
        return false
    }

    private static func firstMatchingKeyword(in normalizedText: String, ascii: [String], cjk: [String]) -> String? {
        for word in ascii where containsASCIIWord(normalizedText, keyword: word) {
            return word
        }
        for word in cjk where normalizedText.contains(word) {
            return word
        }
        return nil
    }

    /// Canonicalize any hotkey string regardless of modifier ordering or aliases.
    static func canonicalHotkey(_ raw: String) -> String {
        let cleaned = normalize(raw)
            .replacingOccurrences(of: "⌘", with: "cmd+")
            .replacingOccurrences(of: "⌥", with: "opt+")
            .replacingOccurrences(of: "⌃", with: "ctrl+")
            .replacingOccurrences(of: "⇧", with: "shift+")
            .replacingOccurrences(of: " ", with: "")
        let tokens = cleaned.split(separator: "+").map(String.init).filter { !$0.isEmpty }
        var mods = Set<String>()
        var keys: [String] = []
        for token in tokens {
            switch token {
            case "cmd", "command", "meta", "super":
                mods.insert("cmd")
            case "opt", "option", "alt":
                mods.insert("opt")
            case "ctrl", "control":
                mods.insert("ctrl")
            case "shift":
                mods.insert("shift")
            case "escape", "esc":
                keys.append("esc")
            case "backspace", "delete", "del", "forwarddelete":
                keys.append("delete")
            case "return", "enter":
                keys.append("return")
            default:
                keys.append(token)
            }
        }
        let orderedMods = modifierOrder.filter { mods.contains($0) }
        return (orderedMods + keys).joined(separator: "+")
    }

    static func classify(_ action: PlannedAction, isEnglish: Bool = false) -> (RiskLevel, String?) {
        // 1. Validate numeric fields against NaN / Infinity / out-of-bounds
        if let x = action.x, (!x.isFinite || !(0.0...1.0).contains(x)) {
            return (.blocked, isEnglish
                ? "Target X coordinate is invalid or out of screen bounds (\(x))."
                : "目标 X 坐标无效或超出屏幕范围 (\(x))")
        }
        if let y = action.y, (!y.isFinite || !(0.0...1.0).contains(y)) {
            return (.blocked, isEnglish
                ? "Target Y coordinate is invalid or out of screen bounds (\(y))."
                : "目标 Y 坐标无效或超出屏幕范围 (\(y))")
        }
        for (name, coord) in [("from_x", action.fromX), ("from_y", action.fromY), ("to_x", action.toX), ("to_y", action.toY)] {
            if let coord, (!coord.isFinite || !(0.0...1.0).contains(coord)) {
                return (.blocked, isEnglish
                    ? "Drag coordinate \(name) is invalid or out of screen bounds (\(coord))."
                    : "拖拽坐标 \(name) 无效或超出屏幕范围 (\(coord))")
            }
        }
        if let deltaY = action.deltaY, !deltaY.isFinite {
            return (.blocked, isEnglish
                ? "Invalid scroll delta (\(deltaY))."
                : "滚动位移参数无效 (\(deltaY))")
        }
        if let seconds = action.seconds, (!seconds.isFinite || seconds < 0) {
            return (.blocked, isEnglish
                ? "Invalid wait duration (\(seconds))."
                : "等待时间参数无效 (\(seconds))")
        }

        let binding = action.elementID.flatMap { AccessibilityContext.binding(for: $0) }
        let actualTarget = binding.map { "\($0.role) \($0.title) \($0.detail) \($0.label)" } ?? ""
        let targetText = normalize("\(action.target ?? "") \(actualTarget)")

        // 2. Block credential/secret entry unconditionally (including doubleClick / rightClick / drag and AXSecureTextField)
        if [.type, .click, .doubleClick, .rightClick, .drag, .pressElement, .focusElement].contains(action.kind) {
            if let role = binding?.role.lowercased(), role.contains("securetextfield") {
                return (.blocked, isEnglish
                    ? "Safety policy blocks automated interaction with secure password fields."
                    : "安全策略禁止自动操作密码输入框（AXSecureTextField）")
            }
            if let word = firstMatchingKeyword(
                in: targetText,
                ascii: blockedSecretASCIIKeywords,
                cjk: blockedSecretCJKKeywords
            ) {
                return (.blocked, isEnglish
                    ? "Safety policy blocks automated interaction with credential controls (\(word))."
                    : "安全策略禁止自动操作密码或敏感凭据控件（\(word)）")
            }
        }

        // 3. Multiline typing can submit forms or execute terminal commands via embedded Return
        if action.kind == .type, let rawValue = action.value,
           rawValue.contains("\n") || rawValue.contains("\r") {
            return (.high, isEnglish
                ? "Multi-line text input contains line breaks that may submit forms or execute commands."
                : "多行输入包含换行符，可能会自动提交表单或执行命令")
        }

        // 4. Check destructive hotkeys (canonicalized regardless of modifier order or aliases)
        if action.kind == .hotkey {
            let normalized = canonicalHotkey(action.value ?? "")
            if highRiskHotkeys.contains(normalized) {
                return (.high, isEnglish
                    ? "High-risk hotkey combination: \(action.value ?? normalized)"
                    : "高风险快捷键组合：\(action.value ?? normalized)")
            }
        }

        // 5. Model-provided risk hint
        if let hint = action.riskHint?.lowercased(), hint == "high" {
            return (.high, isEnglish
                ? "Action flagged as high-impact by the model."
                : "模型标记为高影响操作")
        }

        // 6. Keyword-based high-risk detection (all interactive controls including AXLink and long labels)
        let isControlClick = [.click, .doubleClick, .drag, .pressElement].contains(action.kind)
        if isControlClick {
            let role = binding?.role ?? ""
            let passiveRoles: Set<String> = ["AXStaticText", "AXHeading", "AXImage"]
            let isNonInteractiveResult = passiveRoles.contains(role)
                || targetText.contains("搜索结果")
                || targetText.contains("search result")
                || targetText.contains("http://")
                || targetText.contains("https://")
                || targetText.contains("www.")
            if !isNonInteractiveResult,
               let word = firstMatchingKeyword(
                   in: targetText,
                   ascii: highRiskASCIIKeywords,
                   cjk: highRiskCJKKeywords
               ) {
                return (.high, isEnglish
                    ? "Action involves high-impact keyword \"\(word)\"."
                    : "涉及高影响操作关键词「\(word)」")
            }
        }

        if action.riskHint?.lowercased() == "medium" {
            return (.medium, nil)
        }
        return (.low, nil)
    }

    static func evaluate(_ action: PlannedAction, settings: BackendSettings) -> SafetyDecision {
        let (risk, reason) = classify(action, isEnglish: settings.isEnglish)
        switch risk {
        case .blocked:
            return .block(reason: reason ?? (settings.isEnglish ? "Blocked by safety policy." : "已被安全策略拦截。"))
        case .high:
            if settings.confirmHighRiskActions {
                return .requireConfirmation(
                    reason: reason ?? (settings.isEnglish ? "High-risk action requires confirmation." : "高风险操作需要你确认后继续。"),
                    countdownSeconds: settings.highRiskCountdownSeconds
                )
            }
            return .allow
        case .medium, .low:
            return .allow
        }
    }
}
