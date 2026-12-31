import CoreGraphics
import Foundation

// MARK: - Domain Errors

enum AgentError: LocalizedError, Sendable {
    case badEndpoint
    case invalidReply
    case screenCapture
    case accessibility
    case noTargetApp
    case targetWindowUnavailable(String)
    case targetWindowMoved(String)
    case targetContextChanged(String)
    case targetNotFound(String)
    case invalidAction(String)
    case server(String)

    var errorDescription: String? {
        switch self {
        case .badEndpoint: return "接口地址无效。"
        case .invalidReply: return "模型返回格式无法识别。"
        case .screenCapture: return "无法读取屏幕，请检查屏幕录制权限。"
        case .accessibility: return "请先授权辅助功能。"
        case .noTargetApp: return "目标应用已关闭，请刷新应用列表并重新选择。"
        case .targetWindowUnavailable(let detail): return "目标窗口已关闭或无法置顶聚焦：\(detail)"
        case .targetWindowMoved(let detail): return "目标窗口已移动或缩放，需要重新观察：\(detail)"
        case .targetContextChanged(let detail): return "操作目标已切换，需要重新观察：\(detail)"
        case .targetNotFound(let target): return "找不到可操作控件：\(target)"
        case .invalidAction(let action): return "不支持的操作：\(action)"
        case .server(let message): return "模型服务返回错误：\(message.prefix(500))"
        }
    }
}

// MARK: - Service Protocols (Dependency Inversion for Low Coupling)

protocol ScreenCapturing: Sendable {
    func capture(settings: BackendSettings, secureFieldRects: [CGRect]) async throws -> CapturedFrame
}

protocol AccessibilityProviding: Sendable {
    func capture(bundleID: String, screenBounds: CGRect?) -> AccessibilitySnapshotResult
}

@MainActor
protocol SpeechSynthesizing: AnyObject {
    func speak(_ text: String?, settings: BackendSettings, interrupt: Bool)
    func stop()
}

extension SpeechSynthesizing {
    func speak(_ text: String?, settings: BackendSettings) {
        speak(text, settings: settings, interrupt: true)
    }
}

protocol PermissionChecking: Sendable {
    var hasAccessibility: Bool { get }
    var hasScreenRecording: Bool { get }
    func verifyCapturePermission() throws
    func verifyAutomationPermission() throws
}

// MARK: - Default Concrete Adapters

struct DefaultScreenCapturer: ScreenCapturing {
    func capture(settings: BackendSettings, secureFieldRects: [CGRect]) async throws -> CapturedFrame {
        try await ScreenCaptureService.capture(settings: settings, secureFieldRects: secureFieldRects)
    }
}

struct DefaultAccessibilityProvider: AccessibilityProviding {
    func capture(bundleID: String, screenBounds: CGRect?) -> AccessibilitySnapshotResult {
        AccessibilityContext.capture(bundleID: bundleID, screenBounds: screenBounds)
    }
}
