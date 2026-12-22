#!/bin/sh
set -eu
cd "$(dirname "$0")"

if [ "$#" -gt 1 ] || { [ "$#" -eq 1 ] && [ "$1" != --with-build ]; }; then
    echo '用法：./test.sh [--with-build]' >&2
    exit 2
fi

echo '检查 Info.plist 和脚本语法…'
plutil -lint Info.plist
# sh -n 只解析第一个脚本，其余参数会传给它。
sh -n build.sh
sh -n test.sh

echo '检查应用源码类型…'
min=$(plutil -extract LSMinimumSystemVersion raw -o - Info.plist)
target="$(uname -m)-apple-macosx${min}"
xcrun swiftc -typecheck -swift-version 5 -warnings-as-errors -target "$target" \
    Sources/Core/*.swift Sources/Mac/*.swift Sources/App/main.swift
xcrun swiftc -typecheck -swift-version 5 -warnings-as-errors -target "$target" \
    Sources/Core/InputState.swift Sources/Core/SerialCodec.swift Sources/Core/TextTyper.swift \
    Sources/Core/AutomationProtocol.swift Sources/CLI/main.swift

tmp=$(mktemp -d "${TMPDIR:-/tmp}/pixelwindow-tests.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
mkdir -p "$tmp/run-tmp"

run_suite() {
    suite=$1
    shift
    xcrun swiftc -parse-as-library -DPIXELWINDOW_TEST_RUNNER -Onone -g -swift-version 5 -warnings-as-errors -target "$target" \
        Sources/Core/*.swift Sources/Mac/*.swift "$@" -o "$tmp/$suite"
    # macOS Foundation can ignore TMPDIR. A nested Darwin suffix makes it
    # use TMPDIR here. The unit suite verifies the real path before any fixtures.
    DIRHELPER_USER_DIR_SUFFIX="${tmp##*/}/run-tmp" TMPDIR="$tmp/run-tmp" "$tmp/$suite"
}

echo '编译并运行单元测试…'
run_suite unit Tests/Unit/*.swift
echo '编译并运行集成测试…'
run_suite integration Tests/Integration/*.swift

if [ "${1:-}" = --with-build ]; then
    echo '在临时目录构建并验证应用签名…'
    ./build.sh "$tmp/NanoKVM 原生窗口.app"
fi
echo '全部检查通过。'
