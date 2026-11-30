#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="${1:-$ROOT_DIR/.build/DerivedData/Build/Products/Release/Luma.app}"
OUT_DIR="${2:-$ROOT_DIR/dist}"
OUT_APP="$OUT_DIR/Luma.app"

if [[ ! -d "$APP_SRC" ]]; then
  echo "Building Release Luma.app..."
  xcodegen generate --spec "$ROOT_DIR/project.yml"
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild \
    -project "$ROOT_DIR/Luma.xcodeproj" \
    -scheme Luma \
    -configuration Release \
    -derivedDataPath "$ROOT_DIR/.build/DerivedData" \
    build
  APP_SRC="$ROOT_DIR/.build/DerivedData/Build/Products/Release/Luma.app"
fi

mkdir -p "$OUT_DIR"
rm -rf "$OUT_APP"
cp -R "$APP_SRC" "$OUT_APP"

DEPS_DIR="$OUT_APP/Contents/Frameworks/Deps"
mkdir -p "$DEPS_DIR"

python3 - "$OUT_APP" "$DEPS_DIR" << 'PYEOF'
import os
import shutil
import subprocess
import sys

app_path, deps_dir = sys.argv[1], sys.argv[2]
core_bin = os.path.join(app_path, "Contents/Frameworks/LumaCore.framework/Versions/A/LumaCore")

def otool_deps(binary):
    out = subprocess.check_output(["otool", "-L", binary], text=True)
    deps = []
    for line in out.splitlines()[1:]:
        path = line.strip().split(" (", 1)[0]
        if path.startswith("/opt/homebrew/"):
            deps.append(path)
    return deps

seen = {}
queue = otool_deps(core_bin)
while queue:
    src = queue.pop(0)
    real = os.path.realpath(src)
    base = os.path.basename(src)
    if base in seen:
        continue
    dst = os.path.join(deps_dir, base)
    shutil.copy2(real, dst)
    os.chmod(dst, 0o755)
    seen[base] = dst
    queue.extend(otool_deps(dst))

def rewrite_binary(binary, id_name=None):
    if id_name:
        subprocess.check_call(["install_name_tool", "-id", id_name, binary])
    for dep in otool_deps(binary):
        base = os.path.basename(dep)
        if base in seen:
            subprocess.check_call([
                "install_name_tool", "-change", dep, f"@rpath/Deps/{base}", binary
            ])

for base, dst in seen.items():
    rewrite_binary(dst, id_name=f"@rpath/Deps/{base}")

rewrite_binary(core_bin)
PYEOF

echo "Re-signing standalone Luma.app..."
find "$DEPS_DIR" -type f -name "*.dylib" -exec codesign --force --sign - {} \;
codesign --force --sign - "$OUT_APP/Contents/Frameworks/LumaCore.framework"
codesign --force --deep --sign - "$OUT_APP"

echo "Standalone bundle created at: $OUT_APP"
