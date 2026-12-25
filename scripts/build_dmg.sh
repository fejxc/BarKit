#!/bin/bash
# Universal DMG，macOS 14+：Apple Silicon + Intel；仅拷贝项目产物。
# 用法：bash scripts/build_dmg.sh 1.0.0
set -euo pipefail
cd "$(dirname "$0")/.."

RELEASE_VERSION="${1:?用法：bash scripts/build_dmg.sh 1.0.0}"
[[ "$RELEASE_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "版本必须为 x.y.z" >&2; exit 1; }
DIST="build/dist"
STAGE="build/dmg-stage"
APP="build/BarKit.app"
mkdir -p "$DIST"

export BAR_KIT_VERSION="$RELEASE_VERSION"

echo "== 构建 arm64 =="
bash scripts/build_app.sh arm64-apple-macos14.0
cp "$APP/Contents/MacOS/BarKit" build/BarKit-arm64

echo "== 构建 x86_64 =="
bash scripts/build_app.sh x86_64-apple-macos14.0
codesign --remove-signature "$APP"
lipo -create build/BarKit-arm64 "$APP/Contents/MacOS/BarKit" -output build/BarKit-universal
mv build/BarKit-universal "$APP/Contents/MacOS/BarKit"
lipo "$APP/Contents/MacOS/BarKit" -verify_arch arm64 x86_64

if security find-identity -v -p codesigning 2>/dev/null | grep -q "BarKit Local Signing"; then
  SIGN_IDENTITY="BarKit Local Signing"
else
  SIGN_IDENTITY="-"
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP"
codesign --verify --deep --strict "$APP"

rm -rf "$STAGE"
mkdir -p "$STAGE"
ditto "$APP" "$STAGE/BarKit.app"
ln -s /Applications "$STAGE/Applications"
cat > "$STAGE/安装说明.txt" <<'NOTES'
BarKit（macOS 14 或更高版本，支持 Apple Silicon 与 Intel）

BarKit 把 NetSwitch、frpBar、ProxyBridge 合并为单个菜单栏应用：
仅在菜单栏保留一个图标，配置与日志分别位于
~/Library/Application Support/BarKit/modules/ 与 ~/Library/Logs/BarKit/。

1. 将 BarKit.app 拖到 Applications 文件夹。
2. 从应用程序文件夹启动；应用位于菜单栏，可在设置中按需启用/关闭各模块。
3. 首次打开被 macOS 拦截时（本地签名，未获 Apple 公证，属预期），
   确认从官方仓库下载后，任选其一解除：
   a. 「系统设置 → 隐私与安全性」底部点「仍要打开」；
   b. 终端执行：xattr -dr com.apple.quarantine /Applications/BarKit.app
4. 本安装包不包含任何用户配置、钥匙串、密码或私钥。

官方仓库：https://github.com/fejxc/BarKit

------------------------------------------------------------------------------
English quick guide

BarKit (macOS 14+, universal: Apple Silicon & Intel)

1. Drag BarKit.app into the Applications folder.
2. Launch it from Applications; a single menu bar icon hosts all modules.
3. If macOS blocks the first launch (locally signed, not notarized — expected),
   after confirming the download is from the official repo, either:
   a. open "System Settings → Privacy & Security" and click "Open Anyway", or
   b. run in Terminal: xattr -dr com.apple.quarantine /Applications/BarKit.app
4. The installer contains no user config, keychain, password, or private keys.

Official repo: https://github.com/fejxc/BarKit
NOTES

DMG="$DIST/BarKit-${RELEASE_VERSION}-universal.dmg"
hdiutil create -volname "BarKit ${RELEASE_VERSION}" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG"
hdiutil verify "$DMG"

hdiutil attach -readonly -nobrowse -plist "$DMG" > build/dmg-mount.plist
MOUNT_POINT=$(python3 - <<'PYMOUNT'
import plistlib
with open('build/dmg-mount.plist', 'rb') as file:
    entities = plistlib.load(file)['system-entities']
print(next(entity['mount-point'] for entity in entities if 'mount-point' in entity))
PYMOUNT
)
trap 'hdiutil detach "$MOUNT_POINT" >/dev/null' EXIT
codesign --verify --deep --strict "$MOUNT_POINT/BarKit.app"
lipo "$MOUNT_POINT/BarKit.app/Contents/MacOS/BarKit" -verify_arch arm64 x86_64
[[ "$(readlink "$MOUNT_POINT/Applications")" == /Applications ]]
[[ "$RELEASE_VERSION" == "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$MOUNT_POINT/BarKit.app/Contents/Info.plist")" ]]

python3 - "$DMG" <<'PYHASH'
import hashlib
from pathlib import Path
import sys
path = Path(sys.argv[1])
digest = hashlib.sha256()
with path.open('rb') as file:
    for chunk in iter(lambda: file.read(1024 * 1024), b''):
        digest.update(chunk)
Path(str(path) + '.sha256').write_text(f'{digest.hexdigest()}  {path.name}\n')
PYHASH
echo "DMG 验证通过：$DMG"
