#!/bin/zsh
set -eu
app="$HOME/Applications/AuMic.app"
[[ -d "$app" ]] || { print -u2 'AuMic 尚未安装，请先完成安装。'; exit 1; }
exec /usr/bin/open "$app"
