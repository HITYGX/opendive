#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
BIN="/tmp/opendive_backend_regression"
CLANG_MODULE_CACHE_PATH=/tmp/clang-module-cache swiftc \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework AppKit -framework AVFoundation -framework CoreAudio -framework CoreGraphics \
  -framework ScreenCaptureKit -framework Security -framework Speech -framework ApplicationServices \
  Sources/OpenDive/Persistence/BackendSettings.swift \
  Sources/OpenDive/Backend/Diagnostics/ExecutionTrace.swift \
  Sources/OpenDive/Backend/Core/BackendCore.swift \
  Sources/OpenDive/Backend/Core/PermissionService.swift \
  Sources/OpenDive/Backend/Audio/VoiceInputService.swift \
  Sources/OpenDive/Backend/Audio/SpeechPlaybackService.swift \
  Sources/OpenDive/Backend/Capture/ScreenCaptureService.swift \
  Sources/OpenDive/Backend/Capture/ScreenCaptureRing.swift \
  Sources/OpenDive/Backend/Context/AccessibilityContext.swift \
  Sources/OpenDive/Backend/Providers/ModelProvider.swift \
  Sources/OpenDive/Backend/Safety/SafetyPolicy.swift \
  Sources/OpenDive/Backend/Automation/InstantCommandRouter.swift \
  Sources/OpenDive/Backend/Automation/LocalApplications.swift \
  Sources/OpenDive/Backend/Automation/ActionExecutor.swift \
  Sources/OpenDive/Backend/Session/TaskSession.swift \
  scripts/verify_backend.swift \
  -o "$BIN"
"$BIN"
