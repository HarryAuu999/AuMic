#!/bin/zsh
set -euo pipefail
cd "${0:A:h}"
python3 scripts/prepare.py
scripts/build-mac.sh
# LaunchServices reuses the existing app instance; root is embedded locally in its Info.plist.
open -a "$PWD/.local/AuMic Receiver.app"
open AuMic.xcodeproj
print 'Mac接收窗口已准备；Xcode用于安装Watch App。请保留接收窗口。'
