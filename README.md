<div align="center">

<img src="Sources/SkydiveLite/Resources/skydive-lite-app-icon.png" alt="OpenDive Icon" width="96" />

# OpenDive

**原生 macOS 视觉驱动桌面自动化助手（Skydive Lite）**

通过屏幕截图与 macOS Accessibility 闭环理解界面，以拟人化的鼠标键盘操作与语音交互替你完成桌面任务。

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![License](https://img.shields.io/badge/License-MIT--NC-orange?style=flat-square)](LICENSE)

</div>

---

## 项目简介

OpenDive（应用包名：`Skydive Lite.app`）是一款基于 SwiftUI + AppKit 构建的原生 macOS 桌面 GUI Agent。它将视觉大语言模型、macOS 辅助功能树（Accessibility）、语音输入/播报以及拟人化输入控制整合到一个轻量的常驻悬浮窗中，无需依赖 Electron 或浏览器插件即可直接操作本机桌面应用。

## 快速开始

### 方式一：下载预编译 Release（推荐）

前往 [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest) 下载最新版本（`v1.0.0`）：

- `OpenDive-1.0.0-macOS-arm64.dmg`（推荐，拖入 `Applications` 即可）
- `OpenDive-1.0.0-macOS-arm64.zip`
- `SHA256SUMS.txt`（完整性校验）

> **首次打开提示**：由于开源构建使用本地/ad-hoc 签名，尚未经过 Apple Developer ID 公证。若 macOS Gatekeeper 提示“无法验证开发者”或“已损坏”，请在终端执行：
>
> ```sh
> xattr -cr "/Applications/Skydive Lite.app"
> ```

### 方式二：从源码构建

环境要求：**macOS 14+**、**Xcode Command Line Tools**（Swift 5.10+）：

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/Skydive Lite.app"
```

### 权限配置

首次使用请在 **系统设置 → 隐私与安全性** 中授权以下权限：

| 权限 | 用途 | 备注 |
| --- | --- | --- |
| **屏幕录制**（Screen Recording） | 捕获当前画面供视觉模型理解 | 授权后生效 |
| **辅助功能**（Accessibility） | 读取界面控件树并模拟鼠标/键盘操作 | 授权后需重启应用 |
| **麦克风**（Microphone） | 采集语音指令 | 使用语音输入时必需 |
| **语音识别**（Speech Recognition） | 将语音实时转为文字指令 | 使用系统识别时必需 |

## 核心能力

- **常驻悬浮窗交互**：轻量置顶胶囊悬浮窗，固定布局不随状态闪烁跳动，支持文本输入、按住说话与连续语音识别。
- **拟人化桌面控制**：120 Hz 三次贝塞尔平滑鼠标轨迹（minimum-jerk 缓动）、控件安全区自然偏移点击、拟人打字节奏、分步修饰键组合键、优先通过 Dock / Spotlight 启动应用，并完全遵循 macOS 原生光标隐藏/显示规则。
- **观察–规划–执行闭环**：融合 ScreenCaptureKit 截图与 Accessibility 控件树定位元素，校验动作合法性并在完成后及时停止，避免多余等待与重复操作。
- **分步语音反馈**：每执行一步及目标应用已打开、任务完成、失败、暂停、停止时均进行自然语音播报（排队不截断，支持系统自然音色与内置试听）。
- **多模型服务商与双语界面**：支持 OpenAI、Anthropic、Gemini、OpenRouter 及任意 OpenAI-compatible 自定义接口；内置简体中文 / English 实时无缝切换。

## 系统架构

```mermaid
flowchart LR
    A["Observe<br/>ScreenCaptureKit + AX Tree"] --> B["Plan<br/>Vision LLM Stream"]
    B --> C["Validate & Safety<br/>ActionValidator + SafetyPolicy"]
    C --> D["Human-Like Act<br/>120Hz CGEvent / Dock / Spotlight"]
    D --> E["Voice Feedback<br/>Per-step Speech"]
    D --> A
```

### 目录结构

```text
opendive/
├── Package.swift                  # Swift Package 清单（macOS 14+, Swift 5.10+）
├── Info.plist                     # 应用元数据与系统权限说明
├── build-app.sh                   # Release 构建与打包 .app 脚本
├── Sources/SkydiveLite/
│   ├── App/                       # 应用入口、菜单栏与任务协调状态机
│   │   ├── SkydiveLiteApp.swift
│   │   └── AgentModel.swift
│   ├── UI/
│   │   ├── Components/            # 设计系统通用控件（DesignSystemControls）
│   │   ├── FloatingPanel/         # 常驻悬浮窗、全局快捷键与语音动效
│   │   └── Settings/              # 设置主视图、配置模型与音色预览
│   ├── Backend/
│   │   ├── Audio/                 # 语音识别输入、TTS 播报与模型管理
│   │   ├── Automation/            # 拟人化执行器、本地应用与快捷指令
│   │   ├── Capture/               # ScreenCaptureKit 截图与环形缓存
│   │   ├── Context/               # macOS Accessibility 控件树解析
│   │   ├── Core/                  # 公共协议、权限校验与动作校验器
│   │   ├── Diagnostics/           # 任务执行轨迹 JSONL 日志
│   │   ├── Live/                  # 实时语音/多模态交互会话
│   │   ├── Providers/             # OpenAI / Anthropic 适配与 Prompt 契约
│   │   ├── Safety/                # 风险分级、敏感字段拦截与确认策略
│   │   └── Session/               # 观察-执行闭环会话控制器
│   ├── Persistence/               # 配置快照与 macOS Keychain 管理
│   └── Resources/                 # 应用图标（icns / png）
├── Resources/VoiceSamples/        # 内置语音音色试听样本（mp3）
├── docs/DESIGN_PLAN.md            # 设计规划文档
├── scripts/                       # 打包发布脚本与后端验证脚本
└── .github/workflows/ci.yml       # macOS GitHub Actions 构建校验
```

## 默认快捷键

| 快捷键 | 功能 |
| --- | --- |
| `⌥ K` | 显示 / 隐藏悬浮窗（任务执行中按下立即停止） |
| `⌥ V` | 按住说话，松开后自动识别并提交 |
| `⌥ M` | 切换语音输入 / 实时连续语音模式 |
| `Esc` | 停止当前任务或隐藏悬浮窗 |
| 移动鼠标 / 按键 | 执行过程中立即触发用户接管并暂停任务 |

> 所有快捷键均可在设置页「快捷键」中自定义并自动检测系统冲突。

## 支持的模型服务商

| 服务商 | 默认接口 | 说明 |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | 原生 Chat Completions 视觉流式规划 |
| Anthropic | `https://api.anthropic.com/v1` | 原生 `/messages` 多模态适配 |
| Gemini | OpenAI 兼容端点 | 支持视觉理解模型 |
| OpenRouter | OpenAI 兼容端点 | 统一接入多种多模态模型 |
| 自定义端点 | 任意 OpenAI-compatible URL | 支持中转、自建网关或本地推理服务 |

API Key 仅保存在本机 **macOS 钥匙串（Keychain）** 中，不写入代码仓库或配置文件。

## 安全与隐私机制

- **随时接管中断**：执行或等待模型输出期间，检测到真实鼠标移动或键盘输入立即暂停并交还控制权。
- **敏感区域保护**：截图前自动遮蔽密码框（`AXSecureTextField`），并拦截对密码、验证码等敏感控件的自动点击与输入。
- **高风险二次确认**：涉及删除、支付、退出登录或危险快捷键的操作时，弹出原生确认对话框（确认执行 / 跳过 / 取消）。
- **最小化数据落盘**：API Key 仅存入 macOS Keychain；诊断轨迹仅保存在本机 `~/Library/Logs/SkydiveLite/Tasks/` 便于排查。

## 开源协议与免责声明

### 许可协议（MIT-NC 非商业许可）

本项目采用 **[MIT Non-Commercial License (MIT-NC)](LICENSE)**，版权所有 © 2026 **GaoXiang Yu (HITYGX)**。

| 类别 | 说明 |
| --- | --- |
| **允许（Permissions）** | 个人使用、学习研究、复制、修改、合并及非商业分发 |
| **禁止（Prohibitions）** | 未经版权方书面授权，禁止用于商业用途、商业销售、商业再许可或集成至收费产品/商业服务中 |
| **条件（Conditions）** | 在所有副本或软件的重要部分中必须保留原版权声明与许可声明 |
| **限制（Limitations）** | 软件按“原样”（AS IS）提供，不附带任何明示或暗示的担保；作者不对使用引发的任何损失承担责任 |

如需商业授权，请通过 [GitHub Issues](https://github.com/HITYGX/opendive/issues) 或邮箱联系版权方。完整英文协议文本请参阅仓库根目录下的 [LICENSE](LICENSE) 文件。

### 自动化与第三方服务免责声明

- OpenDive 直接在你的 macOS 用户会话中模拟真实鼠标与键盘操作。请勿在无人看管的情况下将其用于不可逆的系统管理、金融交易或生产环境操作，并确保始终留意高风险确认提示。
- 使用第三方模型服务（如 OpenAI、Anthropic、Gemini、OpenRouter 或自定义 API）时，请自行遵守对应服务商的使用条款与隐私政策，并妥善保管你的 API Key。

## 参与贡献

欢迎提交 Issue 与 Pull Request，详见 [CONTRIBUTING.md](CONTRIBUTING.md) 与 [CHANGELOG.md](CHANGELOG.md)。
