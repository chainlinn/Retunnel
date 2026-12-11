#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

VERSION="${RETUNNEL_VERSION:-0.1.0}"
VERSION="${VERSION#v}"
GITHUB_REPO="${RETUNNEL_GITHUB_REPO:-chainlinn/Retunnel}"
PACKAGE_ZIP=0
if [[ "${1:-}" == "--zip" ]]; then
  PACKAGE_ZIP=1
fi

ARCH="$(uname -m)"
TARGET="${ARCH}-apple-macosx14.0"
BUILD_DIR="$REPO_DIR/.build/retunnel-release"
CACHE_DIR="${TMPDIR:-/tmp}/retunnel-clang-cache"
mkdir -p "$BUILD_DIR" "$CACHE_DIR"

export CLANG_MODULE_CACHE_PATH="$CACHE_DIR"
export SWIFT_DRIVER_CLANG_MODULE_CACHE_PATH="$CACHE_DIR"

# Locate SwiftUI macro plugins dynamically (supports xcode-select and /Applications/Xcode.app)
PLUGIN_ARGS=()
ACTIVE_DEV="$(xcode-select -p 2>/dev/null || true)"
for cand in \
  "$ACTIVE_DEV/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins" \
  "/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform/Developer/usr/lib/swift/host/plugins"; do
  if [[ -d "$cand" ]]; then
    PLUGIN_ARGS+=(-plugin-path "$cand")
    break
  fi
done

echo "1/4 Compiling RetunnelCore ($TARGET, v$VERSION)..."
swiftc \
  -parse-as-library \
  -target "$TARGET" \
  -swift-version 5 \
  -O \
  -module-name RetunnelCore \
  -emit-module \
  -emit-module-path "$BUILD_DIR/RetunnelCore.swiftmodule" \
  -emit-library \
  -o "$BUILD_DIR/libRetunnelCore.dylib" \
  -Xlinker -install_name -Xlinker "@rpath/libRetunnelCore.dylib" \
  -framework AppKit \
  -framework CryptoKit \
  "$REPO_DIR"/Sources/RetunnelCore/*.swift

echo "2/4 Compiling Retunnel native macOS UI ($TARGET)..."
swiftc \
  -parse-as-library \
  -target "$TARGET" \
  -swift-version 5 \
  -O \
  "${PLUGIN_ARGS[@]}" \
  -I "$BUILD_DIR" \
  -L "$BUILD_DIR" \
  -lRetunnelCore \
  -Xlinker -rpath -Xlinker "@executable_path/../Frameworks" \
  -framework AppKit \
  -framework SwiftUI \
  -o "$BUILD_DIR/Retunnel" \
  "$REPO_DIR"/Sources/Retunnel/*.swift

echo "3/4 Staging & signing Retunnel.app..."
STAGE_APP="$REPO_DIR/dist/.Retunnel.app.stage.$$"
FINAL_APP="$REPO_DIR/dist/Retunnel.app"
mkdir -p "$REPO_DIR/dist"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Frameworks" "$STAGE_APP/Contents/Resources"

cp "$BUILD_DIR/Retunnel" "$STAGE_APP/Contents/MacOS/Retunnel"
cp "$BUILD_DIR/libRetunnelCore.dylib" "$STAGE_APP/Contents/Frameworks/libRetunnelCore.dylib"
chmod 755 "$STAGE_APP/Contents/MacOS/Retunnel" "$STAGE_APP/Contents/Frameworks/libRetunnelCore.dylib"

cat > "$STAGE_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>zh_CN</string>
  <key>CFBundleExecutable</key>
  <string>Retunnel</string>
  <key>CFBundleIdentifier</key>
  <string>dev.retunnel.app</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Retunnel</string>
  <key>CFBundleDisplayName</key>
  <string>Retunnel</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>RetunnelGitHubRepo</key>
  <string>${GITHUB_REPO}</string>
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

SIGN_ID="${RETUNNEL_CODESIGN_IDENTITY:--}"
codesign --force --sign "$SIGN_ID" "$STAGE_APP/Contents/Frameworks/libRetunnelCore.dylib"
codesign --force --deep --sign "$SIGN_ID" "$STAGE_APP"
codesign --verify --deep --strict "$STAGE_APP"

rm -rf "$FINAL_APP"
mv "$STAGE_APP" "$FINAL_APP"

echo "Built native macOS app: $FINAL_APP (v$VERSION)"
du -sh "$FINAL_APP"

if [[ "$PACKAGE_ZIP" -eq 1 ]]; then
  echo "4/4 Packaging release zip + SHA256SUMS.txt..."
  ZIP_NAME="Retunnel-macos-${ARCH}.zip"
  ZIP_PATH="$REPO_DIR/dist/$ZIP_NAME"
  rm -f "$ZIP_PATH" "$REPO_DIR/dist/SHA256SUMS.txt"
  ditto -c -k --sequesterRsrc --keepParent "$FINAL_APP" "$ZIP_PATH"
  (cd "$REPO_DIR/dist" && shasum -a 256 "$ZIP_NAME" > SHA256SUMS.txt)
  cat "$REPO_DIR/dist/SHA256SUMS.txt"
fi
