import Foundation
import Security

/// Typed snapshot of user preferences read by backend modules.
/// Keeps backend logic decoupled from SwiftUI `@AppStorage`.
struct BackendSettings: Sendable {
    var providerID: String
    var endpoint: String
    var model: String
    var targetBundleID: String
    var executionDelay: String
    var customDelaySeconds: Double
    var pointerSpeed: String
    var visionDetail: String
    var confirmHighRiskActions: Bool
    var highRiskCountdownSeconds: Int
    var pauseWhenPointerMoves: Bool
    var maskSensitiveInfo: Bool
    var sharedCaptureSource: String
    var sharedCaptureApp: String
    var speakReplies: Bool
    var spokenVoiceName: String
    var spokenRate: Double
    var voiceRecognitionSource: String
    var activeLocalSpeechModelID: String
    var isEnglish: Bool

    static func current(
        endpoint: String? = nil,
        model: String? = nil,
        targetBundleID: String? = nil
    ) -> BackendSettings {
        let d = UserDefaults.standard
        let lang = d.string(forKey: "appLanguage") ?? "zh-CN"
        let customDelay = Double(d.string(forKey: "customDelaySeconds") ?? "1.5") ?? 1.5
        let countdown = min(max(d.object(forKey: "highRiskCountdownSeconds") as? Int ?? 3, 1), 10)
        let maskSensitive = d.object(forKey: "maskSensitiveInfo") as? Bool ?? true
        let rawSpokenRate = d.object(forKey: "spokenRate") as? Double ?? 0.5
        let spokenRate = rawSpokenRate.isFinite ? min(max(rawSpokenRate, 0.0), 1.0) : 0.5
        return BackendSettings(
            providerID: d.string(forKey: "modelProvider") ?? "openai",
            endpoint: endpoint ?? (d.string(forKey: "endpoint") ?? "https://api.openai.com/v1"),
            model: model ?? (d.string(forKey: "model") ?? "gpt-4.1-mini"),
            targetBundleID: targetBundleID ?? (d.string(forKey: "targetApp") ?? ""),
            executionDelay: d.string(forKey: "executionDelay") ?? ExecutionDelayOption.adaptive.rawValue,
            customDelaySeconds: customDelay.isFinite ? min(max(customDelay, 0), 10) : 1.5,
            pointerSpeed: d.string(forKey: "pointerSpeed") ?? PointerSpeedOption.normal.rawValue,
            visionDetail: d.string(forKey: "visionDetail") ?? "自动",
            confirmHighRiskActions: d.object(forKey: "confirmHighRiskActions") as? Bool ?? true,
            highRiskCountdownSeconds: countdown,
            pauseWhenPointerMoves: d.object(forKey: "pauseWhenPointerMoves") as? Bool ?? true,
            maskSensitiveInfo: maskSensitive,
            sharedCaptureSource: d.string(forKey: "sharedCaptureSource") ?? "screen",
            sharedCaptureApp: d.string(forKey: "sharedCaptureApp") ?? "",
            speakReplies: d.object(forKey: "speakReplies") as? Bool ?? true,
            spokenVoiceName: d.string(forKey: "spokenVoiceName") ?? "default",
            spokenRate: spokenRate,
            voiceRecognitionSource: d.string(forKey: "voiceRecognitionSource") ?? "cloud",
            activeLocalSpeechModelID: d.string(forKey: "activeLocalSpeechModelID") ?? "",
            isEnglish: lang == "en-US"
        )
    }

    /// Effective bundle ID to capture/inspect when `sharedCaptureSource == "app"`.
    var effectiveCaptureBundleID: String {
        guard sharedCaptureSource == "app" else { return "" }
        return !sharedCaptureApp.isEmpty ? sharedCaptureApp : targetBundleID
    }

    var resolvedStepDelaySeconds: TimeInterval {
        switch executionDelay {
        case ExecutionDelayOption.adaptive.rawValue, ExecutionDelayOption.none.rawValue: return 0
        case ExecutionDelayOption.ms200.rawValue: return 0.2
        case ExecutionDelayOption.ms500.rawValue: return 0.5
        case ExecutionDelayOption.s1.rawValue: return 1.0
        case ExecutionDelayOption.s2.rawValue: return 2.0
        case ExecutionDelayOption.s3.rawValue: return 3.0
        case ExecutionDelayOption.custom.rawValue: return customDelaySeconds
        default: return 0.5
        }
    }

    func stepDelay(after action: ActionKind, before next: ActionKind) -> TimeInterval {
        guard executionDelay == ExecutionDelayOption.adaptive.rawValue else {
            return resolvedStepDelaySeconds
        }
        if action == .wait || next == .wait { return 0 }
        if action == .click || action == .doubleClick || action == .rightClick { return 0.12 }
        if action == .hotkey && (next == .type || next == .key) { return 0.10 }
        if action == .scroll { return 0.12 }
        return 0.035
    }

    var pointerMoveDuration: TimeInterval {
        switch pointerSpeed {
        case PointerSpeedOption.slow.rawValue: return 0.78
        case PointerSpeedOption.fast.rawValue: return 0.34
        default: return 0.52
        }
    }

    /// Max image edge dimension & JPEG quality based on `visionDetail`.
    /// Default ("自动") uses 1280px (Freefall's low-latency sweet spot) to cut vision encoding delay in half.
    var captureQualityProfile: (maxDimension: Int, jpegQuality: CGFloat) {
        switch visionDetail {
        case "高清": return (2048, 0.82)
        case "标准": return (1024, 0.60)
        default: return (1280, 0.66) // 自动
        }
    }
}

enum Keychain {
    static let service = "com.codex.SkydiveLite"

    static func write(_ value: String, account: String? = nil) {
        let acct = account ?? (UserDefaults.standard.string(forKey: "modelProvider") ?? "openai")
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else {
            // Also delete legacy empty-account OpenAI entry so cleared keys never resurrect.
            if acct == "openai" {
                let legacyQuery: [String: Any] = [
                    kSecClass as String: kSecClassGenericPassword,
                    kSecAttrService as String: service,
                    kSecAttrAccount as String: ""
                ]
                SecItemDelete(legacyQuery as CFDictionary)
            }
            return
        }
        var insert = query
        insert[kSecValueData as String] = data
        insert[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(insert as CFDictionary, nil)
        if status != errSecSuccess {
            NSLog("SkydiveLite Keychain write failed for account %@: OSStatus %d", acct, status)
        }
    }

    static func read(account: String? = nil) -> String? {
        let acct = account ?? (UserDefaults.standard.string(forKey: "modelProvider") ?? "openai")
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: acct,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
           let data = result as? Data {
            return String(data: data, encoding: .utf8)
        }
        // Strictly scoped fallback only for legacy empty-account entries (never matches other providers).
        if acct == "openai" {
            let legacyQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: "",
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne
            ]
            var legacyResult: CFTypeRef?
            if SecItemCopyMatching(legacyQuery as CFDictionary, &legacyResult) == errSecSuccess,
               let data = legacyResult as? Data {
                return String(data: data, encoding: .utf8)
            }
        }
        return nil
    }
}
