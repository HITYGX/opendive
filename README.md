# OpenDive (Skydive Lite)

原生 macOS（SwiftUI + AppKit）桌面 GUI 自动化助手，基于支持视觉理解的大语言模型，通过截图与辅助功能树（Accessibility）闭环观察并模拟人类操作桌面应用。

## 核心特性

- **常驻悬浮窗交互**：半透明置顶胶囊悬浮窗，支持文本输入、按住说话 / 连续语音识别及全局快捷键唤醒与中断。
- **拟人化桌面操作**：120 Hz 三次贝塞尔平滑鼠标轨迹与缓动、自然打字节奏、分步修饰键快捷键、优先通过 Dock / Spotlight 启动应用，并完全遵循 macOS 原生鼠标光标行为。
- **观察-执行闭环**：结合屏幕截图与 macOS Accessibility 控件树定位元素，多轮验证界面变化，完成后及时停止。
- **分步语音反馈**：执行每一步操作及任务完成、失败、暂停、停止、应用已打开时提供自然语音播报（支持系统音色与内置音色预览）。
- **安全与隐私保护**：检测到用户移动鼠标或键盘输入时自动暂停交还控制权；自动遮蔽并拦截密码框操作；高风险操作通过原生弹窗二次确认；API Key 仅保存在 macOS 钥匙串。
- **多模型与双语界面**：兼容 OpenAI、Anthropic、Gemini、OpenRouter 及任意 OpenAI-compatible 自定义接口；支持简体中文与英文实时切换。

## 环境要求与构建

需要 **macOS 14+** 与 **Xcode Command Line Tools**（Swift 5.10+）：

```sh
./build-app.sh
open ".build/Skydive Lite.app"
```

在设置窗口中选择模型服务商，填写接口地址、模型名称与 API Key（保存于 macOS 钥匙串）。

> 本地构建默认使用本机可用的 Apple Development 证书签名，若未检测到证书则回退为 ad-hoc 签名（未进行 Developer ID 公证）。

## 系统权限

请在 **系统设置 → 隐私与安全性** 中为应用授予以下权限：

- **屏幕录制**（Screen Recording）：用于观察当前屏幕画面。
- **辅助功能**（Accessibility）：用于读取界面控件树并模拟鼠标/键盘输入（授权后需重启应用）。
- **麦克风**（Microphone）与 **语音识别**（Speech Recognition）：用于语音指令输入。

## 许可协议

本项目采用 [MIT License](LICENSE) 开源。
