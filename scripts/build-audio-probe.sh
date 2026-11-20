#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
mkdir -p .local/m2
xcrun clang++ -std=c++17 -Wall -Wextra -Werror Tools/AudioProbe/main.cpp -framework AudioToolbox -framework CoreAudio -framework CoreFoundation -o .local/m2/AuMicAudioProbe
