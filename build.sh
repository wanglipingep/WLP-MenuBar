#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_NAME="WLP MenuBar"
EXECUTABLE_NAME="WLPMenuBar"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"

echo "🔨 Building $APP_NAME (release, universal arm64 + x86_64)..."
cd "$PROJECT_DIR"
if swift build -c release --arch arm64 --arch x86_64; then
    BIN_PATH="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/$EXECUTABLE_NAME"
else
    echo "⚠️  Universal build unavailable, falling back to native host architecture..."
    swift build -c release
    BIN_PATH="$(swift build -c release --show-bin-path)/$EXECUTABLE_NAME"
fi

echo "📦 Assembling $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$EXECUTABLE_NAME"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_BUNDLE/Contents/Info.plist"

echo "🎨 Generating AppIcon.icns..."
rm -rf "$ICONSET_DIR"
mkdir -p "$ICONSET_DIR"
ICON_GEN_BIN="$BUILD_DIR/generate_icon"
swiftc "$PROJECT_DIR/scripts/generate_icon.swift" -o "$ICON_GEN_BIN"
"$ICON_GEN_BIN" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET_DIR" "$ICON_GEN_BIN"

SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "🔏 Code signing with '$SIGN_IDENTITY' (stable TCC permissions across rebuilds)..."
    codesign --force --deep --options runtime --sign "$SIGN_IDENTITY" --identifier "com.wlp.menubar" "$APP_BUNDLE"
else
    echo "🔏 Ad-hoc code signing with stable identifier..."
    codesign --force --deep --sign - --identifier "com.wlp.menubar" "$APP_BUNDLE"
fi

echo "✅ Done! App bundle built at:"
echo "   $APP_BUNDLE"
