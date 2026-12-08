#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-1.0.0}"
APP_NAME="TurnDown"
TARGET_NAME="turndown"
DIST_DIR="$ROOT_DIR/dist"
BUILD_DIR="$DIST_DIR/build"
STAGING_DIR="$DIST_DIR/dmg-staging"
DMG_PATH="$DIST_DIR/${APP_NAME}-${VERSION}-arm64.dmg"

echo "==> [1/4] Building df-bridge Rust static library (macOS 15.0+)..."
cd "$ROOT_DIR/df-bridge"
MACOSX_DEPLOYMENT_TARGET=15.0 cargo build --release

echo "==> [2/4] Building ${APP_NAME}.app (Release, arm64)..."
rm -rf "$BUILD_DIR" "$STAGING_DIR" "$DMG_PATH"
mkdir -p "$DIST_DIR"

cd "$ROOT_DIR"
xcodebuild \
  -project turndown.xcodeproj \
  -scheme "$TARGET_NAME" \
  -configuration Release \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$BUILD_DIR" \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGNING_ALLOWED=YES \
  build

BUILT_APP="$BUILD_DIR/Build/Products/Release/${TARGET_NAME}.app"
FINAL_APP="$DIST_DIR/${APP_NAME}.app"

if [[ ! -d "$BUILT_APP" ]]; then
  echo "Error: Built app not found at $BUILT_APP"
  exit 1
fi

echo "==> [3/4] Copying & Ad-hoc signing ${APP_NAME}.app..."
rm -rf "$FINAL_APP"
cp -R "$BUILT_APP" "$FINAL_APP"
codesign --force --deep --sign - "$FINAL_APP"
codesign --verify --deep --strict "$FINAL_APP"

echo "==> [4/4] Creating DMG at $DMG_PATH..."
mkdir -p "$STAGING_DIR"
cp -R "$FINAL_APP" "$STAGING_DIR/${APP_NAME}.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
  -volname "$APP_NAME" \
  -srcfolder "$STAGING_DIR" \
  -ov \
  -format UDZO \
  "$DMG_PATH"

rm -rf "$STAGING_DIR" "$BUILD_DIR"

echo ""
echo "========================================"
echo "  Build complete!"
echo "  App: $FINAL_APP"
echo "  DMG: $DMG_PATH"
echo "========================================"
ls -lh "$DMG_PATH"
