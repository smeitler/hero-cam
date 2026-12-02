#!/bin/bash
# Builds Hero Cam and installs it to /Applications.  ./build.sh [--no-install]
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Hero Cam.app"
rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macos14.0 \
  Sources/*.swift -o "$APP/Contents/MacOS/StudioRecorder"

cp Info.plist "$APP/Contents/Info.plist"
cp Sources/lights.py "$APP/Contents/Resources/lights.py"

# Sign with the Apple Development certificate so camera / mic / screen permissions
# survive rebuilds. Falls back to an ad-hoc signature if the certificate is missing.
IDENTITY=$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')
codesign --force --sign "${IDENTITY:--}" "$APP"

if [[ "${1:-}" != "--no-install" ]]; then
  pkill -x StudioRecorder 2>/dev/null || true
  rm -rf "/Applications/Hero Cam.app"
  rm -rf "/Applications/Studio Recorder.app"   # the old name
  cp -R "$APP" "/Applications/Hero Cam.app"
  echo "Installed to /Applications/Hero Cam.app"
fi
