#!/bin/zsh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="WLP MenuBar"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PROJECT_DIR/Resources/Info.plist")"
BUILD_DIR="$PROJECT_DIR/build"
APP_BUNDLE="$BUILD_DIR/$APP_NAME.app"
STAGING_DIR="$BUILD_DIR/dmg_staging"
RW_DMG="$BUILD_DIR/WLP-MenuBar-rw.dmg"
FINAL_DMG="$BUILD_DIR/WLP-MenuBar-$VERSION.dmg"
VOLUME_NAME="$APP_NAME $VERSION"

# 1. Ensure fresh signed Release build of WLP MenuBar.app
"$PROJECT_DIR/build.sh"

# 2. Prepare staging directory with .app, Applications symlink, and .background image
echo "🗂️  Preparing DMG staging directory..."
rm -rf "$STAGING_DIR" "$RW_DMG" "$FINAL_DMG"
mkdir -p "$STAGING_DIR/.background"

cp -R "$APP_BUNDLE" "$STAGING_DIR/$APP_NAME.app"
ln -s /Applications "$STAGING_DIR/Applications"

echo "🎨 Generating Retina DMG background image..."
BG_GEN_BIN="$BUILD_DIR/generate_dmg_bg"
swiftc "$PROJECT_DIR/scripts/generate_dmg_bg.swift" -o "$BG_GEN_BIN"
"$BG_GEN_BIN" "$STAGING_DIR/.background/background.png"
rm -f "$BG_GEN_BIN"

# 3. Create writable DMG
echo "💿 Creating read-write DMG..."
hdiutil create \
    -srcfolder "$STAGING_DIR" \
    -volname "$VOLUME_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -size 40m \
    "$RW_DMG"

# 4. Mount and configure Finder drag-to-Applications layout
echo "📐 Configuring Finder window layout..."
# Detach any leftover volume with the same name first
if [[ -d "/Volumes/$VOLUME_NAME" ]]; then
    hdiutil detach "/Volumes/$VOLUME_NAME" -force 2>/dev/null || true
fi

ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
DEVICE="$(echo "$ATTACH_OUT" | awk '/\/Volumes\// {print $1; exit}')"
MOUNT_DIR="$(echo "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
ACTUAL_VOL_NAME="$(basename "$MOUNT_DIR")"

# Set custom volume icon from AppIcon.icns
if [[ -f "$APP_BUNDLE/Contents/Resources/AppIcon.icns" ]]; then
    cp "$APP_BUNDLE/Contents/Resources/AppIcon.icns" "$MOUNT_DIR/.VolumeIcon.icns"
    SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns" 2>/dev/null || true
    SetFile -a C "$MOUNT_DIR" 2>/dev/null || true
fi

# Give Finder a moment to index the mounted volume
sleep 1.5

# Apply Finder view options, background picture, and exact icon coordinates
osascript <<EOF
tell application "Finder"
    set volAlias to (POSIX file "$MOUNT_DIR" as alias)
    set bgAlias to (POSIX file "$MOUNT_DIR/.background/background.png" as alias)
    open volAlias
    delay 1.0
    tell Finder window 1
        set current view to icon view
        try
            set toolbar visible to false
        end try
        try
            set statusbar visible to false
        end try
        try
            set sidebar width to 0
        end try
        set the bounds to {260, 180, 860, 560}
        set viewOptions to the icon view options
        try
            set arrangement of viewOptions to not arranged
        end try
        try
            set icon size of viewOptions to 96
        end try
        try
            set text size of viewOptions to 13
        end try
        try
            set background picture of viewOptions to bgAlias
        end try
        delay 0.5
        set position of item "$APP_NAME.app" to {165, 185}
        set position of item "Applications" to {435, 185}
        delay 1.2
        close
    end tell
end tell
EOF

# Hide .background and flush
chflags hidden "$MOUNT_DIR/.background" 2>/dev/null || true
sync
sleep 1

echo "⏏️  Detaching temporary volume..."
hdiutil detach "$DEVICE" -quiet || hdiutil detach "$DEVICE" -force

# 5. Convert to compressed read-only UDZO DMG
echo "🗜️  Compressing final DMG..."
hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$FINAL_DMG"

rm -rf "$RW_DMG" "$STAGING_DIR"

# 6. Sign final DMG with Developer ID (preferred) or Apple Development certificate if available
SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
if [[ -z "$SIGN_IDENTITY" ]]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')"
fi
if [[ -n "$SIGN_IDENTITY" ]]; then
    echo "🔏 Signing DMG with '$SIGN_IDENTITY'..."
    codesign --force --sign "$SIGN_IDENTITY" "$FINAL_DMG"
fi

echo "🔍 Verifying DMG integrity..."
hdiutil verify "$FINAL_DMG"

# 7. Generate official update manifest (build/latest.json) for wanglp.cn:8081/wlp-menubar/latest.json
BUILD_NUM="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PROJECT_DIR/Resources/Info.plist")"
SHA256_HEX="$(shasum -a 256 "$FINAL_DMG" | awk '{print $1}')"
RELEASE_DATE="$(date +%Y-%m-%d)"
MANIFEST_PATH="$BUILD_DIR/latest.json"
cat > "$MANIFEST_PATH" <<JSON
{
  "version": "$VERSION",
  "build": $BUILD_NUM,
  "releaseDate": "$RELEASE_DATE",
  "downloadURL": "https://wanglp.cn:8081/wlp-menubar/download/WLP-MenuBar-$VERSION.dmg",
  "pageURL": "https://wanglp.cn:8081/wlp-menubar/",
  "sha256": "$SHA256_HEX",
  "notes": "彻底重构 macOS 27+（含 macOS 27.3）菜单栏聚合与扫描后端：适配 MenuBarAgent 统一合成架构，解决运行中程序误显「无菜单栏图标」及占位条失效导致「显示 ↔ 聚合」无法隐藏的问题。\n新增 macOS 27 原生 trackedApplications 容器偏好隐藏/显示引擎（退出或重启自动完整恢复，绝不影响用户自行关闭的系统项）与并发 AXExtrasMenuBar 扫描。\n支持隐藏前自动采集高清菜单栏原图切片并在聚合栏回放原生左/右键点击，同时保留 macOS 13–26 全部现有能力无回归。"
}
JSON

echo "✅ DMG installer & update manifest ready:"
ls -lh "$FINAL_DMG" "$MANIFEST_PATH"
