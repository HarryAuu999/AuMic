#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
out="$PWD/.local/distribution"
mkdir -p "$out"
# Select the development identity from this Mac's keychain. Verify its team below.
identity="${AUMIC_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2; exit}')}"
[[ -n "$identity" ]] || { print -u2 '缺少 Apple Development 签名，请开发者配置后再构建。'; exit 1; }
swift build -c release --scratch-path .local/build --product AuMicReceiver > "$out/build.log" 2>&1 || { tail -40 "$out/build.log"; exit 1; }
stage=$(mktemp -d "$out/build.XXXXXX")
app="$stage/AuMic.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
cp .local/build/release/AuMicReceiver "$app/Contents/MacOS/"
cp Resources/AuMic.icns "$app/Contents/Resources/"
cp scripts/ReceiverInfo.plist "$app/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :AuMicRoot string $PWD" "$app/Contents/Info.plist"
codesign --force --sign "$identity" "$app"
requirement='anchor apple generic and identifier "com.harry.aumic.mac" and certificate leaf[subject.OU] = "B5KFS8YR4Z"'
codesign --verify --strict -R="$requirement" "$app"
# A staging build is never registered with LaunchServices or used to request permissions.
print -r -- "$app" > "$out/latest"
