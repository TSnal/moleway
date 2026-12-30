#!/bin/bash
# Moleway DMG 打包脚本：hdiutil 生成含 Applications 快捷方式的 DMG，可选签名与公证。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

APP_NAME="Moleway"
APP_BUNDLE="$ROOT/build/$APP_NAME.app"
DMG_PATH="$ROOT/build/$APP_NAME.dmg"
STAGING_DIR="$ROOT/build/dmg-staging"

if [ ! -d "$APP_BUNDLE" ]; then
  echo "找不到 $APP_BUNDLE，请先运行 Scripts/build_app.sh" >&2
  exit 1
fi

echo "==> 准备 DMG 内容"
rm -rf "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$STAGING_DIR"
cp -R "$APP_BUNDLE" "$STAGING_DIR/$APP_NAME.app"
ln -s /Applications "$STAGING_DIR/Applications"

echo "==> 生成 DMG"
hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH" >/dev/null

echo "==> 验证 DMG"
hdiutil verify "$DMG_PATH"

if [ -n "${SIGN_IDENTITY:-}" ]; then
  echo "==> 使用 $SIGN_IDENTITY 签名 DMG"
  codesign --force --sign "$SIGN_IDENTITY" "$DMG_PATH"
else
  echo "==> 未设置 SIGN_IDENTITY，跳过 DMG 开发者签名"
fi

if [ -n "${NOTARY_PROFILE:-}" ]; then
  if [ -z "${SIGN_IDENTITY:-}" ]; then
    echo "设置了 NOTARY_PROFILE 但未设置 SIGN_IDENTITY，跳过公证" >&2
  else
    echo "==> 提交 Apple 公证 (keychain profile: $NOTARY_PROFILE)"
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$DMG_PATH"
  fi
else
  echo "==> 未设置 NOTARY_PROFILE，跳过公证"
fi

rm -rf "$STAGING_DIR"
echo "==> 完成: $DMG_PATH"
