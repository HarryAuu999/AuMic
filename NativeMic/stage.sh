#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
src=build/GoldMic.driver
name=GoldMic.driver
case "${1:-}" in
  rehearsal)
    base=$(mktemp -d "$PWD/build/rehearsal.XXXXXX")
    mkdir "$base/HAL"
    elevate=(command)
    ;;
  install|rollback)
    base=/Library/Audio/Plug-Ins
    elevate=(sudo)
    ;;
  *) echo 'usage: stage.sh rehearsal|install|rollback'; exit 2;;
esac
target="$base/HAL/$name"
test -d "$base/HAL" && test ! -L "$base/HAL" || exit 3
run() { "${elevate[@]}" "$@"; }
verify() {
  test ! -L "$1" && test ! -L "$1/Contents" || exit 3
  test "$(plutil -extract CFBundleIdentifier raw "$1/Contents/Info.plist")" = com.aumic.lab.hal || exit 3
  /usr/bin/codesign --verify --strict "$1"
}
install_candidate() {
  if [[ -e "$target" || -L "$target" ]]; then echo 'refuse overwrite'; exit 3; fi
  verify "$src"
  temp=$(run /usr/bin/mktemp -d "$base/.aumic.XXXXXX")
  echo "Staging in $temp"
  run /bin/mkdir -p "$temp/$name/Contents/MacOS"
  run /usr/bin/install -m 644 "$src/Contents/Info.plist" "$temp/$name/Contents/"
  run /usr/bin/install -m 755 "$src/Contents/MacOS/GoldMic" "$temp/$name/Contents/MacOS/"
  if [[ -d "$src/Contents/_CodeSignature" ]]; then
    run /bin/mkdir "$temp/$name/Contents/_CodeSignature"
    run /usr/bin/install -m 644 "$src/Contents/_CodeSignature/CodeResources" "$temp/$name/Contents/_CodeSignature/"
  fi
  run /usr/bin/codesign --verify --strict "$temp/$name"
  run /bin/mv -n "$temp/$name" "$target"
  run /bin/rmdir "$temp" || exit 3
  if ! /usr/bin/codesign --verify --strict "$target" ||
     ! cmp "$src/Contents/MacOS/GoldMic" "$target/Contents/MacOS/GoldMic"; then
    rollback
    exit 3
  fi
}
rollback() {
  test ! -L "$target" && test -d "$target" || exit 3
  test "$(plutil -extract CFBundleIdentifier raw "$target/Contents/Info.plist")" = com.aumic.lab.hal || exit 3
  backup=$(run /usr/bin/mktemp -d "$base/.aumic-disabled.XXXXXX")
  run /bin/mv "$target" "$backup/$name"
  echo "Removed from HAL, retained at $backup/$name"
}
case "$1" in
  rehearsal) install_candidate; build/isolate "$target"; rollback; test ! -e "$target";;
  install) install_candidate;;
  rollback) rollback;;
esac
