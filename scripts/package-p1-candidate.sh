#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p .local/p1
swift build --scratch-path .local/build --product AuMicReceiver > .local/p1/candidate-build.log 2>&1
app_path="$PWD/.local/p1/AuMic P1 Candidate.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp .local/build/debug/AuMicReceiver "$app_path/Contents/MacOS/AuMicReceiver"
cp Resources/AuMic.icns "$app_path/Contents/Resources/AuMic.icns"
cp scripts/ReceiverInfo.plist "$app_path/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AuMicRoot string $PWD" "$app_path/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleShortVersionString 0.3.0' "$app_path/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName AuMic P1 Candidate' "$app_path/Contents/Info.plist"
codesign --force --sign - "$app_path" > .local/p1/candidate-sign.log 2>&1
codesign --verify --deep --strict "$app_path" >> .local/p1/candidate-sign.log 2>&1
# Packaging deliberately never launches the application or emits a shortcut.
