#!/usr/bin/env bash
set -euo pipefail

# Usage: ARCH=arm64 VERSION=0.1.0 ./build.sh
#
# Builds the Quick Look Video preview extension using SwiftPM + MPVKit
# (no Xcode project needed).

ARCH="${ARCH:-arm64}"
VERSION="${VERSION:-dev}"
VERSION_CLEAN="${VERSION#v}"

APP_NAME="QuickLookVideo"
EXT_NAME="VideoQL"
DIST="dist"
APP_BUNDLE="$DIST/$APP_NAME.app"
EXT_BUNDLE="$APP_BUNDLE/Contents/PlugIns/$EXT_NAME.appex"

echo "Building $APP_NAME for arch: $ARCH, version: $VERSION_CLEAN"

swift build -c release --arch "$ARCH"
BIN_DIR="$(swift build -c release --arch "$ARCH" --show-bin-path)"

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"
mkdir -p "$EXT_BUNDLE/Contents/MacOS"

cp "$BIN_DIR/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
cp "$BIN_DIR/$EXT_NAME" "$EXT_BUNDLE/Contents/MacOS/$EXT_NAME"

sed "s/VERSION_PLACEHOLDER/$VERSION_CLEAN/" Info-App.plist > "$APP_BUNDLE/Contents/Info.plist"
sed "s/VERSION_PLACEHOLDER/$VERSION_CLEAN/" Info-Extension.plist > "$EXT_BUNDLE/Contents/Info.plist"

echo "Code-signing (ad-hoc)..."
codesign --force --sign - --entitlements Extension.entitlements "$EXT_BUNDLE"
codesign --force --sign - "$APP_BUNDLE"

echo "Zipping release artifact..."
ditto -c -k --sequesterRsrc --keepParent "$APP_BUNDLE" "$DIST/${APP_NAME}-${ARCH}.zip"

echo
echo "Built $APP_BUNDLE ($ARCH, $VERSION_CLEAN)"
echo
echo "To install: drag $APP_NAME.app to /Applications and open it once."
