#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$PKG_DIR/../.." && pwd)"

# Version resolution: explicit arg > exact tag at HEAD (release builds) > today's date.
# Never read package.json: its version drifts stale and produced mislabeled DMGs.
VERSION="${1:-}"
if [ -z "$VERSION" ]; then
  HEAD_TAG="$(git -C "$REPO_ROOT" describe --tags --exact-match 2>/dev/null || true)"
  if [[ "$HEAD_TAG" == v* ]]; then
    VERSION="${HEAD_TAG#v}"
    echo "[zcode-mac] Version derived from tag $HEAD_TAG"
  else
    VERSION="$(date +%Y.%m.%d)"
    echo "[zcode-mac] WARNING: no version argument and no exact version tag at HEAD; using date fallback $VERSION. Pass a version to stamp release builds." >&2
  fi
fi
ARCH="$(uname -m)"
DIST_DIR="$PKG_DIR/dist"
APP_NAME="ZCode Mac"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
DMG_NAME="ZCode-Mac-${VERSION}-mac-${ARCH}.dmg"
DMG_PATH="$DIST_DIR/$DMG_NAME"
STAGE_DIR="$DIST_DIR/dmg-stage"
ICON_SRC="$PKG_DIR/Resources/AppIcon-1024.png"

echo "[zcode-mac] Building release binaries (version=$VERSION arch=$ARCH)..."
swift build --package-path "$PKG_DIR" -c release

BIN_DIR="$(swift build --package-path "$PKG_DIR" -c release --show-bin-path)"
MAC_BIN="$BIN_DIR/ZCodeMac"
CLI_BIN="$BIN_DIR/zcode-swift"

rm -rf "$APP_BUNDLE" "$STAGE_DIR" "$DMG_PATH"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$MAC_BIN" "$APP_BUNDLE/Contents/MacOS/ZCodeMac"
cp "$CLI_BIN" "$APP_BUNDLE/Contents/MacOS/zcode-swift"
strip -x "$APP_BUNDLE/Contents/MacOS/ZCodeMac" "$APP_BUNDLE/Contents/MacOS/zcode-swift" || true

# Copy bundled plugin icons into Contents/Resources/PluginIcons
PLUGIN_ICONS_SRC="$PKG_DIR/Sources/ZCodeMac/Resources/PluginIcons"
if [ -d "$PLUGIN_ICONS_SRC" ]; then
  cp -R "$PLUGIN_ICONS_SRC" "$APP_BUNDLE/Contents/Resources/PluginIcons"
fi

# Generate native AppIcon.icns from ZCode's 1024x1024 logo
if [ -f "$ICON_SRC" ]; then
  ICONSET_DIR="$DIST_DIR/AppIcon.iconset"
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
    sz2=$((sz * 2))
    sips -z "$sz2" "$sz2" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET_DIR" -o "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
  rm -rf "$ICONSET_DIR"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>ZCodeMac</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>com.dparksports.zcode.mac</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>ZCode Mac</string>
  <key>CFBundleDisplayName</key>
  <string>ZCode Mac</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${VERSION}</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSHumanReadableCopyright</key>
  <string>Unofficial macOS app built by AI agents under Dan Park direction. Not affiliated with Z.AI. Apache License 2.0.</string>
  <key>NSMicrophoneUsageDescription</key>
  <string>ZCode Mac uses your microphone for on-device voice prompt dictation.</string>
  <key>NSSpeechRecognitionUsageDescription</key>
  <string>ZCode Mac uses on-device Speech Recognition to transcribe your voice prompts.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
PLIST

printf 'APPL????' > "$APP_BUNDLE/Contents/PkgInfo"

# Auto-detect a stable code-signing identity so macOS Keychain ACLs survive rebuilds:
#   1. Explicit MAC_SIGN_IDENTITY env var
#   2. Developer ID Application certificate
#   3. Apple Development certificate
#   4. Local self-signed "ZCode Mac Dev" (or "ZCode Native Dev") code-signing certificate
#   5. Fallback to ad-hoc "-"
detect_sign_identity() {
  if [ -n "${MAC_SIGN_IDENTITY:-}" ]; then
    printf '%s' "$MAC_SIGN_IDENTITY"
    return
  fi
  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"
  for pattern in "Developer ID Application:" "Apple Development:" "ZCode Mac Dev" "ZCode Native Dev"; do
    local match
    match="$(printf '%s\n' "$identities" | grep -F "$pattern" | head -n 1 | sed -E 's/.*"([^"]+)".*/\1/' || true)"
    if [ -n "$match" ]; then
      printf '%s' "$match"
      return
    fi
  done
  printf '%s' "-"
}

SIGN_IDENTITY="$(detect_sign_identity)"
echo "[zcode-mac] Signing $APP_BUNDLE (identity=$SIGN_IDENTITY)..."
if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "[zcode-mac] Note: Using ad-hoc signature. Create a local 'ZCode Native Dev' code-signing cert in Keychain Access (or set MAC_SIGN_IDENTITY) to avoid Keychain re-prompts across rebuilds."
fi
codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
echo "[zcode-mac] codesign --verify --deep --strict PASSED"

# Package DMG with /Applications drop link
mkdir -p "$STAGE_DIR"
cp -R "$APP_BUNDLE" "$STAGE_DIR/"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create \
  -volname "$APP_NAME $VERSION" \
  -srcfolder "$STAGE_DIR" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null

rm -rf "$STAGE_DIR"

APP_SIZE_KB="$(du -sk "$APP_BUNDLE" | awk '{print $1}')"
DMG_SIZE_BYTES="$(stat -f%z "$DMG_PATH")"
DMG_SIZE_MB="$(awk "BEGIN {printf \"%.2f\", $DMG_SIZE_BYTES / 1048576}")"
APP_SIZE_MB="$(awk "BEGIN {printf \"%.2f\", $APP_SIZE_KB / 1024}")"

echo "[zcode-mac] Built: $APP_BUNDLE (${APP_SIZE_MB} MB unpacked)"
echo "[zcode-mac] Built: $DMG_PATH (${DMG_SIZE_MB} MB DMG)"

# Hard anti-bloat gate: fail if DMG exceeds 10 MB
MAX_DMG_BYTES=$((10 * 1024 * 1024))
if [ "$DMG_SIZE_BYTES" -gt "$MAX_DMG_BYTES" ]; then
  echo "[zcode-mac] ERROR: DMG exceeded 10 MB anti-bloat budget ($DMG_SIZE_BYTES bytes)" >&2
  exit 1
fi
