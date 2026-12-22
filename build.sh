#!/bin/sh
set -eu

usage() {
    echo '用法：./build.sh [--universal] [--force] <输出.app路径>' >&2
    exit 2
}

force=false
universal=false
bundle=
for arg in "$@"; do
    case "$arg" in
        --force) force=true ;;
        --universal) universal=true ;;
        -*) usage ;;
        *) [ -z "$bundle" ] && [ -n "$arg" ] || usage
           bundle=${arg%/} ;;
    esac
done
name=${bundle##*/}
case "$name" in ?*.app) ;; *) usage ;; esac
case "$bundle" in /*) ;; *) bundle="$PWD/$bundle" ;; esac
parent=$(dirname "$bundle")
cd "$(dirname "$0")"

check_target() {
    if [ -L "$bundle" ] || { [ -e "$bundle" ] && [ ! -d "$bundle" ]; }; then
        echo "拒绝替换符号链接或非目录目标：$bundle" >&2
        exit 1
    fi
    if [ -d "$bundle" ] && [ "$force" = false ]; then
        echo "目标已存在：$bundle。如需替换，请加 --force。" >&2
        exit 1
    fi
}

# 移入父目录可避免把新包嵌进同名旧包。mv -n 跳过目标也可能返回成功。
move_into_parent() {
    mv -n "$1" "$parent/" && [ ! -e "$1" ]
}

cleanup() {
    status=$?
    trap - EXIT
    trap '' HUP INT TERM
    if [ "$status" -ne 0 ] && [ -d "$backup" ]; then
        if ! move_into_parent "$backup"; then
            echo "无法自动还原，旧包已保留在：$backup" >&2
            exit 1
        fi
    fi
    rm -rf "$stage"
    exit "$status"
}

check_target
min=$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)
# Check before creating the staging directory, which may be inside the checkout.
commit=
if [ -e .git ] && commit=$(git rev-parse --short HEAD 2>/dev/null); then
    changes=$(git status --porcelain --untracked-files=normal)
    if [ -n "$changes" ]; then commit="$commit-dirty"; fi
fi
mkdir -p "$parent"
stage=$(mktemp -d "$parent/.pixelwindow.XXXXXXXX")
staged_bundle="$stage/$name"
backup="$stage/previous/$name"
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

contents="$staged_bundle/Contents"
mkdir -p "$contents/MacOS" "$contents/Resources"
cp Info.plist "$contents/Info.plist"
if [ -n "$commit" ]; then
    plutil -insert NanoKVMGitCommit -string "$commit" "$contents/Info.plist"
fi

iconset="$stage/AppIcon.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina=$((size * 2))
    sips -z "$retina" "$retina" Assets/AppIcon.png --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$contents/Resources/AppIcon.icns"

compile() {
    arch=$1
    xcrun swiftc -O -swift-version 5 -warnings-as-errors -target "${arch}-apple-macosx${min}" \
        Sources/Core/*.swift Sources/Mac/*.swift Sources/App/main.swift -o "$2"
}

compile_cli() {
    arch=$1
    xcrun swiftc -O -swift-version 5 -warnings-as-errors -target "${arch}-apple-macosx${min}" \
        Sources/Core/InputState.swift Sources/Core/SerialCodec.swift Sources/Core/TextTyper.swift \
        Sources/Core/AutomationProtocol.swift Sources/CLI/main.swift -o "$2"
}

executable="$contents/MacOS/NanoKVMPixelWindow"
cli_executable="$contents/MacOS/nanokvm-ctl"
if [ "$universal" = true ]; then
    compile arm64 "$stage/arm64"
    compile x86_64 "$stage/x86_64"
    xcrun lipo -create "$stage/arm64" "$stage/x86_64" -output "$executable"
    xcrun lipo "$executable" -verify_arch arm64 x86_64
    compile_cli arm64 "$stage/cli-arm64"
    compile_cli x86_64 "$stage/cli-x86_64"
    xcrun lipo -create "$stage/cli-arm64" "$stage/cli-x86_64" -output "$cli_executable"
    xcrun lipo "$cli_executable" -verify_arch arm64 x86_64
else
    compile "$(uname -m)" "$executable"
    compile_cli "$(uname -m)" "$cli_executable"
fi
codesign --force --sign - "$cli_executable"
codesign --force --sign - "$staged_bundle"
codesign --verify --strict --all-architectures --verbose=2 "$staged_bundle"

check_target
if [ "$force" = true ] && [ -d "$bundle" ]; then
    mkdir "$stage/previous"
    mv "$bundle" "$backup"
fi
if ! move_into_parent "$staged_bundle"; then
    echo "无法将新包移至：$bundle" >&2
    exit 1
fi
echo "构建完成：$bundle"
