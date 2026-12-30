<div align="center">

<img src="Sources/SkydiveLite/Resources/skydive-lite-app-icon.png" alt="OpenDive" width="88" />

# OpenDive

原生 macOS 视觉驱动桌面自动化助手

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red?style=flat-square)](LICENSE)

</div>

---

## 核心特性

- **常驻悬浮窗**：置顶半透明胶囊，支持文本、按住说话与连续语音输入。
- **拟人化操作**：120 Hz 贝塞尔平滑鼠标轨迹、自然打字节奏、Dock / Spotlight 启动应用，遵循 macOS 原生光标行为。
- **观察–执行闭环**：ScreenCaptureKit 截图 + Accessibility 控件树定位，多轮流式规划与验证。
- **分步语音反馈**：每步操作与完成 / 失败状态实时自然语音播报。
- **多模型与双语**：支持 OpenAI、Anthropic、Gemini、OpenRouter 及自定义 OpenAI-compatible 端点，API Key 存于 macOS Keychain；支持中英文实时切换。

## 安装与使用

### 下载 Release

前往 [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest) 下载 `OpenDive-1.0.0-macOS-arm64.dmg` 并拖入「应用程序」。首次打开若提示未公证：

```sh
xattr -cr "/Applications/Skydive Lite.app"
```

### 源码构建

需要 macOS 14+ 与 Xcode Command Line Tools（Swift 5.10+）：

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/Skydive Lite.app"
```

### 系统权限

在「系统设置 → 隐私与安全性」中开启 **屏幕录制**、**辅助功能**（授权后需重启应用）、**麦克风** 与 **语音识别**。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌥ K` | 显示 / 隐藏悬浮窗（执行中按下即停止） |
| `⌥ V` | 按住说话，松开后自动识别提交 |
| `⌥ M` | 切换语音输入 / 连续语音模式 |
| `Esc` / 移动鼠标 | 停止当前任务或暂停并交还控制权 |

## 工作原理

```mermaid
flowchart LR
    A["Observe<br/>ScreenCaptureKit + AX"] --> B["Plan<br/>Vision LLM"]
    B --> C["Act<br/>120Hz CGEvent / Dock / Spotlight"]
    C --> D["Speak<br/>Per-step Voice"]
    C --> A
```

## 许可协议

本项目采用 **[MIT + No Capture License (MITNC-1.1)](LICENSE)** 发布：对非排除方保留完整 MIT 权限（含自由商用），对存在非对称研究限制或非对称 VIP 门控的 AI 实验室保留全部权利。
