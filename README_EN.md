<div align="center">

<img src="Sources/SkydiveLite/Resources/skydive-lite-app-icon.png" alt="OpenDive" width="88" />

# OpenDive

Native macOS vision-driven desktop automation assistant

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![Swift](https://img.shields.io/badge/Swift-5.10%2B-F05138?style=flat-square&logo=swift&logoColor=white)](https://www.swift.org/)
[![License: MITNC-1.1](https://img.shields.io/badge/License-MITNC--1.1-red?style=flat-square)](LICENSE)

</div>

---

## Features

- **Floating Pill**: Always-on-top translucent capsule with text input, push-to-talk, and continuous voice input.
- **Human-Like Control**: 120 Hz cubic-Bézier cursor trajectories, natural typing cadence, Dock / Spotlight app launching, and native macOS cursor behavior.
- **Observe–Act Loop**: ScreenCaptureKit screenshots paired with Accessibility tree grounding for streaming multi-turn planning.
- **Per-Step Voice Feedback**: Real-time spoken narration for each action and completion/failure status.
- **Multi-Provider & Bilingual**: Works with OpenAI, Anthropic, Gemini, OpenRouter, and custom OpenAI-compatible endpoints (API keys stored in macOS Keychain); instant Chinese/English switching.

## Install & Build

### Download Release

Grab `OpenDive-1.0.0-macOS-arm64.dmg` from [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest) and drag it to `/Applications`. If Gatekeeper blocks first launch:

```sh
xattr -cr "/Applications/Skydive Lite.app"
```

### Build from Source

Requires macOS 14+ and Xcode Command Line Tools (Swift 5.10+):

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/Skydive Lite.app"
```

### Permissions

Enable **Screen Recording**, **Accessibility** (restart app after granting), **Microphone**, and **Speech Recognition** in **System Settings → Privacy & Security**.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥ K` | Toggle floating pill (stops active task if running) |
| `⌥ V` | Hold to speak, release to transcribe and submit |
| `⌥ M` | Toggle voice input / continuous voice mode |
| `Esc` / Mouse move | Stop task or pause and hand control back |

## How It Works

```mermaid
flowchart LR
    A["Observe<br/>ScreenCaptureKit + AX"] --> B["Plan<br/>Vision LLM"]
    B --> C["Act<br/>120Hz CGEvent / Dock / Spotlight"]
    C --> D["Speak<br/>Per-step Voice"]
    C --> A
```

## License

Licensed under **[MIT + No Capture License (MITNC-1.1)](LICENSE)**: full MIT permissions (including commercial use) for all non-excluded parties; all rights reserved against AI labs engaging in asymmetric research restriction or VIP gating.
