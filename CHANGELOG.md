# Changelog

All notable changes to OpenDive (Skydive Lite) will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.0.0] - 2026-12-30

### Added
- **Floating Assistant Pill**: Always-on-top translucent macOS pill with text input, push-to-talk / continuous voice recognition, and global shortcuts (`⌥K`, `⌥V`, `⌥M`).
- **Closed-Loop GUI Automation**: Combines ScreenCaptureKit screenshots with macOS Accessibility tree grounding and multi-turn streaming LLM planning.
- **Human-Like Control**: 120 Hz cubic-Bézier mouse trajectory with minimum-jerk easing, natural typing cadence, staged modifier hotkeys, Dock/Spotlight app launching, and native macOS cursor behavior.
- **Per-Step Voice Feedback**: Queued speech narration for each execution step, already-open app notices, and clear completion/failure/pause/stop announcements.
- **Multi-Provider Support & Bilingual UI**: Supports OpenAI, Anthropic, Gemini, OpenRouter, and custom OpenAI-compatible endpoints with real-time Simplified Chinese / English switching.

### Safety & Privacy
- Instant user takeover detection that pauses execution when the user moves the mouse or presses a key.
- Automatic password/secure-field redaction and interaction blocking.
- Native modal confirmation dialog (`NSAlert`) for high-risk actions.
- API keys stored exclusively in the macOS Keychain.

### Architecture & Distribution
- Modularized Swift source layout under `App/`, `UI/`, `Backend/`, and `Persistence/`.
- Added GitHub Actions macOS build workflow (`.github/workflows/ci.yml`).
- Added release packaging script (`scripts/package-release.sh`) producing `.dmg`, `.zip`, and `SHA256SUMS.txt`.
