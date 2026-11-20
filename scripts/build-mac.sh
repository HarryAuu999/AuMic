#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
build_log="${AUMIC_BUILD_LOG:-.local/mac-build.log}"
sign_log="${AUMIC_SIGN_LOG:-.local/mac-sign.log}"
swift build --scratch-path .local/build --product AuMicReceiver > "$build_log" 2>&1 || { tail -50 "$build_log"; exit 1; }
app_path="$PWD/.local/AuMic Receiver.app"
mkdir -p "$app_path/Contents/MacOS" "$app_path/Contents/Resources"
cp .local/build/debug/AuMicReceiver "$app_path/Contents/MacOS/AuMicReceiver"
cp Resources/AuMic.icns "$app_path/Contents/Resources/AuMic.icns"
cp scripts/ReceiverInfo.plist "$app_path/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AuMicRoot string $PWD" "$app_path/Contents/Info.plist"
# Stable local app identity for macOS network permission; no developer account needed.
codesign --force --sign - "$app_path" > "$sign_log" 2>&1
