#!/bin/zsh
# Compatibility entry point: all Mac builds now use the same identity.
set -eu
exec "${0:A:h}/build-mac.sh"
