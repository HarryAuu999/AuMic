#!/bin/bash
# Runs only as the logged-in user, inside the temporary D1 HAL transaction.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ $EUID != 0 ]] || exit 2
snapshot=$(cat build/d12-path)
app="$snapshot/AuMicD12.app/Contents/MacOS/AuMicD12"
"$app" --preflight
reader=
cleanup_reader() {
    if [[ -n "$reader" ]]; then
        kill -TERM "$reader" 2>/dev/null || true
        wait "$reader" 2>/dev/null || true
    fi
}
trap cleanup_reader EXIT
for mode in tones watch; do
    log=$(mktemp "$snapshot/$mode.XXXXXX")
    build/probe "$mode" > "$log" 2>&1 &
    reader=$!
    for ((i=0;i<150;i++)); do
        if grep -q 'reader ready' "$log"; then break; fi
        if ! kill -0 "$reader" 2>/dev/null; then break; fi
        sleep .1
    done
    if ! grep -q 'reader ready' "$log"; then cat "$log"; exit 3; fi
    if [[ "$mode" == tones ]]; then
        "$app" --replay
    else
        "$app" --watch
    fi
    result=0
    wait "$reader" || result=$?
    reader=
    cat "$log"
    [[ "$result" == 0 ]] || exit "$result"
    sleep 1
done
