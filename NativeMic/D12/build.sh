#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
snapshot=$(mktemp -d "$PWD/build/d12.XXXXXX")
cp ../Package.swift "$snapshot/"
cp -R ../Sources "$snapshot/"
cp -R ../Tests "$snapshot/"
src="$snapshot/Sources/AuMicReceiver"
# Keep the production receiver's types and replace only the executable entry point.
grep -q '^@main enum Launcher' "$src/App.swift"
sed -i '' '/^@main enum Launcher/,$d' "$src/App.swift"
cp D12/*.swift "$src/"
(cd "$snapshot" && shasum -a 256 Package.swift Sources/*/*.swift > sources.sha256)
swift build --package-path "$snapshot" --product AuMicReceiver -j 4
app="$snapshot/AuMicD12.app"
mkdir -p "$app/Contents/MacOS"
cp "$snapshot/.build/debug/AuMicReceiver" "$app/Contents/MacOS/AuMicD12"
cp D12/Info.plist "$app/Contents/"
codesign -s - --force "$app"
codesign --verify --strict "$app"
printf '%s\n' "$snapshot" > build/d12-path
"$app/Contents/MacOS/AuMicD12" --offline
