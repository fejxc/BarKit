#!/bin/bash
# 构建 BarKit.app：swift build -c release → 组装 bundle → 本地稳定证书签名（缺失则 ad-hoc）。
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/BarKit.app"
if [ -n "${BAR_KIT_VERSION:-}" ]; then
  VERSION="$BAR_KIT_VERSION"
elif TAG="$(git describe --tags --abbrev=0 2>/dev/null)" && [[ "$TAG" =~ ^v([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
  VERSION="${BASH_REMATCH[1]}"
else
  VERSION="1.0.0"
fi
BUILD_NUMBER="${BAR_KIT_BUILD_NUMBER:-1}"
TARGET="${1:-$(uname -m)-apple-macos14.0}"

echo "== swift build -c release (${TARGET}) =="
swift build -c release --triple "$TARGET" --disable-sandbox

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

EXECUTABLE="$(swift build -c release --triple "$TARGET" --show-bin-path --disable-sandbox)/BarKit"
if [ ! -f "$EXECUTABLE" ]; then
  echo "找不到可执行文件：$EXECUTABLE" >&2
  exit 1
fi
cp "$EXECUTABLE" "$APP/Contents/MacOS/BarKit"
chmod +x "$APP/Contents/MacOS/BarKit"

if [ ! -f "Resources/AppIcon.icns" ] && [ -f "scripts/generate_icon.swift" ]; then
  echo "== 生成应用图标 Resources/AppIcon.icns =="
  swift scripts/generate_icon.swift
fi
if [ -f "Resources/AppIcon.icns" ]; then
  cp "Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>BarKit</string>
	<key>CFBundleIdentifier</key><string>dev.sunyun.barkit</string>
	<key>CFBundleName</key><string>BarKit</string>
	<key>CFBundleDisplayName</key><string>BarKit</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>${VERSION}</string>
	<key>CFBundleVersion</key><string>${BUILD_NUMBER}</string>
	<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>LSUIElement</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

if security find-identity -v -p codesigning 2>/dev/null | grep -q "BarKit Local Signing"; then
  echo "== 使用本地签名证书：BarKit Local Signing =="
  codesign --force --deep --sign "BarKit Local Signing" "$APP"
else
  echo "== 未找到 BarKit Local Signing，回退 ad-hoc 签名 =="
  codesign --force --deep --sign - "$APP"
fi

codesign --verify --deep --strict "$APP"
echo "构建完成：$APP"
