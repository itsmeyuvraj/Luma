#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ROOT_DIR/Sources/LumaApp/Info.plist")}"
DIST_DIR="$ROOT_DIR/dist"
ZIP_PATH="$DIST_DIR/Luma-${VERSION}.zip"

echo "Generating Xcode project..."
xcodegen generate --spec "$ROOT_DIR/project.yml"

echo "Building Release Luma.app (version $VERSION)..."
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
  -project "$ROOT_DIR/Luma.xcodeproj" \
  -scheme Luma \
  -configuration Release \
  -derivedDataPath "$ROOT_DIR/.build/DerivedData" \
  build

"$ROOT_DIR/Scripts/bundle_standalone.sh" \
  "$ROOT_DIR/.build/DerivedData/Build/Products/Release/Luma.app" \
  "$DIST_DIR"

rm -f "$ZIP_PATH"
echo "Creating symlink-preserving zip archive at $ZIP_PATH..."
ditto -c -k --sequesterRsrc --keepParent "$DIST_DIR/Luma.app" "$ZIP_PATH"

TMP_VERIFY="$(mktemp -d)"
trap 'rm -rf "$TMP_VERIFY"' EXIT
ditto -x -k "$ZIP_PATH" "$TMP_VERIFY"
codesign --verify --deep --strict "$TMP_VERIFY/Luma.app"

SHA256="$(shasum -a 256 "$ZIP_PATH" | awk '{print $1}')"
echo "Archive verified cleanly."
echo "Archive: $ZIP_PATH"
echo "SHA256:  $SHA256"
