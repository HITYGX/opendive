#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="/tmp/skydive_backend_regression"
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache swiftc \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework CoreGraphics \
  -framework ScreenCaptureKit -framework Security -framework Speech -framework ApplicationServices \
  Sources/SkydiveLite/Persistence/BackendSettings.swift \
  Sources/SkydiveLite/Backend/Diagnostics/ExecutionTrace.swift \
  Sources/SkydiveLite/Backend/Core/BackendCore.swift \
  Sources/SkydiveLite/Backend/Core/PermissionService.swift \
  Sources/SkydiveLite/Backend/Audio/VoiceInputService.swift \
  Sources/SkydiveLite/Backend/Audio/SpeechPlaybackService.swift \
  Sources/SkydiveLite/Backend/Capture/ScreenCaptureService.swift \
  Sources/SkydiveLite/Backend/Capture/ScreenCaptureRing.swift \
  Sources/SkydiveLite/Backend/Context/AccessibilityContext.swift \
  Sources/SkydiveLite/Backend/Providers/ModelProvider.swift \
  Sources/SkydiveLite/Backend/Safety/SafetyPolicy.swift \
  Sources/SkydiveLite/Backend/Automation/InstantCommandRouter.swift \
  Sources/SkydiveLite/Backend/Automation/LocalApplications.swift \
  Sources/SkydiveLite/Backend/Automation/ActionExecutor.swift \
  Sources/SkydiveLite/Backend/Session/TaskSession.swift \
  scripts/verify_backend.swift \
  -o "$BIN"
"$BIN"
