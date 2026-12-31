import AppKit
import SwiftUI
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, voice, model, safety, shortcuts, privacy, about
    var id: Self { self }
    func title(isEnglish: Bool) -> String {
        switch self {
        case .general: isEnglish ? "General" : "通用"
        case .voice: isEnglish ? "Voice" : "语音"
        case .model: isEnglish ? "Models" : "模型"
        case .safety: isEnglish ? "Safety" : "安全"
        case .shortcuts: isEnglish ? "Shortcuts" : "快捷键"
        case .privacy: isEnglish ? "Privacy" : "隐私"
        case .about: isEnglish ? "About" : "关于"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .voice: "mic"
        case .model: "cpu"
        case .safety: "shield"
        case .shortcuts: "command"
        case .privacy: "lock"
        case .about: "info.circle"
        }
    }
    var searchKeywords: String {
        switch self {
        case .general: "通用 General 行为 Behaviour 语言 Language 输入模式 Input mode 执行延迟 Delay 桌面助手 Buddy 光标 Cursor 屏幕标注 Drawing 指针 Pointer 外观 Appearance 颜色模式 Color mode 强调色 Accent"
        case .voice: "语音 Voice 输入 Trigger 按住说话 Push-to-talk 免提 Hands-free 识别语言 Language 麦克风 Microphone 语音识别 Speech"
        case .model: "模型 Models 服务商 Provider OpenAI Anthropic Gemini OpenRouter 本机 Local 接口地址 Endpoint 当前模型 Model API Key 钥匙串 Keychain 测试连接 Test 截图清晰度 Detail Gemma Qwen3.5 FastVLM Jedi 视觉模型 Vision"
        case .safety: "安全 Safety 辅助功能 Accessibility 屏幕录制 Screen Recording 执行保护 Safeguards 二次确认 Confirm 高风险 Destructive 鼠标 Mouse"
        case .shortcuts: "快捷键 Shortcuts 悬浮窗 Toggle 语音 按住说话 Voice"
        case .privacy: "隐私 Privacy 截图 Screenshots 隐私模式 Private mode 密码 Passwords 不落盘 Ephemeral 钥匙串 Keychain"
        case .about: "关于 About 版本 Version 系统要求 Requirements macOS 菜单栏 Menu bar"
        }
    }
}

enum ExecutionDelayOption: String, CaseIterable, Identifiable {
    case adaptive = "智能"
    case none = "无延迟"
    case ms200 = "0.2 秒"
    case ms500 = "0.5 秒"
    case s1 = "1.0 秒"
    case s2 = "2.0 秒"
    case s3 = "3.0 秒"
    case custom = "自定义"
    var id: String { rawValue }
    func label(isEnglish: Bool) -> String {
        switch self {
        case .adaptive: isEnglish ? "Adaptive" : "智能"
        case .none: isEnglish ? "None" : "无延迟"
        case .ms200: isEnglish ? "0.2 s" : "0.2 秒"
        case .ms500: isEnglish ? "0.5 s" : "0.5 秒"
        case .s1: isEnglish ? "1.0 s" : "1.0 秒"
        case .s2: isEnglish ? "2.0 s" : "2.0 秒"
        case .s3: isEnglish ? "3.0 s" : "3.0 秒"
        case .custom: isEnglish ? "Custom" : "自定义"
        }
    }
}

enum PointerSpeedOption: String, CaseIterable, Identifiable {
    case slow = "慢速"
    case normal = "标准"
    case fast = "快速"
    var id: String { rawValue }
    func label(isEnglish: Bool) -> String {
        switch self {
        case .slow: isEnglish ? "Slow" : "慢速"
        case .normal: isEnglish ? "Normal" : "标准"
        case .fast: isEnglish ? "Fast" : "快速"
        }
    }
}

enum AppearanceOption: String, CaseIterable, Identifiable {
    case system = "跟随系统"
    case light = "浅色"
    case dark = "深色"
    var id: String { rawValue }
    var storageKey: String {
        switch self {
        case .system: "system"
        case .light: "light"
        case .dark: "dark"
        }
    }
}

enum AccentPreset: String, CaseIterable, Identifiable {
    case defaultAccent, indigo, emerald, amber, rose
    var id: String { rawValue }
    var label: String {
        switch self {
        case .defaultAccent: "默认"
        case .indigo: "靛紫"
        case .emerald: "翡翠"
        case .amber: "琥珀"
        case .rose: "玫红"
        }
    }
    func color(isDark: Bool) -> Color {
        switch self {
        case .defaultAccent: isDark ? Color(red: 0.039, green: 0.518, blue: 1.000) : Color(red: 0.000, green: 0.478, blue: 1.000)
        case .indigo: Color(red: 0.467, green: 0.424, blue: 0.965)
        case .emerald: Color(red: 0.145, green: 0.725, blue: 0.545)
        case .amber: Color(red: 0.945, green: 0.615, blue: 0.165)
        case .rose: Color(red: 0.925, green: 0.345, blue: 0.485)
        }
    }
}

extension Color {
    init(hex: String, fallback: Color) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            self = fallback
            return
        }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0
        )
    }

    func toHexString() -> String {
        let ns = NSColor(self).usingColorSpace(.sRGB) ?? NSColor.systemBlue
        return String(format: "#%02X%02X%02X", Int(round(ns.redComponent * 255)), Int(round(ns.greenComponent * 255)), Int(round(ns.blueComponent * 255)))
    }
}

struct LocalSpeechModel: Identifiable, Hashable {
    let id: String
    let name: String
    let sizeText: String
    let zhTag: String
    let enTag: String
    let zhDesc: String
    let enDesc: String

    func tag(isEnglish: Bool) -> String { isEnglish ? enTag : zhTag }
    func desc(isEnglish: Bool) -> String { isEnglish ? enDesc : zhDesc }

    static let catalog: [LocalSpeechModel] = [
        .init(
            id: "parakeet-v3",
            name: "Parakeet v3",
            sizeText: "670 MB",
            zhTag: "推荐",
            enTag: "Recommended",
            zhDesc: "快速且准确，支持 25 种欧洲语言。",
            enDesc: "Recommended. Accurate and quick, 25 European languages."
        ),
        .init(
            id: "canary-180m-flash",
            name: "Canary 180M Flash",
            sizeText: "580 MB",
            zhTag: "极速",
            enTag: "Fastest",
            zhDesc: "速度最快但偶有漏词，支持英、法、德、西语。",
            enDesc: "Fastest, slightly more missed words. EN, FR, DE, or ES."
        ),
        .init(
            id: "whisper-small",
            name: "Whisper Small",
            sizeText: "250 MB",
            zhTag: "轻量",
            enTag: "Compact",
            zhDesc: "体积最小，支持 99 种语言，单词识别略弱。",
            enDesc: "Smallest, 99 languages. Fast on Mac; weaker on single words."
        ),
        .init(
            id: "whisper-turbo",
            name: "Whisper Turbo",
            sizeText: "1.1 GB",
            zhTag: "高精度",
            enTag: "Accurate",
            zhDesc: "高精度 99 种语言识别，最高占用约 4 GB 内存。",
            enDesc: "Accurate, 99 languages. Uses up to 4 GB of memory."
        )
    ]
}

struct ModelProviderPreset: Identifiable, Hashable {
    let id: String
    let zhName: String
    let enName: String
    let defaultEndpoint: String
    let models: [String]
    let requiresKey: Bool

    func name(isEnglish: Bool) -> String { isEnglish ? enName : zhName }

    static let catalog: [ModelProviderPreset] = [
        .init(
            id: "openai",
            zhName: "OpenAI",
            enName: "OpenAI",
            defaultEndpoint: "https://api.openai.com/v1",
            models: ["gpt-4.1-mini", "gpt-4.1", "gpt-4o", "o4-mini"],
            requiresKey: true
        ),
        .init(
            id: "anthropic",
            zhName: "Anthropic",
            enName: "Anthropic",
            defaultEndpoint: "https://api.anthropic.com/v1",
            models: ["claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5"],
            requiresKey: true
        ),
        .init(
            id: "gemini",
            zhName: "Google Gemini",
            enName: "Google Gemini",
            defaultEndpoint: "https://generativelanguage.googleapis.com/v1beta/openai",
            models: ["gemini-2.5-flash", "gemini-2.5-pro", "gemini-2.0-flash"],
            requiresKey: true
        ),
        .init(
            id: "openrouter",
            zhName: "OpenRouter",
            enName: "OpenRouter",
            defaultEndpoint: "https://openrouter.ai/api/v1",
            models: ["openai/gpt-4.1-mini", "anthropic/claude-sonnet-4.5", "google/gemini-2.5-flash"],
            requiresKey: true
        ),
        .init(
            id: "custom",
            zhName: "自定义接口",
            enName: "Custom",
            defaultEndpoint: "",
            models: [],
            requiresKey: false
        )
    ]

    static func find(_ id: String) -> ModelProviderPreset {
        catalog.first(where: { $0.id == id }) ?? catalog[0]
    }
}

enum ConnectionTestStatus: Equatable {
    case idle
    case testing
    case success(Int)
    case failure(String)
}

enum ModelFetchStatus: Equatable {
    case idle
    case fetching
    case success(Int)
    case failure(String)
}

struct LocalNeuralVoice: Identifiable, Hashable {
    let id: String
    let zhName: String
    let enName: String
    let sizeText: String
    let zhSample: String
    let enSample: String
    let pitch: Float
    let baseRateOffset: Float

    func name(isEnglish: Bool) -> String { isEnglish ? enName : zhName }
    func sample(isEnglish: Bool) -> String { isEnglish ? enSample : zhSample }

    static let catalog: [LocalNeuralVoice] = [
        .init(
            id: "aoede",
            zhName: "Aoede · 轻松自然女声",
            enName: "Aoede · Natural Female",
            sizeText: "82 MB",
            zhSample: "你好，我是 Aoede。当前页面已经看好了，需要我帮你执行下一步吗？",
            enSample: "Hi, I'm Aoede. Your screen is ready—shall I take the next step for you?",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "kore",
            zhName: "Kore · 干练清晰女声",
            enName: "Kore · Clear Female",
            sizeText: "82 MB",
            zhSample: "你好，我是 Kore。所有操作步骤都已规划完成，随时可以开始执行。",
            enSample: "Hello, I'm Kore. Every step is planned and ready whenever you confirm.",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "puck",
            zhName: "Puck · 活泼青年男声",
            enName: "Puck · Upbeat Male",
            sizeText: "82 MB",
            zhSample: "嗨，我是 Puck！有什么桌面上的琐事，直接交给我来处理就好。",
            enSample: "Hey, I'm Puck! Just tell me what you need done on your desktop.",
            pitch: 1.0,
            baseRateOffset: 0.0
        ),
        .init(
            id: "charon",
            zhName: "Charon · 沉稳成熟男声",
            enName: "Charon · Calm Male",
            sizeText: "82 MB",
            zhSample: "你好，我是 Charon。我会稳妥地协助你完成每一步桌面操作。",
            enSample: "Hello, I'm Charon. I will carefully guide and execute each step on your Mac.",
            pitch: 1.0,
            baseRateOffset: 0.0
        )
    ]
}

struct SearchableSetting: Identifiable, Hashable {
    let id: String
    let zhTitle: String
    let enTitle: String
    let section: SettingsSection
    let keywords: String

    func title(isEnglish: Bool) -> String { isEnglish ? enTitle : zhTitle }

    static let all: [SearchableSetting] = [
        // 通用
        .init(id: "gen.language", zhTitle: "应用语言", enTitle: "App language", section: .general, keywords: "语言 Language 简体中文 English 跟随系统 System 偏好"),
        .init(id: "gen.speed", zhTitle: "执行延迟", enTitle: "Execution delay", section: .general, keywords: "行为 Behaviour 速度 Speed 延迟 Delay 时间 等待 自定义 Custom"),
        .init(id: "gen.pointer", zhTitle: "指针速度", enTitle: "Pointer speed", section: .general, keywords: "行为 Behaviour 鼠标 指针 Pointer Speed 速度"),
        .init(id: "gen.buddy", zhTitle: "显示桌面助手浮标", enTitle: "Show the buddy", section: .general, keywords: "行为 Behaviour 浮标 悬浮 助手 Buddy"),
        .init(id: "gen.cursor", zhTitle: "空闲时跟随光标", enTitle: "Follow my cursor when idle", section: .general, keywords: "行为 Behaviour 鼠标 光标 Cursor Idle"),
        .init(id: "gen.colorMode", zhTitle: "颜色模式", enTitle: "Color mode", section: .general, keywords: "外观 Appearance 主题 Theme 浅色 Light 深色 Dark 跟随系统 System"),
        .init(id: "gen.accent", zhTitle: "强调色", enTitle: "Accent color", section: .general, keywords: "外观 Appearance 颜色 Color 调色盘 Hex"),
        // 语音
        .init(id: "voice.realtime", zhTitle: "实时语音交互", enTitle: "Realtime voice interaction", section: .voice, keywords: "连续 语音交互 Live Voice"),
        .init(id: "voice.mic", zhTitle: "麦克风", enTitle: "Microphone", section: .voice, keywords: "语音输入 Voice Microphone Device 麦克风 输入源"),
        .init(id: "voice.source", zhTitle: "识别方式", enTitle: "Recognition", section: .voice, keywords: "语音输入 Cloud Local 云端 本地模型 Live"),
        .init(id: "voice.locale", zhTitle: "识别语言", enTitle: "Recognition language", section: .voice, keywords: "语音输入 语言 Language 中文 English"),
        .init(id: "voice.models", zhTitle: "本机语音模型", enTitle: "Local Models", section: .voice, keywords: "Parakeet Canary Whisper Small Turbo Download 下载"),
        .init(id: "voice.speak", zhTitle: "朗读回复", enTitle: "Speak replies", section: .voice, keywords: "语音朗读 Spoken replies TTS"),
        .init(id: "voice.persona", zhTitle: "语音音色", enTitle: "Voice", section: .voice, keywords: "语音朗读 语音库 Voice Library Aoede Kore Puck Charon 音色"),
        .init(id: "voice.rate", zhTitle: "语速", enTitle: "Rate", section: .voice, keywords: "语音朗读 Slow Fast 语速"),
        // 模型
        .init(id: "model.provider", zhTitle: "服务商", enTitle: "Provider", section: .model, keywords: "模型服务 OpenAI Anthropic Gemini OpenRouter 自定义"),
        .init(id: "model.endpoint", zhTitle: "接口地址", enTitle: "Endpoint URL", section: .model, keywords: "模型服务 Provider OpenAI Endpoint URL"),
        .init(id: "model.key", zhTitle: "API Key", enTitle: "API Key", section: .model, keywords: "模型服务 密钥 钥匙串 Keychain"),
        .init(id: "model.test", zhTitle: "连通性测试", enTitle: "Connection test", section: .model, keywords: "测试连接 Test Connection 延迟 Latency"),
        .init(id: "model.name", zhTitle: "当前模型", enTitle: "Active model", section: .model, keywords: "模型配置 Model ID gpt claude gemini"),
        .init(id: "model.detail", zhTitle: "截图清晰度", enTitle: "Screenshot detail", section: .model, keywords: "模型配置 视觉 Vision 自动 Auto 标准 Low 高清 High"),
        // 安全
        .init(id: "safety.confirm", zhTitle: "高风险操作确认", enTitle: "Confirm high-risk actions", section: .safety, keywords: "执行保护 Safeguards Confirm 删除 付款 密码 消息"),
        .init(id: "safety.countdown", zhTitle: "确认等待时间", enTitle: "Confirmation timeout", section: .safety, keywords: "执行保护 倒计时 Countdown seconds 秒 超时"),
        .init(id: "safety.pointerPause", zhTitle: "移动指针时暂停", enTitle: "Pause when pointer moves", section: .safety, keywords: "鼠标移动 暂停 接管"),
        // 快捷键
        .init(id: "key.toggle", zhTitle: "显示或隐藏悬浮窗", enTitle: "Show or hide assistant", section: .shortcuts, keywords: "全局 快捷键 Toggle Overlay"),
        .init(id: "key.voice", zhTitle: "按住说话", enTitle: "Push to Talk", section: .shortcuts, keywords: "语音 Voice 输入 快捷键"),
        .init(id: "key.mic", zhTitle: "语音输入开关", enTitle: "Toggle voice input", section: .shortcuts, keywords: "麦克风 Mic 语音 Dictation"),
        // 隐私
        .init(id: "priv.scope", zhTitle: "共享范围", enTitle: "Sharing scope", section: .privacy, keywords: "截图 屏幕 应用 App Screen Share"),
        .init(id: "priv.mask", zhTitle: "屏蔽敏感信息", enTitle: "Mask sensitive info", section: .privacy, keywords: "截图隐私 Capture Private Password 密码 敏感信息"),
        .init(id: "privacy.ax", zhTitle: "辅助功能权限", enTitle: "Accessibility permission", section: .privacy, keywords: "系统权限 Accessibility 辅助功能"),
        .init(id: "privacy.mic", zhTitle: "麦克风权限", enTitle: "Microphone permission", section: .privacy, keywords: "系统权限 Microphone 麦克风 语音"),
        .init(id: "privacy.screen", zhTitle: "屏幕录制权限", enTitle: "Screen recording permission", section: .privacy, keywords: "系统权限 Screen Recording 屏幕录制"),
        .init(id: "privacy.memory", zhTitle: "短期与长期记忆", enTitle: "Short- & Long-Term Memory", section: .privacy, keywords: "记忆 短期 长期 偏好 经验 memory preference lesson"),
    ]
}

