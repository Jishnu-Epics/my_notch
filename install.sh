#!/bin/bash
# Builds MyNotch from its .swift files and installs it in ~/Applications.
set -euo pipefail
cd "$(dirname "$0")"

if [ "$(sw_vers -productVersion | cut -d. -f1)" -lt 14 ]; then
  echo "MyNotch needs macOS 14 or later."; exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Apple's free Command Line Tools are needed first."
  echo "Click Install in the window that opens. When it finishes, run this same command again."
  xcode-select --install || true
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
app="$work/MyNotch.app"
mkdir -p "$app/Contents/MacOS"

echo "Building MyNotch (about a minute)..."
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macos14.0" \
  -whole-module-optimization MyNotch.swift Extras.swift ERP.swift -o "$app/Contents/MacOS/MyNotch" 2>"$work/log" || {
  cp "$work/log" build-errors.txt
  grep "error:" build-errors.txt || cat build-errors.txt
  echo "Build failed. Open an issue and attach build-errors.txt (in this folder)."; exit 1; }

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>MyNotch</string>
  <key>CFBundleExecutable</key><string>MyNotch</string>
  <key>CFBundleIdentifier</key><string>local.mynotch.app</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>MyNotch reads YouTube tab titles and addresses to show the video picture, and can start Spotify or Apple Music.</string>
  <key>NSCalendarsFullAccessUsageDescription</key><string>MyNotch shows your next events. They stay on this Mac.</string>
  <key>NSMicrophoneUsageDescription</key><string>MyNotch listens only while you use voice typing.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>MyNotch turns your speech into text on this Mac.</string>
</dict></plist>
PLIST
codesign --force --sign - "$app"

pkill -x MyNotch 2>/dev/null && sleep 1 || true
mkdir -p "$HOME/Applications"
rm -rf "$HOME/Applications/MyNotch.app"
cp -R "$app" "$HOME/Applications/"
rm -f build-errors.txt
# Each build is a new app to macOS, so clear MyNotch's own old typing and screen permissions. It asks again when needed.
tccutil reset Accessibility local.mynotch.app >/dev/null 2>&1 || true
tccutil reset ScreenCapture local.mynotch.app >/dev/null 2>&1 || true
open "$HOME/Applications/MyNotch.app"
# Optional: "bash install.sh --measure" shows how much processor and memory MyNotch uses.
if [ "${1:-}" = "--measure" ]; then
"$HOME/Applications/MyNotch.app/Contents/MacOS/MyNotch" --check || true
sleep 12
pid="$(pgrep -x MyNotch | head -1 || true)"
if [ -n "$pid" ]; then
  echo "Load while closed (processor %, memory), three readings:"
  top -l 4 -s 4 -pid "$pid" -stats cpu,mem | grep -E '^ *[0-9]+\.[0-9]+ ' | tail -3 || true
  # Records which parts of MyNotch are busy, so a high reading can be explained.
  sample "$pid" 5 -file "$PWD/activity.txt" >/dev/null 2>&1 || true
else
  echo "MyNotch closed unexpectedly."
fi
fi
echo "Done. Move the pointer to the notch."
