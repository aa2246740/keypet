#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="$ROOT_DIR/build/KeyPet.app"
CONTENTS="$APP_DIR/Contents"
BIN_DIR="$CONTENTS/MacOS"
RES_DIR="$CONTENTS/Resources"

VERSION="${KEYPET_VERSION:-1.0.0}"
BUILD_NUMBER="${KEYPET_BUILD_NUMBER:-1}"
BUNDLE_ID="com.aa2246740.keypet"
SIGN_ID="${KEYPET_SIGN_IDENTITY:--}"
ARCH="${KEYPET_ARCH:-$(uname -m)}"

rm -rf "$APP_DIR"
mkdir -p "$BIN_DIR" "$RES_DIR/characters" "$RES_DIR/props"

# 编译纯原生 Swift + Metal + SwiftUI 单进程可执行文件（零第三方依赖）
swiftc -O -whole-module-optimization \
  -target "${ARCH}-apple-macosx14.0" \
  -sdk "$(xcrun --show-sdk-path)" \
  -framework AppKit \
  -framework Metal \
  -framework QuartzCore \
  -framework CoreGraphics \
  -framework CoreText \
  -framework ApplicationServices \
  -framework Carbon \
  -framework SwiftUI \
  -framework CryptoKit \
  -framework ImageIO \
  -framework UniformTypeIdentifiers \
  "$ROOT_DIR"/Sources/*.swift \
  -o "$BIN_DIR/KeyPet"

strip -x "$BIN_DIR/KeyPet"

# 拷贝内置角色包（CC BY-NC-SA 4.0 非商用）与起步饰品包
cp -R "$ROOT_DIR/assets/characters/"*.keypet "$RES_DIR/characters/"
cp -R "$ROOT_DIR/assets/props/"* "$RES_DIR/props/"
cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/LICENSE-ASSETS.md" "$ROOT_DIR/THIRD_PARTY_NOTICES.md" "$ROOT_DIR/NOTICE" "$RES_DIR/"

cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleDisplayName</key>
  <string>KeyPet</string>
  <key>CFBundleExecutable</key>
  <string>KeyPet</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>KeyPet</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>CADisableMinimumFrameDurationOnPhone</key>
  <true/>
  <key>NSInputMonitoringUsageDescription</key>
  <string>KeyPet 仅读取虚拟键码驱动桌面伙伴敲键与互动，绝不记录或上传任何输入正文。</string>
  <key>NSAccessibilityUsageDescription</key>
  <string>KeyPet 仅检测当前焦点是否为密码输入框以自动转身闭眼保护隐私。</string>
</dict>
</plist>
EOF

if [ "$SIGN_ID" = "-" ]; then
  codesign --force --deep --sign - "$APP_DIR"
else
  # 使用 Apple Development / Developer ID 签名以在重建后自动保留 macOS TCC 授权
  codesign --force --deep --options runtime --timestamp --sign "$SIGN_ID" "$APP_DIR"
fi

# 可选 Apple 公证（仅当显式传入 KEYPET_NOTARY_PROFILE 环境变量时触发）
if [ -n "${KEYPET_NOTARY_PROFILE:-}" ]; then
  ZIP_TMP="$ROOT_DIR/build/KeyPet-${VERSION}.zip"
  ditto -c -k --keepParent "$APP_DIR" "$ZIP_TMP"
  xcrun notarytool submit "$ZIP_TMP" --keychain-profile "$KEYPET_NOTARY_PROFILE" --wait
  xcrun stapler staple "$APP_DIR"
  rm -f "$ZIP_TMP"
fi

BIN_KB=$(du -k "$BIN_DIR/KeyPet" | awk '{print $1}')
APP_KB=$(du -sk "$APP_DIR" | awk '{print $1}')
echo "Built $APP_DIR (version=${VERSION}, bundleId=${BUNDLE_ID}, binary=${BIN_KB}KB, bundle=${APP_KB}KB, sign=${SIGN_ID})"
