#!/bin/bash
# Run as the logged-in user, never as root. Only stage and restart need sudo.
set -euo pipefail
cd "$(dirname "$0")"
[[ $EUID != 0 ]] || exit 2
make all test
baseline=$(build/probe defaults)
absent() {
    local status=0
    build/probe "$@" || status=$?
    [[ $status == 4 ]]
}
same_defaults() { [[ "$(build/probe defaults)" == "$baseline" ]]; }
absent idle || exit 6
sudo -v
absent idle || exit 6
restart() {
    [[ "${1:-}" == --allow-restart ]] || return 1
    local status=0
    build/probe idle || status=$?
    [[ $status == 0 || $status == 4 ]] || return 1
    sudo /usr/bin/killall -TERM coreaudiod
    sleep 4
}
cleanup() {
    local status=$?
    trap - EXIT INT TERM
    bash stage.sh rollback || exit 8
    sleep 3
    if ! absent; then restart "$@" && absent || exit 8; fi
    same_defaults || exit 9
    echo "Candidate absent, default UIDs unchanged"
    exit "$status"
}
bash stage.sh install
trap 'cleanup "$@"' EXIT
trap 'exit 130' INT TERM
sleep 3
if ! build/probe; then restart "$@" && build/probe || exit 4; fi
same_defaults || exit 9
build/probe test
