#!/bin/zsh
set -euo pipefail
cd "${0:A:h:h}"
out="$PWD/.local/distribution"
mkdir -p "$out"
(( $# <= 1 )) || { print -u2 "用法：$0 [--universal | --developer-id]"; exit 2; }
mode="${1:---development}"
case "$mode" in
    --development|--universal)
        identity="${AUMIC_SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/"Apple Development:/{print $2; exit}')}"
        [[ -n "$identity" ]] || { print -u2 '缺少 Apple Development 签名。'; exit 1; }
        ;;
    --developer-id)
        identity="${AUMIC_DEVELOPER_ID:-}"
        [[ -n "$identity" ]] || { print -u2 '请设置 AUMIC_DEVELOPER_ID，使用 Developer ID Application 证书。'; exit 1; }
        ;;
    *)
        print -u2 "用法：$0 [--universal | --developer-id]"
        exit 2
        ;;
esac

build_receiver() {
    local scratch="$1"
    shift
    local -a build_options
    build_options=(-c release -debug-info-format none --scratch-path "$scratch" "$@")
    mkdir -p "$scratch"
    swift build "${build_options[@]}" --product AuMicReceiver > "$scratch/build.log" 2>&1 || {
        tail -40 "$scratch/build.log" >&2
        return 1
    }
    swift build "${build_options[@]}" --show-bin-path
}

if [[ "$mode" == --development ]]; then
    native_dir=$(build_receiver "$PWD/.local/build")
else
    sdk=$(xcrun --sdk macosx --show-sdk-path)
    arm_dir=$(build_receiver "$PWD/.local/build-distribution-arm64" --triple arm64-apple-macosx15.0 --sdk "$sdk")
    intel_dir=$(build_receiver "$PWD/.local/build-distribution-x86_64" --triple x86_64-apple-macosx15.0 --sdk "$sdk")
fi
stage=$(mktemp -d "$out/build.XXXXXX")
trap '[[ -z "$stage" ]] || /bin/rm -rf -- "$stage"' EXIT
app="$stage/AuMic.app"
mkdir -p "$app/Contents/"{MacOS,Resources}
receiver="$app/Contents/MacOS/AuMicReceiver"
if [[ "$mode" == --development ]]; then
    cp "$native_dir/AuMicReceiver" "$receiver"
else
    xcrun lipo -create "$arm_dir/AuMicReceiver" "$intel_dir/AuMicReceiver" -output "$receiver"
    architectures=$(xcrun lipo -archs "$receiver")
    [[ " $architectures " == *" arm64 "* && " $architectures " == *" x86_64 "* ]] || {
        print -u2 "Universal 产物缺少目标架构：$architectures"
        exit 1
    }
fi
cp Resources/AuMic.icns "$app/Contents/Resources/"
cp scripts/ReceiverInfo.plist "$app/Contents/Info.plist"
requirement='anchor apple generic and identifier "com.harry.aumic.mac" and certificate leaf[subject.OU] = "B5KFS8YR4Z"'
if [[ "$mode" == --developer-id ]]; then
    # Packaging stops locally. Notarization and publishing are separate operations.
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
    codesign --verify --strict -R="$requirement and certificate leaf[field.1.2.840.113635.100.6.1.13] exists" "$app"
    ditto -c -k --keepParent "$app" "$stage/AuMic.zip"
    print -r -- "$stage/AuMic.zip"
else
    codesign --force --sign "$identity" "$app"
    codesign --verify --strict -R="$requirement" "$app"
    # A staging build is never registered with LaunchServices or used to request permissions.
    print -r -- "$app" > "$out/latest"
fi
stage=""
