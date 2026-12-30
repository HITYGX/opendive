#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
APP=".build/Skydive Lite.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SkydiveLite "$APP/Contents/MacOS/SkydiveLite"
cp Info.plist "$APP/Contents/Info.plist"
if [ -f "Sources/SkydiveLite/Resources/skydive-lite-about-icon.png" ]; then
    cp "Sources/SkydiveLite/Resources/skydive-lite-about-icon.png" "$APP/Contents/Resources/"
fi
if [ -f "Sources/SkydiveLite/Resources/SkydiveLite.icns" ]; then
    cp "Sources/SkydiveLite/Resources/SkydiveLite.icns" "$APP/Contents/Resources/"
fi
if [ -d "Resources/VoiceSamples" ]; then
    mkdir -p "$APP/Contents/Resources/VoiceSamples"
    cp Resources/VoiceSamples/*.mp3 "$APP/Contents/Resources/VoiceSamples/"
fi
SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development/ {print $2; exit}')
if [ -n "$SIGN_IDENTITY" ]; then
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"
    echo "Signed $APP with $SIGN_IDENTITY"
else
    codesign --force --deep --sign - "$APP"
    echo "Signed $APP (ad-hoc)"
fi
echo "Built $APP"
