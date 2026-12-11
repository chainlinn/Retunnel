#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"
BUILD_DIR="$REPO_DIR/.build/backhop-release"
CACHE_DIR="${TMPDIR:-/tmp}/backhop-clang-cache"
mkdir -p "$BUILD_DIR" "$CACHE_DIR"

export CLANG_MODULE_CACHE_PATH="$CACHE_DIR"
export SWIFT_DRIVER_CLANG_MODULE_CACHE_PATH="$CACHE_DIR"

echo "1/3 Compiling BackhopCore ($TARGET)..."
swiftc \
  -parse-as-library \
  -target "$TARGET" \
  -swift-version 5 \
  -O \
  -module-name BackhopCore \
  -emit-module \
  -emit-module-path "$BUILD_DIR/BackhopCore.swiftmodule" \
  -emit-library \
  -o "$BUILD_DIR/libBackhopCore.dylib" \
  -Xlinker -install_name -Xlinker "@rpath/libBackhopCore.dylib" \
  "$REPO_DIR"/Sources/BackhopCore/*.swift

echo "2/3 Compiling Backhop native macOS UI ($TARGET)..."
PLUGIN_ARGS=()
XCODE_PLUGINS="/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"
if [[ -d "$XCODE_PLUGINS" ]]; then
  PLUGIN_ARGS+=(-plugin-path "$XCODE_PLUGINS")
fi
swiftc \
  -parse-as-library \
  -target "$TARGET" \
  -swift-version 5 \
  -O \
  "${PLUGIN_ARGS[@]}" \
  -I "$BUILD_DIR" \
  -L "$BUILD_DIR" \
  -lBackhopCore \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -framework AppKit \
  -framework SwiftUI \
  -o "$BUILD_DIR/Backhop" \
  "$REPO_DIR"/Sources/Backhop/*.swift

echo "3/3 Assembling dist/Backhop.app..."
APP_DIR="$REPO_DIR/dist/Backhop.app"
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources"

cp "$BUILD_DIR/Backhop" "$APP_DIR/Contents/MacOS/Backhop"
cp "$BUILD_DIR/libBackhopCore.dylib" "$APP_DIR/Contents/Frameworks/libBackhopCore.dylib"
chmod 755 "$APP_DIR/Contents/MacOS/Backhop" "$APP_DIR/Contents/Frameworks/libBackhopCore.dylib"

cat > "$APP_DIR/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>Backhop</string>
  <key>CFBundleIdentifier</key>
  <string>dev.backhop.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Backhop</string>
  <key>CFBundleDisplayName</key>
  <string>Backhop</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSSupportsAutomaticGraphicsSwitching</key>
  <true/>
</dict>
</plist>
PLIST

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "$APP_DIR/Contents/Frameworks/libBackhopCore.dylib" >/dev/null 2>&1 || true
  codesign --force --deep --sign - "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "Built native macOS app: $APP_DIR"
du -sh "$APP_DIR"
ls -lh "$APP_DIR/Contents/MacOS/Backhop" "$APP_DIR/Contents/Frameworks/libBackhopCore.dylib"
