#!/bin/bash
# Builds BrightnessBar.app. Pass --install to copy it into /Applications.
set -euo pipefail
cd "$(dirname "$0")"
APP="build/BrightnessBar.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
swiftc -O -swift-version 5 -parse-as-library \
  -target arm64-apple-macos14.0 \
  -framework AppKit -framework SwiftUI -framework IOKit -framework ServiceManagement \
  Sources/*.swift -o "$APP/Contents/MacOS/BrightnessBar"
cp Info.plist "$APP/Contents/Info.plist"
cp Icon/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$APP"
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  pkill -x BrightnessBar 2>/dev/null || true
  rm -rf /Applications/BrightnessBar.app
  cp -R "$APP" /Applications/
  touch /Applications/BrightnessBar.app
  open /Applications/BrightnessBar.app
  echo "Installed to /Applications and launched"
fi
