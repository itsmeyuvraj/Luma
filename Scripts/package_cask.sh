#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Sources/LumaApp/Info.plist")}"
DIST_DIR="$ROOT_DIR/dist"
ZIP_PATH="$DIST_DIR/Luma-${VERSION}.zip"
DERIVED_DATA="${DERIVED_DATA_PATH:-$ROOT_DIR/.build/DerivedData}"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"

TMP_WORK="$(mktemp -d)"
trap 'rm -rf "$TMP_WORK"' EXIT
STAGE_DIR="$TMP_WORK/stage"
TMP_VERIFY="$TMP_WORK/verify"
mkdir -p "$STAGE_DIR" "$TMP_VERIFY" "$DIST_DIR"

echo "Generating Xcode project..."
xcodegen generate --spec "$ROOT_DIR/project.yml"

echo "Building Release Luma.app (version $VERSION)..."
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project "$ROOT_DIR/Luma.xcodeproj" \
  -scheme Luma \
  -configuration Release \
  -derivedDataPath "$DERIVED_DATA" \
  build

BUILT_APP="$DERIVED_DATA/Build/Products/Release/Luma.app"
"$ROOT_DIR/Scripts/bundle_standalone.sh" "$BUILT_APP" "$STAGE_DIR"

# Avoid leaving an unarchived Luma.app in dist/ that Finder/Spotlight adds to Open With.
rm -rf "$DIST_DIR/Luma.app"
rm -f "$ZIP_PATH"
echo "Creating symlink-preserving zip archive at $ZIP_PATH..."
ditto -c -k --sequesterRsrc --keepParent "$STAGE_DIR/Luma.app" "$ZIP_PATH"

ditto -x -k "$ZIP_PATH" "$TMP_VERIFY"
codesign --verify --deep --strict "$TMP_VERIFY/Luma.app"

if [[ -x "$LSREGISTER" ]]; then
  "$LSREGISTER" -u "$BUILT_APP" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$STAGE_DIR/Luma.app" >/dev/null 2>&1 || true
  "$LSREGISTER" -u "$TMP_VERIFY/Luma.app" >/dev/null 2>&1 || true
fi

SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
echo "Archive verified cleanly."
echo "Archive: $ZIP_PATH"
echo "SHA256:  $SHA256"
