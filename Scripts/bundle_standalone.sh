#!/usr/bin/env zsh
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_SRC="${1:-$ROOT_DIR/.build/DerivedData/Build/Products/Release/Luma.app}"
OUT_DIR="${2:-$ROOT_DIR/dist}"
OUT_APP="$OUT_DIR/Luma.app"

if [[ -z "${DEVELOPER_DIR:-}" ]]; then
  ACTIVE_DEV_DIR="$(xcode-select -p 2>/dev/null || true)"
  if [[ -z "$ACTIVE_DEV_DIR" || "$ACTIVE_DEV_DIR" == "/Library/Developer/CommandLineTools" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
  fi
fi

if [[ ! -d "$APP_SRC" ]]; then
  echo "Building Release Luma.app..."
  xcodegen generate --spec "$ROOT_DIR/project.yml"
  xcodebuild \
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

RESOURCES_DIR="$OUT_APP/Contents/Resources"
mkdir -p "$RESOURCES_DIR"
for legal_file in LICENSE THIRD_PARTY_LICENSES.md; do
  if [[ ! -f "$ROOT_DIR/$legal_file" ]]; then
    echo "ERROR: Missing required distribution file: $ROOT_DIR/$legal_file" >&2
    exit 1
  fi
  cp -f "$ROOT_DIR/$legal_file" "$RESOURCES_DIR/$legal_file"
done

python3 - "$OUT_APP" "$DEPS_DIR" << 'PYEOF'
import glob
import os
import shutil
import subprocess
import sys

app_path, deps_dir = sys.argv[1], sys.argv[2]
luma_bin = os.path.join(app_path, "Contents/MacOS/Luma")
core_bin = os.path.join(app_path, "Contents/Frameworks/LumaCore.framework/Versions/A/LumaCore")

FALLBACK_RPATHS = [
    "/opt/homebrew/opt/ffmpeg/lib",
    "/opt/homebrew/lib",
    "/usr/local/lib",
]


def parse_macho(binary):
    out = subprocess.check_output(["otool", "-l", binary], text=True)
    loads = []
    rpaths = []
    cmd = None
    in_section = False
    for raw in out.splitlines():
        line = raw.strip()
        if line.startswith("Load command "):
            cmd = None
            in_section = False
            continue
        if line.startswith("cmd "):
            cmd = line.split(None, 1)[1]
            in_section = cmd in (
                "LC_LOAD_DYLIB",
                "LC_LOAD_WEAK_DYLIB",
                "LC_REEXPORT_DYLIB",
                "LC_LAZY_LOAD_DYLIB",
                "LC_RPATH",
            )
            continue
        if in_section:
            if cmd == "LC_RPATH" and line.startswith("path "):
                rpaths.append(line.split(None, 1)[1].rsplit(" (offset", 1)[0])
                in_section = False
            elif cmd != "LC_RPATH" and line.startswith("name "):
                loads.append(line.split(None, 1)[1].rsplit(" (offset", 1)[0])
                in_section = False
    return loads, rpaths


def is_system_dep(path):
    return path.startswith("/System/Library/") or path.startswith("/usr/lib/")


def is_embedded_framework_dep(binary, dep):
    return binary in (luma_bin, core_bin) and dep == "@rpath/LumaCore.framework/Versions/A/LumaCore"


def is_disallowed_rpath(rpath):
    return (
        rpath.startswith("/opt/homebrew")
        or rpath.startswith("/usr/local")
        or "Cellar" in rpath
    )


def resolve_dep(dep, parent_raw, parent_real, parent_rpaths, collected_rpaths):
    if dep.startswith("/"):
        if os.path.exists(dep):
            return os.path.realpath(dep)
        raise RuntimeError(f"Missing absolute dependency {dep} required by {parent_raw}")

    parent_dirs = [os.path.dirname(parent_real), os.path.dirname(parent_raw)]
    if dep.startswith("@loader_path/"):
        rel = dep[len("@loader_path/"):]
        for base_dir in parent_dirs:
            candidate = os.path.join(base_dir, rel)
            if os.path.exists(candidate):
                return os.path.realpath(candidate)
        raise RuntimeError(f"Unresolved @loader_path dependency {dep} required by {parent_raw}")

    if dep.startswith("@rpath/"):
        rel = dep[len("@rpath/"):]
        search_rpaths = []
        for rp in parent_rpaths + collected_rpaths + FALLBACK_RPATHS:
            if rp.startswith("@loader_path/"):
                rp_rel = rp[len("@loader_path/"):]
                for base_dir in parent_dirs:
                    search_rpaths.append(os.path.join(base_dir, rp_rel))
            elif rp == "@loader_path":
                search_rpaths.extend(parent_dirs)
            elif not rp.startswith("@executable_path"):
                search_rpaths.append(rp)
        for rp_dir in search_rpaths:
            candidate = os.path.join(rp_dir, rel)
            if os.path.exists(candidate):
                return os.path.realpath(candidate)
        raise RuntimeError(f"Unresolved @rpath dependency {dep} required by {parent_raw}")

    raise RuntimeError(f"Unsupported non-system dependency {dep} required by {parent_raw}")


# Discover all non-system dependencies recursively across Luma, LumaCore, and transitive dylibs.
real_to_bundle = {}
used_basenames = set()
collected_rpaths = []
rewrites = {}  # (dst_binary_path, old_dep) -> new_dep
copy_queue = []  # (dst_path, src_raw_path, src_real_path)

for root_bin in (luma_bin, core_bin):
    loads, rpaths = parse_macho(root_bin)
    for rp in rpaths:
        if is_disallowed_rpath(rp) and rp not in collected_rpaths:
            collected_rpaths.append(rp)
    copy_queue.append((root_bin, root_bin, os.path.realpath(root_bin)))

while copy_queue:
    dst_bin, src_raw, src_real = copy_queue.pop(0)
    loads, rpaths = parse_macho(src_raw)
    for rp in rpaths:
        if is_disallowed_rpath(rp) and rp not in collected_rpaths:
            collected_rpaths.append(rp)

    for dep in loads:
        if is_system_dep(dep) or is_embedded_framework_dep(dst_bin, dep):
            continue
        dep_real = resolve_dep(dep, src_raw, src_real, rpaths, collected_rpaths)
        if dep_real not in real_to_bundle:
            canon_base = os.path.basename(dep)
            if canon_base in used_basenames:
                canon_base = os.path.basename(dep_real)
            used_basenames.add(canon_base)
            dst_dep = os.path.join(deps_dir, canon_base)
            shutil.copy2(dep_real, dst_dep)
            os.chmod(dst_dep, 0o755)
            real_to_bundle[dep_real] = (dst_dep, canon_base)
            # Parse from original path (preserving symlink/Cellar dir for @loader_path/@rpath resolution).
            copy_queue.append((dst_dep, dep if dep.startswith("/") else dep_real, dep_real))
        _, target_base = real_to_bundle[dep_real]
        rewrites[(dst_bin, dep)] = f"@rpath/Deps/{target_base}"


def rewrite_binary(binary, id_name=None):
    loads, rpaths = parse_macho(binary)
    if id_name:
        subprocess.check_call(["install_name_tool", "-id", id_name, binary])
    for dep in loads:
        new_dep = rewrites.get((binary, dep))
        if new_dep and new_dep != dep:
            subprocess.check_call(["install_name_tool", "-change", dep, new_dep, binary])
    for rp in rpaths:
        if is_disallowed_rpath(rp):
            subprocess.check_call(["install_name_tool", "-delete_rpath", rp, binary])


for _, (dst_dep, canon_base) in sorted(real_to_bundle.items(), key=lambda kv: kv[1][1]):
    rewrite_binary(dst_dep, id_name=f"@rpath/Deps/{canon_base}")

rewrite_binary(core_bin)
rewrite_binary(luma_bin)

# Hard-fail audit across Luma, LumaCore, and every Deps/*.dylib.
all_binaries = [luma_bin, core_bin] + sorted(glob.glob(os.path.join(deps_dir, "*.dylib")))
failures = []
for binary in all_binaries:
    loads, rpaths = parse_macho(binary)
    otool_L_out = subprocess.check_output(["otool", "-L", binary], text=True)
    for rp in rpaths:
        if is_disallowed_rpath(rp):
            failures.append(f"{binary}: disallowed LC_RPATH '{rp}'")
    for dep in loads:
        if is_system_dep(dep):
            continue
        if is_embedded_framework_dep(binary, dep):
            if not os.path.exists(core_bin):
                failures.append(f"{binary}: missing embedded framework for '{dep}'")
            continue
        if dep.startswith("@rpath/Deps/"):
            rel = dep[len("@rpath/Deps/"):]
            if not os.path.exists(os.path.join(deps_dir, rel)):
                failures.append(f"{binary}: missing bundled dylib for '{dep}'")
            continue
        failures.append(f"{binary}: non-standalone dependency '{dep}'")
    for line in otool_L_out.splitlines()[1:]:
        path = line.strip().split(" (", 1)[0]
        if is_system_dep(path) or is_embedded_framework_dep(binary, path):
            continue
        if path.startswith("@rpath/Deps/") and os.path.exists(os.path.join(deps_dir, path[len("@rpath/Deps/"):])):
            continue
        failures.append(f"{binary}: otool -L reported leaked/unresolved '{path}'")

if failures:
    for msg in failures:
        print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)

print(f"Bundled {len(real_to_bundle)} standalone dylibs with clean LC_RPATH and otool -L audit.")
PYEOF

echo "Re-signing standalone Luma.app..."
find "$DEPS_DIR" -type f -name "*.dylib" -exec codesign --force --sign - {} \;
codesign --force --sign - "$OUT_APP/Contents/Frameworks/LumaCore.framework"
codesign --force --deep --sign - "$OUT_APP"

echo "Standalone bundle created at: $OUT_APP"
