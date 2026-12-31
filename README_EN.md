<div align="center">

<img src="Sources/OpenDive/Resources/opendive-app-icon.png" alt="OpenDive" width="88" />

# OpenDive

A macOS desktop assistant that sees your screen and gets things done

[中文](README.md) · [English](README_EN.md)

[![Release](https://img.shields.io/github/v/release/HITYGX/opendive?style=flat-square&color=0A84FF)](https://github.com/HITYGX/opendive/releases/latest)
[![macOS](https://img.shields.io/badge/macOS-14%2B-111111?style=flat-square&logo=apple)](https://www.apple.com/macos/)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue?style=flat-square)](LICENSE)

</div>

---

## Features

- **Always Ready**: Floating capsule that stays on top, supporting text, push-to-talk, and continuous voice input.
- **Natural Control**: Smoothly moves the pointer, clicks, drags, and types like a person — move your mouse anytime to take over.
- **Voice Feedback**: Speaks clear status updates for each step and final results.
- **Remembers Your Habits**: Keeps track of recent tasks, your preferences, and lessons learned along the way.
- **Flexible & Bilingual**: Works with OpenAI, Anthropic, Gemini, OpenRouter, and custom endpoints, with live Chinese/English switching.

## Install & Run

### Download Release

Grab `OpenDive-1.0.0-macOS-arm64.dmg` from [GitHub Releases](https://github.com/HITYGX/opendive/releases/latest) and drag it to `/Applications`. If Gatekeeper blocks first launch:

```sh
xattr -cr "/Applications/OpenDive.app"
```

### Run from Source

```sh
git clone https://github.com/HITYGX/opendive.git
cd opendive
./build-app.sh
open ".build/OpenDive.app"
```

On first launch, enable **Screen Recording**, **Accessibility** (restart the app after granting), **Microphone**, and **Speech Recognition** in **System Settings → Privacy & Security**.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| `⌥ K` | Toggle floating bar (stops active task if running) |
| `⌥ V` | Hold to speak, release to submit |
| `⌥ M` | Toggle voice input / continuous voice mode |
| `Esc` / Mouse move | Stop or pause and hand control back |

## License

Licensed under the **[MIT License](LICENSE)**.
