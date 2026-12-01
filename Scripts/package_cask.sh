#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Sources/LumaApp/Info.plist")}"
DIST_DIR="$ROOT_DIR/dist"
ZIP_PATH="$DIST_DIR/Luma-${VERSION}.zip"
DMG_PATH="$DIST_DIR/Luma-${VERSION}.dmg"
DERIVED_DATA="${DERIVED_DATA_PATH:-$ROOT_DIR/.build/DerivedData}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

TMP_WORK="$(mktemp -d)"
STAGE_DIR="$TMP_WORK/stage"
TMP_VERIFY="$TMP_WORK/verify"
DMG_STAGE="$TMP_WORK/dmg_stage"
DMG_MOUNT="$TMP_WORK/dmg_mount"
cleanup() {
  if [[ -d "$DMG_MOUNT" ]] && mount | grep -qF "$DMG_MOUNT"; then
    hdiutil detach "$DMG_MOUNT" -force >/dev/null 2>&1 || true
  fi
  rm -rf "$TMP_WORK"
}
trap cleanup EXIT
mkdir -p "$STAGE_DIR" "$TMP_VERIFY" "$DMG_STAGE" "$DMG_MOUNT" "$DIST_DIR"

echo "Generating Xcode project..."
xcodegen generate --spec "$ROOT_DIR/project.yml"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ -z "$ACTIVE_DEV_DIR" || "$ACTIVE_DEV_DIR" == "/Library/Developer/CommandLineTools" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

echo "Building Release Luma.app (version $VERSION)..."
xcodebuild \
  -project "$ROOT_DIR/Luma.xcodeproj" \
  -scheme Luma \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  build

BUILT_APP="$DERIVED_DATA/Build/Products/Release/Luma.app"
"$ROOT_DIR/Scripts/bundle_standalone.sh" "$BUILT_APP" "$STAGE_DIR"

# Avoid leaving an unarchived Luma.app in dist/ that Finder/Spotlight adds to Open With.
rm -rf "$DIST_DIR/Luma.app"
rm -f "$ZIP_PATH" "$DMG_PATH"

echo "Creating symlink-preserving zip archive at $ZIP_PATH..."
ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR/Luma.app" "$ZIP_PATH"
ditto -x -k "$ZIP_PATH" "$TMP_VERIFY"
codesign --verify --deep --strict "$TMP_VERIFY/Luma.app"

echo "Creating compressed disk image at $DMG_PATH..."
ditto "$STAGE_DIR/Luma.app" "$DMG_STAGE/Luma.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
  -volname "Luma ${VERSION}" \
  -srcfolder "$DMG_STAGE" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DMG_PATH" >/dev/null
hdiutil verify "$DMG_PATH" >/dev/null
hdiutil attach "$DMG_PATH" -mountpoint "$DMG_MOUNT" -nobrowse -readonly -noverify -noautoopen >/dev/null
codesign --verify --deep --strict "$DMG_MOUNT/Luma.app"
[[ -L "$DMG_MOUNT/Applications" ]]

if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -u "$BUILT_APP" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$STAGE_DIR/Luma.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$TMP_VERIFY/Luma.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$DMG_STAGE/Luma.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$DMG_MOUNT/Luma.app" >/dev/null 2>&1 || true
fi
hdiutil detach "$DMG_MOUNT" >/dev/null

ZIP_SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
DMG_SHA256="$(shasum -a 256 "$DMG_PATH" | awk '{print $1}')"
echo "Release packages verified cleanly."
echo "Archive:    $ZIP_PATH"
echo "ZIP SHA256: $ZIP_SHA256"
echo "DMG:        $DMG_PATH"
echo "DMG SHA256: $DMG_SHA256"
