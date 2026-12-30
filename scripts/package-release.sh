#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Info.plist)}"
APP_NAME="Skydive Lite.app"
APP_SRC=".build/${APP_NAME}"
DIST_DIR="dist"
STAGE_DIR="${DIST_DIR}/stage"
DMG_NAME="OpenDive-${VERSION}-macOS-arm64.dmg"
ZIP_NAME="OpenDive-${VERSION}-macOS-arm64.zip"

echo "Building OpenDive v${VERSION}..."
./build-app.sh

rm -rf "${DIST_DIR}"
mkdir -p "${STAGE_DIR}"

cp -R "${APP_SRC}" "${STAGE_DIR}/${APP_NAME}"
ln -s /Applications "${STAGE_DIR}/Applications"

echo "Creating ${DIST_DIR}/${DMG_NAME}..."
hdiutil create \
  -volname "OpenDive ${VERSION}" \
  -srcfolder "${STAGE_DIR}" \
  -ov \
  -format UDZO \
  "${DIST_DIR}/${DMG_NAME}"

echo "Creating ${DIST_DIR}/${ZIP_NAME}..."
ditto -c -k --sequesterRsrc --keepParent "${APP_SRC}" "${DIST_DIR}/${ZIP_NAME}"

echo "Generating ${DIST_DIR}/SHA256SUMS.txt..."
(cd "${DIST_DIR}" && shasum -a 256 "${DMG_NAME}" "${ZIP_NAME}" > SHA256SUMS.txt)

rm -rf "${STAGE_DIR}"
ls -lh "${DIST_DIR}"
cat "${DIST_DIR}/SHA256SUMS.txt"
