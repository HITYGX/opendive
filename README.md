<div align="center">

<img src="Sources/OpenDive/Resources/opendive-app-icon.png" alt="OpenDive" width="88" />

# OpenDive

懂屏幕、会动手的 macOS 桌面助手

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)

</div>

---

## 功能特点

- **随时唤起**：常驻置顶悬浮条，支持文字输入、按住说话和连续语音交互。
- **像人一样操作**：自然移动鼠标、点击、拖拽与输入，随时动一下鼠标就能接管。
- **实时语音反馈**：每一步操作和任务结果都有清晰语音提示。
- **记住你的习惯**：自动记住最近任务上下文、你的偏好与常用操作经验。
- **自由切换模型与语言**：支持 OpenAI、Anthropic、Gemini、OpenRouter 及自定义服务，内置中英文界面。

## 安装与使用

### 下载 Release

前往 [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest) 下载 `OpenDive-1.0.0-macOS-arm64.dmg` 并拖入「应用程序」。首次打开若提示未公证：

```sh
xattr -cr "/Applications/OpenDive.app"
```

### 从源码运行

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/OpenDive.app"
```

首次使用请在「系统设置 → 隐私与安全性」中开启 **屏幕录制**、**辅助功能**（授权后重启应用）、**麦克风** 与 **语音识别**。

## 快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌥ K` | 显示 / 隐藏悬浮条（执行中按下即停止） |
| `⌥ V` | 按住说话，松开自动识别提交 |
| `⌥ M` | 切换语音输入 / 连续语音模式 |
| `Esc` / 移动鼠标 | 停止或暂停并交还控制权 |

## 许可协议

本项目采用 **[MIT License](LICENSE)** 开源协议发布。
