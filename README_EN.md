<div align="center">

<img src="Sources/SkydiveLite/Resources/skydive-lite-app-icon.png" alt="OpenDive Icon" width="96" />

# OpenDive

**Native macOS vision-driven desktop GUI automation assistant (Skydive Lite)**

Observe your screen and macOS Accessibility tree in a closed loop, and automate desktop apps with human-like mouse/keyboard control and voice feedback.

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![Platform](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![License](https://img.shields.io/badge/License-MIT--NC-orange?style=flat-square)](LICENSE)

</div>

---

## Overview

OpenDive (packaged as `Skydive Lite.app`) is a native macOS SwiftUI + AppKit desktop GUI agent. It brings together vision-capable LLMs, the macOS Accessibility tree, real-time voice input/output, and human-like input synthesis inside a lightweight always-on-top floating pill—with no Electron runtime or browser extension required.

## Quick Start

### Option 1: Download Prebuilt Release (Recommended)

Download the latest release (`v1.0.0`) from [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest):

- `OpenDive-1.0.0-macOS-arm64.dmg` (drag into `/Applications`)
- `OpenDive-1.0.0-macOS-arm64.zip`
- `SHA256SUMS.txt` (checksum verification)

> **First Launch Note**: Open-source builds are signed locally/ad-hoc and are not notarized with an Apple Developer ID. If macOS Gatekeeper blocks the app, run:
>
> ```sh
> xattr -cr "/Applications/Skydive Lite.app"
> ```

### Option 2: Build from Source

Requirements: **macOS 14+** and **Xcode Command Line Tools** (Swift 5.10+):

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/Skydive Lite.app"
```

### Required Permissions

Grant the following in **System Settings → Privacy & Security**:

| Permission | Purpose | Note |
| --- | --- | --- |
| **Screen Recording** | Capture the screen for vision planning | Required for observation |
| **Accessibility** | Read UI trees & synthesize mouse/keyboard input | Restart app after enabling |
| **Microphone** | Capture spoken commands | Required for voice input |
| **Speech Recognition** | Convert speech to task text | Required for system dictation |

## Key Features

- **Always-On-Top Floating Pill**: Compact translucent pill with a stable layout across every execution state, supporting text entry, push-to-talk, and continuous voice input.
- **Human-Like Control**: 120 Hz cubic-Bézier cursor trajectories with minimum-jerk easing, natural target micro-offsets, realistic typing cadence, staged modifier hotkeys, Dock/Spotlight app launching, and 100% native macOS cursor behavior.
- **Closed-Loop Observe–Act Execution**: Combines ScreenCaptureKit screenshots with Accessibility tree grounding, validates actions before dispatch, and stops promptly once tasks complete.
- **Per-Step Voice Feedback**: Queued spoken narration for each step, already-open app notices, and clear completion/failure/pause/stop announcements.
- **Multi-Provider & Bilingual UI**: Supports OpenAI, Anthropic, Gemini, OpenRouter, and custom OpenAI-compatible endpoints with instant Chinese/English switching.

## Architecture

```mermaid
flowchart LR
    A["Observe<br/>ScreenCaptureKit + AX Tree"] --> B["Plan<br/>Vision LLM Stream"]
    B --> C["Validate & Safety<br/>ActionValidator + SafetyPolicy"]
    C --> D["Human-Like Act<br/>120Hz CGEvent / Dock / Spotlight"]
    D --> E["Voice Feedback<br/>Per-step Speech"]
    D --> A
```

### Repository Structure

```text
opendive/
├── Package.swift                  # Swift Package manifest (macOS 14+, Swift 5.10+)
├── Info.plist                     # App metadata & privacy usage strings
├── build-app.sh                   # Release build & .app bundle script
├── Sources/SkydiveLite/
│   ├── App/                       # App entry, menu bar & task state coordinator
│   ├── UI/
│   │   ├── Components/            # Shared design-system controls
│   │   ├── FloatingPanel/         # Floating pill, global shortcuts & voice visualizer
│   │   └── Settings/              # Settings UI, config models & voice preview player
│   ├── Backend/
│   │   ├── Audio/                 # Speech recognition, TTS playback & model manager
│   │   ├── Automation/            # Human-like executor, local apps & instant commands
│   │   ├── Capture/               # ScreenCaptureKit capture & ring buffer
│   │   ├── Context/               # macOS Accessibility tree extraction
│   │   ├── Core/                  # Protocols, permissions & action validator
│   │   ├── Diagnostics/           # Local JSONL execution trace logger
│   │   ├── Live/                  # Live realtime multimodal session
│   │   ├── Providers/             # OpenAI / Anthropic adapters & planner contract
│   │   ├── Safety/                # Risk policy & sensitive-field blocking
│   │   └── Session/               # Observe–act closed-loop coordinator
│   ├── Persistence/               # Typed settings snapshot & Keychain helpers
│   └── Resources/                 # App icons
├── Resources/VoiceSamples/        # Bundled voice preview MP3 samples
├── docs/DESIGN_PLAN.md            # Design specification
├── scripts/                       # Release packaging & backend test scripts
└── .github/workflows/ci.yml       # macOS GitHub Actions build workflow
```

## Default Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥ K` | Toggle floating panel (stops active task if running) |
| `⌥ V` | Hold to speak, release to transcribe and submit |
| `⌥ M` | Toggle voice input / continuous voice mode |
| `Esc` | Stop current task or hide panel |
| Mouse / Key input | Immediately pauses automation and returns control to user |

## Supported Providers

| Provider | Default Endpoint | Notes |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | Streaming Chat Completions vision planner |
| Anthropic | `https://api.anthropic.com/v1` | Native `/messages` multimodal adapter |
| Gemini | OpenAI-compatible URL | Vision-capable Gemini models |
| OpenRouter | OpenAI-compatible URL | Unified gateway for multimodal models |
| Custom Endpoint | Any OpenAI-compatible URL | Proxies, self-hosted gateways, or local servers |

API keys are stored exclusively in the **macOS Keychain**.

## Safety & Privacy

- **Instant User Takeover**: Real mouse or keyboard activity immediately pauses execution and hands control back.
- **Sensitive Field Protection**: Password fields (`AXSecureTextField`) are redacted from screenshots and blocked from automated interaction.
- **High-Risk Confirmation**: Actions involving deletion, payments, sign-out, or destructive shortcuts trigger a native confirmation modal (`NSAlert`).
- **Local Diagnostics Only**: Execution traces are written locally to `~/Library/Logs/SkydiveLite/Tasks/`.

## License & Disclaimer

### License (MIT-NC — Non-Commercial)

OpenDive is licensed under the **[MIT Non-Commercial License (MIT-NC)](LICENSE)**, Copyright © 2026 **GaoXiang Yu (HITYGX)**.

| Category | Terms |
| --- | --- |
| **Permissions** | Personal use, academic/educational research, copying, modification, merging, and non-commercial distribution |
| **Prohibitions** | Commercial use, sale, sublicensing, or integration into paid products/commercial services is prohibited without prior written authorization |
| **Conditions** | Preserve the original copyright and license notice in all copies or substantial portions |
| **Limitations** | Provided "AS IS" without warranty or liability of any kind |

For commercial licensing inquiries, please contact the copyright holder via [GitHub Issues](https://github.com/HITYGX/opendive/issues). See [LICENSE](LICENSE) for the full text.

### Automation & Third-Party Disclaimer

- OpenDive performs real mouse and keyboard actions inside your macOS session. Do not run it unattended for irreversible system changes, financial transactions, or production workflows.
- When connecting third-party LLM providers, you are responsible for complying with their terms of service, privacy policies, and securing your own API keys.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) and [CHANGELOG.md](CHANGELOG.md).
