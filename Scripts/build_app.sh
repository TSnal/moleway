#!/bin/bash
# Moleway .app 打包脚本：release 构建 -> 组装 Moleway.app -> 生成 icns -> 签名（可选）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="Moleway"
BUNDLE_ID="io.github.tsnal.moleway"
VERSION="${VERSION:-0.2.3}"
BUILD_NUMBER="${BUILD_NUMBER:-5}"
MIN_MACOS="13.0"
BUILD_ARCH="${BUILD_ARCH:-native}"
LSUI_ELEMENT_RAW="${LSUI_ELEMENT:-false}"

case "$(echo "$LSUI_ELEMENT_RAW" | tr '[:upper:]' '[:lower:]')" in
  true|yes|1)
    LSUI_ELEMENT_XML="<true/>"
    ;;
  false|no|0)
    LSUI_ELEMENT_XML="<false/>"
    ;;
  *)
    echo "无效的 LSUI_ELEMENT 值: $LSUI_ELEMENT_RAW（应为 true/false）" >&2
    exit 64
    ;;
esac

BUILD_DIR="$ROOT/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
CONTENTS="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS/MacOS"
RESOURCES_DIR="$CONTENTS/Resources"
ICON_SOURCE="$ROOT/Design/AppIcon-1024.png"

echo "==> 构建架构: $BUILD_ARCH"
case "$BUILD_ARCH" in
  native)
    echo "==> swift build -c release"
    swift build -c release
    BIN_DIR="$(swift build -c release --show-bin-path)"
    ;;
  universal)
    echo "==> swift build -c release --arch arm64 --arch x86_64"
    swift build -c release --arch arm64 --arch x86_64
    BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)"
    ;;
  *)
    echo "无效的 BUILD_ARCH 值: $BUILD_ARCH（应为 native 或 universal）" >&2
    exit 64
    ;;
esac
BINARY="$BIN_DIR/$APP_NAME"
ASKPASS_BINARY="$BIN_DIR/moleway-askpass"
RESOURCE_BUNDLE="$BIN_DIR/Moleway_Moleway.bundle"

if [ ! -x "$BINARY" ]; then
  echo "找不到可执行文件: $BINARY" >&2
  exit 1
fi
if [ ! -x "$ASKPASS_BINARY" ]; then
  echo "找不到 askpass 辅助可执行文件: $ASKPASS_BINARY" >&2
  exit 1
fi
if [ ! -d "$RESOURCE_BUNDLE" ]; then
  echo "找不到资源包: $RESOURCE_BUNDLE" >&2
  exit 1
fi

echo "==> 组装 $APP_BUNDLE"
rm -rf "$APP_BUNDLE"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BINARY" "$MACOS_DIR/$APP_NAME"
chmod 755 "$MACOS_DIR/$APP_NAME"
cp "$ASKPASS_BINARY" "$MACOS_DIR/moleway-askpass"
chmod 755 "$MACOS_DIR/moleway-askpass"
cp -R "$RESOURCE_BUNDLE" "$RESOURCES_DIR/Moleway_Moleway.bundle"

echo "==> 生成 AppIcon.icns"
ICONSET="$BUILD_DIR/AppIcon.iconset"
rm -rf "$ICONSET"
mkdir -p "$ICONSET"
make_icon() {
  local size="$1"
  local name="$2"
  sips -z "$size" "$size" "$ICON_SOURCE" --out "$ICONSET/$name" >/dev/null
}
make_icon 16 "icon_16x16.png"
make_icon 32 "icon_16x16@2x.png"
make_icon 32 "icon_32x32.png"
make_icon 64 "icon_32x32@2x.png"
make_icon 128 "icon_128x128.png"
make_icon 256 "icon_128x128@2x.png"
make_icon 256 "icon_256x256.png"
make_icon 512 "icon_256x256@2x.png"
make_icon 512 "icon_512x512.png"
make_icon 1024 "icon_512x512@2x.png"
iconutil -c icns "$ICONSET" -o "$RESOURCES_DIR/AppIcon.icns"
rm -rf "$ICONSET"

echo "==> 生成 Info.plist"
cat > "$CONTENTS/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh-Hans</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_NUMBER</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.developer-tools</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>LSUIElement</key>
    $LSUI_ELEMENT_XML
    <key>NSAppleEventsUsageDescription</key>
    <string>Moleway uses Terminal to run the open action command for a tunnel.</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSHumanReadableCopyright</key>
    <string>MIT License</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
</dict>
</plist>
EOF

echo "==> 签名"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "使用开发者身份签名: $SIGN_IDENTITY"
  codesign --force --options runtime --sign "$SIGN_IDENTITY" "$MACOS_DIR/moleway-askpass"
  codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "未设置 SIGN_IDENTITY，使用 ad-hoc 签名"
  codesign --force --sign - "$MACOS_DIR/moleway-askpass"
  codesign --force --deep --sign - "$APP_BUNDLE"
fi
codesign --verify --deep --strict "$APP_BUNDLE"
if [ ! -x "$MACOS_DIR/moleway-askpass" ]; then
  echo "打包后缺少 askpass 辅助可执行文件: $MACOS_DIR/moleway-askpass" >&2
  exit 1
fi
echo "==> 完成: $APP_BUNDLE"
