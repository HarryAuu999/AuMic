#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
src=$(<.local/distribution/latest)
dest="$HOME/Applications/AuMic.app"
requirement='anchor apple generic and identifier "com.harry.aumic.mac" and certificate leaf[subject.OU] = "B5KFS8YR4Z"'
codesign --verify --strict -R="$requirement" "$src"
[[ -d "$src" && "${src:h:h}" == "$PWD/.local/distribution" && "${src:t}" == AuMic.app ]] || exit 1
mkdir -p "$HOME/Applications"
legacy_data="$PWD/.local"
if [[ -e "$dest" ]]; then
    codesign --verify --strict -R="$requirement" "$dest"
    if pgrep -f "^$dest/Contents/MacOS/" >/dev/null; then
        print -u2 '请先退出正在运行的 AuMic，再更新。'; exit 1
    fi
    legacy_root=$(/usr/libexec/PlistBuddy -c "Print :AuMicRoot" "$dest/Contents/Info.plist" 2>/dev/null || true)
    if [[ -n "$legacy_root" && -f "$legacy_root/.local/config.json" ]]; then
        legacy_data="$legacy_root/.local"
    fi
fi
stage=$(mktemp -d "$HOME/Applications/.aumic-update.XXXXXX")
trap '/bin/rm -rf -- "$stage"' EXIT
ditto "$src" "$stage/AuMic.app"
codesign --verify --strict -R="$requirement" "$stage/AuMic.app"
python3 scripts/migrate-mac-data.py "$legacy_data" "$HOME/Library/Application Support/AuMic"
# Only locally provisioned development pairs have remote Return enabled.
if [[ -f .local/return.key ]]; then
    install -m 600 .local/return.key "$HOME/Library/Application Support/AuMic/return.key"
fi
# Swap an existing bundle atomically on the same filesystem. The previous installed bundle is removed only after a successful exchange.
python3 - "$stage/AuMic.app" "$dest" <<'PY'
import ctypes, os, sys, shutil
new, dest = map(os.fsencode, sys.argv[1:])
if os.path.exists(dest):
    lib = ctypes.CDLL(None, use_errno=True)
    if lib.renamex_np(new, dest, 2): # RENAME_SWAP on Darwin
        raise OSError(ctypes.get_errno(), 'Cannot exchange application bundles')
    shutil.rmtree(new)
    os.rmdir(os.path.dirname(new))
else:
    os.rename(new, dest)
    os.rmdir(os.path.dirname(new))
PY
codesign --verify --strict -R="$requirement" "$dest"
# The installed build is verified; remove this build’s transient bundle.
/bin/rm -r "$src"
rmdir "${src:h}"
if [[ "$(<.local/distribution/latest)" == "$src" ]]; then unlink .local/distribution/latest; fi
print -r -- "$dest"
