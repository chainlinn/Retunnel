#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_DIR"

VERSION="${RETUNNEL_VERSION:-0.2.0}"
VERSION="${VERSION#v}"
GITHUB_REPO="${RETUNNEL_GITHUB_REPO:-chainlinn/Retunnel}"

PACKAGE_ZIP=0
PACKAGE_DMG=0
for arg in "$@"; do
  case "$arg" in
    --zip)
      PACKAGE_ZIP=1
      ;;
    --dmg)
      PACKAGE_DMG=1
      ;;
    --release)
      PACKAGE_ZIP=1
      PACKAGE_DMG=1
      ;;
    *)
      echo "Unknown option: $arg (expected --zip, --dmg, or --release)" >&2
      exit 1
      ;;
  esac
done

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

echo "1/5 Generating native AppIcon.icns & DMG backdrop (v$VERSION)..."
ASSET_GEN="$BUILD_DIR/generate-assets"
if [[ ! -x "$ASSET_GEN" || "$REPO_DIR/scripts/generate-assets.swift" -nt "$ASSET_GEN" ]]; then
  swiftc \
    -target "$TARGET" \
    -swift-version 5 \
    -O \
    -framework AppKit \
    -framework CoreGraphics \
    -framework ImageIO \
    -framework UniformTypeIdentifiers \
    -o "$ASSET_GEN" \
    "$REPO_DIR/scripts/generate-assets.swift"
fi
"$ASSET_GEN" "$BUILD_DIR/AppIcon.icns" "$BUILD_DIR/dmg-bg.png" "$VERSION"

echo "2/5 Compiling RetunnelCore ($TARGET, v$VERSION)..."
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

echo "3/5 Compiling Retunnel native macOS UI ($TARGET)..."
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

echo "4/5 Staging & signing Retunnel.app..."
STAGE_APP="$REPO_DIR/dist/.Retunnel.app.stage.$$"
FINAL_APP="$REPO_DIR/dist/Retunnel.app"
mkdir -p "$REPO_DIR/dist"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Frameworks" "$STAGE_APP/Contents/Resources"

cp "$BUILD_DIR/Retunnel" "$STAGE_APP/Contents/MacOS/Retunnel"
cp "$BUILD_DIR/libRetunnelCore.dylib" "$STAGE_APP/Contents/Frameworks/libRetunnelCore.dylib"
cp "$BUILD_DIR/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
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
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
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

build_dmg() {
  local DMG_NAME="Retunnel-macos-${ARCH}.dmg"
  local DMG_PATH="$REPO_DIR/dist/$DMG_NAME"
  local VOL_NAME="Retunnel"
  local DMG_WORK="$BUILD_DIR/dmg-work.$$"
  local DMG_STAGE="$DMG_WORK/stage"
  local RW_DMG="$DMG_WORK/Retunnel-rw.dmg"
  local DEV_NODE=""
  local MOUNT_POINT=""

  cleanup_dmg() {
    if [[ -n "$DEV_NODE" ]]; then
      hdiutil detach "$DEV_NODE" >/dev/null 2>&1 || hdiutil detach -force "$DEV_NODE" >/dev/null 2>&1 || true
    fi
    rm -rf "$DMG_WORK"
  }
  trap cleanup_dmg RETURN

  rm -rf "$DMG_WORK" "$DMG_PATH"
  mkdir -p "$DMG_STAGE/.background"

  ditto "$FINAL_APP" "$DMG_STAGE/Retunnel.app"
  ln -s /Applications "$DMG_STAGE/Applications"
  cp "$BUILD_DIR/dmg-bg.png" "$DMG_STAGE/.background/dmg-bg.png"
  cp "$BUILD_DIR/AppIcon.icns" "$DMG_STAGE/.VolumeIcon.icns"

  # Detach any stale mounted Retunnel volume so Finder targets the exact disk cleanly
  if [[ -d "/Volumes/$VOL_NAME" ]]; then
    hdiutil detach "/Volumes/$VOL_NAME" >/dev/null 2>&1 || hdiutil detach -force "/Volumes/$VOL_NAME" >/dev/null 2>&1 || true
  fi

  hdiutil create \
    -srcfolder "$DMG_STAGE" \
    -volname "$VOL_NAME" \
    -fs HFS+ \
    -fsargs "-c c=64,a=16,e=16" \
    -format UDRW \
    -ov \
    "$RW_DMG" >/dev/null

  local ATTACH_OUT
  ATTACH_OUT="$(hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG")"
  DEV_NODE="$(printf '%s\n' "$ATTACH_OUT" | awk '/^\/dev\// {print $1; exit}')"
  MOUNT_POINT="$(printf '%s\n' "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
  local MOUNT_VOL_NAME
  MOUNT_VOL_NAME="$(basename "$MOUNT_POINT")"

  chflags hidden "$MOUNT_POINT/.background" "$MOUNT_POINT/.VolumeIcon.icns" 2>/dev/null || true
  if command -v SetFile >/dev/null 2>&1; then
    SetFile -a C "$MOUNT_POINT" 2>/dev/null || true
  fi

  # Write deterministic Bud1 .DS_Store directly (works identically locally and on headless CI)
  python3 "$REPO_DIR/scripts/write-dsstore.py" "$MOUNT_POINT" "$MOUNT_VOL_NAME" ".background/dmg-bg.png"

  sync
  hdiutil detach "$DEV_NODE" >/dev/null 2>&1 || hdiutil detach -force "$DEV_NODE" >/dev/null 2>&1
  DEV_NODE=""

  hdiutil convert "$RW_DMG" -format UDZO -imagekey zlib-level=9 -ov -o "$DMG_PATH" >/dev/null
  hdiutil verify "$DMG_PATH" >/dev/null
  echo "Built classic macOS installer DMG: $DMG_PATH"
  ls -lh "$DMG_PATH"
}

if [[ "$PACKAGE_ZIP" -eq 1 || "$PACKAGE_DMG" -eq 1 ]]; then
  echo "5/5 Packaging release artifacts + SHA256SUMS.txt..."
  ARTIFACTS=()
  if [[ "$PACKAGE_DMG" -eq 1 ]]; then
    build_dmg
    ARTIFACTS+=("Retunnel-macos-${ARCH}.dmg")
  fi
  if [[ "$PACKAGE_ZIP" -eq 1 ]]; then
    ZIP_NAME="Retunnel-macos-${ARCH}.zip"
    ZIP_PATH="$REPO_DIR/dist/$ZIP_NAME"
    rm -f "$ZIP_PATH"
    ditto -c -k --sequesterRsrc --keepParent "$FINAL_APP" "$ZIP_PATH"
    ARTIFACTS+=("$ZIP_NAME")
    ls -lh "$ZIP_PATH"
  fi
  rm -f "$REPO_DIR/dist/SHA256SUMS.txt"
  (cd "$REPO_DIR/dist" && shasum -a 256 "${ARTIFACTS[@]}" > SHA256SUMS.txt)
  cat "$REPO_DIR/dist/SHA256SUMS.txt"
fi
