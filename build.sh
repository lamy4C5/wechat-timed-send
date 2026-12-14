#!/bin/bash
set -eu
cd "$(dirname "$0")"
build_dir="$(mktemp -d "${TMPDIR:-/tmp}/wechat-timed-send.XXXXXX")"
trap 'rm -rf "$build_dir"' EXIT
app="$build_dir/微信定时发送.app"
mkdir -p "$app/Contents/MacOS" build
cp Resources/Info.plist "$app/Contents/Info.plist"
swiftc ${SWIFTFLAGS:-} -module-cache-path "$build_dir/module-cache" -O -target arm64-apple-macosx14.0 \
    Sources/Timing.swift Sources/Clock.swift Sources/WeChat.swift Sources/main.swift \
    -o "$app/Contents/MacOS/BookingHelper"
codesign --force --sign - "$app"
codesign --verify --deep --strict "$app"
ditto --norsrc "$app" "build/微信定时发送.app"
