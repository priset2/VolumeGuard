#!/bin/bash
# 构建 VolumeGuard.app（原生 Swift + AppKit，无第三方依赖）
set -euo pipefail
cd "$(dirname "$0")/.."

APP_NAME="VolumeGuard"
BUNDLE_ID="com.hainabaichuan.volumeguard"
VERSION="1.2.0"
APP="build/${APP_NAME}.app"
ZIP="build/${APP_NAME}-${VERSION}.zip"

echo "==> swift build -c release"
swift build -c release

echo "==> 组装 ${APP}"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp -f ".build/release/${APP_NAME}" "$APP/Contents/MacOS/${APP_NAME}"
cp -f "Info.plist" "$APP/Contents/Info.plist"
cp -f "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod 755 "$APP/Contents/MacOS/${APP_NAME}"

echo "==> ad-hoc 签名"
codesign --force --deep --sign - --identifier "$BUNDLE_ID" "$APP"
codesign --verify --deep --strict "$APP"

echo "==> 打包 zip"
if [ -f "$ZIP" ]; then rm -f "$ZIP"; fi
ditto -c -k --keepParent "$APP" "$ZIP"

echo "完成：$(pwd)/${APP}"
echo "压缩包：$(pwd)/${ZIP}"
du -sh "$APP" "$ZIP"