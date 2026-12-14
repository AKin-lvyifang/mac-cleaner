#!/bin/zsh
# 编译通用版（Apple 芯片 + Intel）→ 打包 → 安装到 /Applications 并启动
# ./build.sh        本机安装
# ./build.sh --dmg  另外生成 build/MacCleaner-<版本>.dmg 用于分发
set -e
cd "$(dirname "$0")"
VERSION="1.2.0"
LABEL="io.github.maccleaner"
STAGE="build/Mac Cleaner.app"
APP="/Applications/Mac Cleaner.app"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

mkdir -p build
for arch in arm64 x86_64; do
  swiftc -O -target $arch-apple-macos13.0 MacCleaner.swift -o build/MacCleaner-$arch
  swiftc -O -D PID_HELPER -target $arch-apple-macos13.0 MacCleaner.swift -o build/MacCleanerHelper-$arch
done
lipo -create build/MacCleaner-arm64 build/MacCleaner-x86_64 -output build/MacCleaner

lipo -create build/MacCleanerHelper-arm64 build/MacCleanerHelper-x86_64 -output build/MacCleanerHelper
codesign --force -s - build/MacCleanerHelper

# 图标：icon.swift 画 1024 图 → 各尺寸 → icns
swift icon.swift build/icon.png
rm -rf build/AppIcon.iconset && mkdir build/AppIcon.iconset
for s in 16 32 128 256 512; do
  sips -z $s $s build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}.png >/dev/null
  sips -z $((s*2)) $((s*2)) build/icon.png --out build/AppIcon.iconset/icon_${s}x${s}@2x.png >/dev/null
done
iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns

rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp build/MacCleaner "$STAGE/Contents/MacOS/MacCleaner"
cp build/AppIcon.icns build/MacCleanerHelper helper.sh install-helper.sh "$STAGE/Contents/Resources/"
cat > "$STAGE/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Mac Cleaner</string>
  <key>CFBundleIdentifier</key><string>$LABEL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleExecutable</key><string>MacCleaner</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>LSUIElement</key><true/>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
</dict></plist>
PL
codesign --force -s - "$STAGE"

if [[ "$1" == "--dmg" ]]; then
  rm -rf build/dmg && mkdir build/dmg
  cp -R "$STAGE" build/dmg/ && ln -s /Applications build/dmg/Applications
  rm -f "build/MacCleaner-$VERSION.dmg"
  hdiutil create -volname "Mac Cleaner" -srcfolder build/dmg -ov -format UDZO "build/MacCleaner-$VERSION.dmg" >/dev/null
  echo "已生成：build/MacCleaner-$VERSION.dmg"
fi

# 本机安装并启动（开机自启由系统在登录时拉起；App 启动时也会自己登记）
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -x MacCleaner 2>/dev/null || true
rm -rf "$APP" && cp -R "$STAGE" "$APP"
cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$APP/Contents/MacOS/MacCleaner</string></array>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Interactive</string>
</dict></plist>
PL
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "已安装并启动：$APP"
