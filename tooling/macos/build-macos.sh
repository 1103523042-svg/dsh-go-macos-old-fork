#!/usr/bin/env bash
set -euo pipefail

# Build DSH Go as a native macOS desktop app (remote hosts only, no local engine)
# using Flutter + Apple CommandLineTools (SwiftPM) — no Xcode.app required.

ROOT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
APP_DIR="$ROOT_DIR/app"
BUILD_ROOT="$APP_DIR/build/macos"
ASSEMBLE_DIR="$BUILD_ROOT/assemble"
SPM_DIR="$BUILD_ROOT/spm"
PACKAGES_DIR="$SPM_DIR/Packages"
APP_NAME="DSH Go"
OUT_APP="$BUILD_ROOT/$APP_NAME.app"

WITH_WEBRTC="${DSH_MACOS_WEBRTC:-1}"
SKIP_ASSEMBLE="${DSH_SKIP_ASSEMBLE:-0}"

# Locate Flutter binary
if [ -n "${FLUTTER_BIN:-}" ] && [ -x "$FLUTTER_BIN" ]; then
  :
elif command -v flutter >/dev/null 2>&1; then
  FLUTTER_BIN="$(command -v flutter)"
elif [ -n "${FLUTTER_ROOT:-}" ] && [ -x "$FLUTTER_ROOT/bin/flutter" ]; then
  FLUTTER_BIN="$FLUTTER_ROOT/bin/flutter"
else
  echo "Error: flutter not found on PATH (set FLUTTER_BIN or FLUTTER_ROOT)." >&2
  exit 1
fi

export PATH="$(dirname "$FLUTTER_BIN"):$PATH"
export FLUTTER_STORAGE_BASE_URL="${FLUTTER_STORAGE_BASE_URL:-https://storage.flutter-io.cn}"

echo "==> Using Flutter: $FLUTTER_BIN"
echo "==> SDKROOT: $(xcrun --sdk macosx --show-sdk-path)"

cd "$APP_DIR"

if [ ! -f ".flutter-plugins-dependencies" ]; then
  echo "==> Running flutter pub get..."
  flutter pub get --enforce-lockfile
fi

# 1. Assemble Flutter macOS arm64 release artifacts (App.framework, FlutterMacOS.framework, assets, shaders, native code assets)
if [ "$SKIP_ASSEMBLE" != "1" ] || [ ! -d "$ASSEMBLE_DIR/App.framework" ]; then
  echo "==> Assembling Flutter macOS arm64 release artifacts..."
  mkdir -p "$ASSEMBLE_DIR"
  flutter assemble \
    -dTargetPlatform=darwin \
    -dDarwinArchs=arm64 \
    -dBuildMode=release \
    -dTargetFile=lib/main.dart \
    -dTreeShakeIcons=true \
    -dExtraGenSnapshotOptions=--compiler-passes=-LICM \
    -dCodesignIdentity=- \
    --output="$ASSEMBLE_DIR" \
    release_macos_bundle_flutter_assets
else
  echo "==> Reusing existing Flutter assemble output at $ASSEMBLE_DIR"
fi

FLUTTER_FW_PARENT="$ASSEMBLE_DIR"
if [ ! -d "$FLUTTER_FW_PARENT/FlutterMacOS.framework" ]; then
  echo "Error: FlutterMacOS.framework missing from $ASSEMBLE_DIR" >&2
  exit 1
fi

# 2. Stage SwiftPM workspace for Runner + all macOS plugins
echo "==> Staging SwiftPM workspace at $SPM_DIR..."
mkdir -p "$PACKAGES_DIR/FlutterFramework/Sources/FlutterFramework" "$SPM_DIR/Sources/DSHGo"

write_if_changed() {
  local target="$1"
  local tmp="${target}.tmp"
  cat > "$tmp"
  if [ ! -f "$target" ] || ! cmp -s "$tmp" "$target"; then
    mv "$tmp" "$target"
  else
    rm -f "$tmp"
  fi
}

write_if_changed "$PACKAGES_DIR/FlutterFramework/Package.swift" <<'EOF'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "FlutterFramework",
  platforms: [.macOS(.v12)],
  products: [
    .library(name: "FlutterFramework", targets: ["FlutterFramework"]),
  ],
  targets: [
    .target(name: "FlutterFramework", dependencies: []),
  ]
)
EOF

write_if_changed "$PACKAGES_DIR/FlutterFramework/Sources/FlutterFramework/FlutterFramework.swift" <<'EOF'
// Placeholder target satisfied at compile/link time by -F <FlutterMacOS.framework dir>.
EOF

# Sync Runner sources
rsync -a --delete --exclude='Info.plist' "$APP_DIR/macos/Runner/" "$SPM_DIR/Sources/DSHGo/"

# Stage plugin Swift packages & generate root Package.swift
python3 - "$APP_DIR/.flutter-plugins-dependencies" "$PACKAGES_DIR" "$SPM_DIR/Package.swift" "$WITH_WEBRTC" <<'PY'
import json
import os
import pathlib
import shutil
import subprocess
import sys

deps_file = pathlib.Path(sys.argv[1])
packages_dir = pathlib.Path(sys.argv[2])
root_manifest = pathlib.Path(sys.argv[3])
with_webrtc = sys.argv[4] == "1"

# Plugins to include (exclude sherpa_onnx_macos: unused on remote-only desktop build)
SKIP = {"sherpa_onnx_macos"}
if not with_webrtc:
    SKIP.add("flutter_webrtc")

data = json.loads(deps_file.read_text())
plugins = data.get("plugins", {}).get("macos", [])

pkg_deps = []
target_deps = []

for p in plugins:
    name = p["name"]
    if not p.get("native_build", True) or name in SKIP:
        continue
    root = pathlib.Path(p["path"])
    candidates = [
        root / "macos" / name,
        root / "darwin" / name,
    ]
    pkg_src = next((c for c in candidates if (c / "Package.swift").exists()), None)
    if pkg_src is None:
        print(f"Warning: no Package.swift found for {name}, skipping", file=sys.stderr)
        continue

    dest = packages_dir / name
    # Sync plugin sources without mutating pub-cache (keeps ../FlutterFramework sibling valid)
    dest.mkdir(parents=True, exist_ok=True)
    subprocess.run(
        ["rsync", "-a", "--delete", f"{pkg_src}/", f"{dest}/"],
        check=True,
    )

    product = name.replace("_", "-")
    pkg_deps.append(f'    .package(name: "{name}", path: "Packages/{name}"),')
    target_deps.append(f'        .product(name: "{product}", package: "{name}"),')

manifest = f"""// swift-tools-version: 5.9
import PackageDescription

let package = Package(
  name: "DSHGoMacOS",
  platforms: [.macOS(.v12)],
  dependencies: [
    .package(name: "FlutterFramework", path: "Packages/FlutterFramework"),
{chr(10).join(pkg_deps)}
  ],
  targets: [
    .executableTarget(
      name: "DSHGo",
      dependencies: [
        .product(name: "FlutterFramework", package: "FlutterFramework"),
{chr(10).join(target_deps)}
      ],
      linkerSettings: [
        .linkedFramework("Cocoa"),
        .linkedFramework("PDFKit"),
        .linkedFramework("AudioToolbox"),
        .linkedFramework("WebKit"),
        .linkedFramework("Network"),
        .linkedFramework("AVFoundation"),
        .linkedFramework("CoreMedia"),
        .linkedFramework("CoreVideo"),
        .linkedFramework("QuartzCore"),
      ]
    ),
  ]
)
"""
if not root_manifest.exists() or root_manifest.read_text() != manifest:
    root_manifest.write_text(manifest)
print(f"Configured {len(pkg_deps)} macOS SwiftPM plugins.")
PY

# 3. Compile native macOS Runner + all SwiftPM plugins
echo "==> Building native macOS executable via swift build -c release..."
cd "$SPM_DIR"
swift build -c release \
  --arch arm64 \
  -Xswiftc -F"$FLUTTER_FW_PARENT" \
  -Xcc -F"$FLUTTER_FW_PARENT" \
  -Xlinker -F"$FLUTTER_FW_PARENT" \
  -Xlinker -framework -Xlinker FlutterMacOS \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks

BIN_PATH="$(swift build -c release --arch arm64 --show-bin-path)"
BUILT_EXE="$BIN_PATH/DSHGo"
if [ ! -x "$BUILT_EXE" ]; then
  echo "Error: compiled binary missing at $BUILT_EXE" >&2
  exit 1
fi

# 4. Generate AppIcon.icns from AppIcon-1024.png
ICON_SRC="$APP_DIR/ios/Runner/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
ICONSET_DIR="$BUILD_ROOT/AppIcon.iconset"
ICNS_OUT="$BUILD_ROOT/AppIcon.icns"
if [ -f "$ICON_SRC" ] && [ ! -f "$ICNS_OUT" ]; then
  echo "==> Generating AppIcon.icns..."
  rm -rf "$ICONSET_DIR"
  mkdir -p "$ICONSET_DIR"
  for sz in 16 32 128 256 512; do
    sips -z "$sz" "$sz" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}.png" >/dev/null
    dbl=$((sz * 2))
    sips -z "$dbl" "$dbl" "$ICON_SRC" --out "$ICONSET_DIR/icon_${sz}x${sz}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET_DIR" -o "$ICNS_OUT"
  rm -rf "$ICONSET_DIR"
fi

# 5. Assemble .app bundle
echo "==> Assembling $OUT_APP..."
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Frameworks" "$OUT_APP/Contents/Resources"

cp "$BUILT_EXE" "$OUT_APP/Contents/MacOS/$APP_NAME"
chmod +x "$OUT_APP/Contents/MacOS/$APP_NAME"
cp "$APP_DIR/macos/Runner/Info.plist" "$OUT_APP/Contents/Info.plist"
printf 'APPL????' > "$OUT_APP/Contents/PkgInfo"

if [ -f "$ICNS_OUT" ]; then
  cp "$ICNS_OUT" "$OUT_APP/Contents/Resources/AppIcon.icns"
fi

# Copy FlutterMacOS.framework, App.framework, and any native code assets (.framework / .dylib)
for item in "$ASSEMBLE_DIR"/*.framework "$ASSEMBLE_DIR"/*.dylib; do
  [ -e "$item" ] || continue
  base="$(basename "$item")"
  case "$base" in
    *.dSYM) continue ;;
  esac
  echo "  Embedding $base"
  rsync -a "$item" "$OUT_APP/Contents/Frameworks/"
done

# Copy native_assets frameworks/dylibs if nested under native_assets/
if [ -d "$ASSEMBLE_DIR/native_assets" ]; then
  find "$ASSEMBLE_DIR/native_assets" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0 | while IFS= read -r -d '' na; do
    echo "  Embedding native asset $(basename "$na")"
    rsync -a "$na" "$OUT_APP/Contents/Frameworks/"
  done
fi

# Copy WebRTC.framework (macOS slice) if built with flutter_webrtc
if [ "$WITH_WEBRTC" = "1" ]; then
  WEBRTC_FW="$(find "$SPM_DIR/.build/artifacts" -type d -path "*/macos-*/WebRTC.framework" 2>/dev/null | head -n 1 || true)"
  if [ -n "$WEBRTC_FW" ] && [ -d "$WEBRTC_FW" ]; then
    echo "  Embedding WebRTC.framework"
    rsync -a "$WEBRTC_FW" "$OUT_APP/Contents/Frameworks/"
  fi
fi

# Copy SwiftPM resource bundles (if any)
for b in "$BIN_PATH"/*.bundle; do
  [ -e "$b" ] || continue
  echo "  Copying resource bundle $(basename "$b")"
  rsync -a "$b" "$OUT_APP/Contents/Resources/"
done

# 6. Ad-hoc sign frameworks/dylibs first, then the app bundle
echo "==> Signing $OUT_APP (ad-hoc)..."
find "$OUT_APP/Contents/Frameworks" -maxdepth 1 \( -name "*.framework" -o -name "*.dylib" \) -print0 | while IFS= read -r -d '' fw; do
  codesign --force --sign - "$fw"
done
codesign --force --sign - "$OUT_APP"

echo "==> Done! App bundle created at:"
echo "    $OUT_APP"
