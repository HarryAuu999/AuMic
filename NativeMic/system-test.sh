#!/bin/bash
# Request macOS authorization in a system dialog. No password enters the terminal.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID != 0 ]] || exit 2
shasum -a 256 -c candidate.sha256
make all test
limit=45
keep=0
prompt="GoldMic 临时安装、音频验收及移出。必要时重启系统音频。"
if [[ "${1:-}" == --keep ]]; then
  keep=1
  prompt="安装 GoldMic 用于日常试用。必要时重启音频服务，测试失败移出。"
  if pgrep -x AuMicReceiver >/dev/null; then echo "Daily receiver active"; exit 6; fi
fi
client=(build/probe test)
if [[ "${1:-}" == --d12 ]]; then
  limit=390
  client=(/bin/bash D12/window.sh)
  if pgrep -x AuMicReceiver >/dev/null; then echo "Daily receiver active"; exit 6; fi
  "$(cat build/d12-path)/AuMicD12.app/Contents/MacOS/AuMicD12" --preflight
fi
build/probe idle && exit 6 || [[ $? == 4 ]]
syncdir=$(mktemp -d "$PWD/build/window.XXXXXX")
baseline=$(build/probe defaults)
# Pass a snapshot of the reviewed commands to the privileged shell. Run every
# Core Audio client as the invoking user. No compilation or sourcing as root.
{
  echo 'set -euo pipefail'
  echo 'export PATH=/usr/bin:/bin:/usr/sbin:/sbin'
  printf 'cd %q\n' "$PWD"
  printf 'probe() { /usr/bin/sudo -u "#%d" "$PWD/build/probe" "$@"; }\n' "$UID"
  echo 'stage() ('
  sed '1,3d; s/elevate=(sudo)/elevate=(command)/' stage.sh
  echo ')'
  printf 'syncdir=%q\n' "$syncdir"
  printf 'keep=%d\n' "$keep"
  printf 'limit=%d\n' "$limit"
  echo 'set -- --allow-restart'
  sed '1,/^make all test$/d; s|build/probe|probe|g; s/bash stage.sh/stage/g; s/^sudo -v$//; s|sudo /usr/bin/killall|/usr/bin/killall|; /^probe test$/d' accept.sh
  cat <<'ROOT'
for ((i=0;i<limit;i++)); do
  if [[ -f "$syncdir/done" ]]; then
    if [[ $keep == 1 && -f "$syncdir/passed" ]] && same_defaults && probe; then
      trap - EXIT INT TERM
      echo "GoldMic retained, default UIDs unchanged"
    elif [[ $keep == 1 ]]; then
      exit 7
    fi
    exit 0
  fi
  sleep 1
done
exit 10
ROOT
} > build/transaction.sh
bash -n build/transaction.sh
/usr/bin/osascript -e 'on run argv' \
  -e 'do shell script "/bin/bash -c " & quoted form of (item 1 of argv) with administrator privileges with prompt (item 2 of argv)' \
  -e 'end run' "$(cat build/transaction.sh)" "$prompt" &
admin=$!
result=4
while kill -0 "$admin" 2>/dev/null; do
  if [[ -d /Library/Audio/Plug-Ins/HAL/GoldMic.driver ]] && build/probe >/dev/null 2>&1; then
    sleep 2
    result=0
    if [[ "$(build/probe defaults)" == "$baseline" ]]; then
      "${client[@]}" || result=$?
    else
      result=9
    fi
    if [[ "$result" == 0 ]]; then touch "$syncdir/passed"; fi
    touch "$syncdir/done"
    break
  fi
  sleep 1
done
wait "$admin"
[[ "$(build/probe defaults)" == "$baseline" ]] || exit 9
exit "$result"
