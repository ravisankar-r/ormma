#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ORMMA_OUT_DIR:-$ROOT_DIR/dist}"
APP_DIR="$DIST_DIR/Ormma.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
# The CLI lives in Helpers/ because "ormma" and "Ormma" are the same file on a case-insensitive volume.
HELPERS_DIR="$CONTENTS_DIR/Helpers"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
XPC_DIR="$CONTENTS_DIR/XPCServices/OrmmaParser.xpc"
XPC_CONTENTS="$XPC_DIR/Contents"
XPC_MACOS="$XPC_CONTENTS/MacOS"
ENTITLEMENTS_DIR="$ROOT_DIR/scripts/entitlements"
# shellcheck source=lib/check-bundle.sh
source "$ROOT_DIR/scripts/lib/check-bundle.sh"
# shellcheck source=lib/verify-models.sh
source "$ROOT_DIR/scripts/lib/verify-models.sh"

BUNDLE_ID="${ORMMA_BUNDLE_ID:-app.ormma.mac}"
ALLOW_NO_MODELS="${ORMMA_ALLOW_NO_MODELS:-0}"
VERSION="${ORMMA_VERSION:-1.0.0}"
BUILD_NUMBER="${ORMMA_BUILD_NUMBER:-3}"
UNIVERSAL=true

for arg in "$@"; do
    case "$arg" in
        --universal) UNIVERSAL=true ;;
        --host-only) UNIVERSAL=false ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

# S1: Strip developer workspace & username paths from shipped binaries via -file-prefix-map.
SWIFT_EXTRA_FLAGS=(
    -Xswiftc -file-prefix-map -Xswiftc "$ROOT_DIR=/ormma"
    -Xcc "-fdebug-prefix-map=$ROOT_DIR=/ormma"
    -Xcc "-ffile-prefix-map=$ROOT_DIR=/ormma"
)
if [[ -n "${ORMMA_SWIFT_FLAGS:-}" ]]; then
    # shellcheck disable=SC2206
    SWIFT_EXTRA_FLAGS+=(${ORMMA_SWIFT_FLAGS})
fi

cd "$ROOT_DIR"

# The app needs the models and their manifest. Check them before spending minutes on a build.
# ORMMA_ALLOW_NO_MODELS=1 builds a bundle without models (for CI). Such a bundle is not for release.
HAVE_MODELS=true
if [[ ! -d "$ROOT_DIR/Models/OrmmaBiEncoder.mlmodelc" || ! -d "$ROOT_DIR/Models/OrmmaQAReader.mlmodelc" ]]; then
    if [[ "$ALLOW_NO_MODELS" == "1" ]]; then
        HAVE_MODELS=false
        echo "WARNING: Models/ is missing. Building WITHOUT models (ORMMA_ALLOW_NO_MODELS=1). Do not release this bundle." >&2
    else
        echo "ERROR: Models/ is missing. Run scripts/fetch-models.sh (or scripts/export-models.sh) first." >&2
        exit 1
    fi
fi
if [[ "$HAVE_MODELS" == true ]]; then
    echo "==> Verifying Models/ against Models/manifest.json..."
    verify_models_dir "$ROOT_DIR/Models" || { echo "ERROR: model files do not match the manifest. Refusing to bundle them." >&2; exit 1; }
fi

if [[ "$UNIVERSAL" == true ]]; then
    echo "==> Building universal (arm64 + x86_64) Ormma, ormma, ormma-mcp, and OrmmaParser (release)..."
    for ARCH in arm64 x86_64; do
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product OrmmaApp
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product ormma
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product ormma-mcp
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product OrmmaParser
    done
    ARM_BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch arm64 --show-bin-path)"
    X86_BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch x86_64 --show-bin-path)"
else
    echo "==> Building host-arch Ormma, ormma, ormma-mcp, and OrmmaParser (release)..."
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product OrmmaApp
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product ormma
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product ormma-mcp
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product OrmmaParser
    BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --show-bin-path)"
fi

echo "==> Assembling Ormma.app bundle + sandboxed OrmmaParser.xpc (v${VERSION})..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$HELPERS_DIR" "$RESOURCES_DIR" "$XPC_MACOS"

if [[ "$UNIVERSAL" == true ]]; then
    lipo -create "$ARM_BIN_DIR/OrmmaApp" "$X86_BIN_DIR/OrmmaApp" -output "$MACOS_DIR/Ormma"
    lipo -create "$ARM_BIN_DIR/ormma" "$X86_BIN_DIR/ormma" -output "$HELPERS_DIR/ormma"
    lipo -create "$ARM_BIN_DIR/ormma-mcp" "$X86_BIN_DIR/ormma-mcp" -output "$MACOS_DIR/ormma-mcp"
    lipo -create "$ARM_BIN_DIR/OrmmaParser" "$X86_BIN_DIR/OrmmaParser" -output "$XPC_MACOS/OrmmaParser"
else
    cp "$BIN_DIR/OrmmaApp" "$MACOS_DIR/Ormma"
    cp "$BIN_DIR/ormma" "$HELPERS_DIR/ormma"
    cp "$BIN_DIR/ormma-mcp" "$MACOS_DIR/ormma-mcp"
    cp "$BIN_DIR/OrmmaParser" "$XPC_MACOS/OrmmaParser"
fi
chmod +x "$MACOS_DIR/Ormma" "$HELPERS_DIR/ormma" "$MACOS_DIR/ormma-mcp" "$XPC_MACOS/OrmmaParser"

echo "==> Generating Ormma.icns..."
if [[ -f "$DIST_DIR/Ormma.icns" && "${ORMMA_REUSE_ICNS:-0}" == "1" ]]; then
    cp "$DIST_DIR/Ormma.icns" "$RESOURCES_DIR/Ormma.icns"
elif [[ -f "$ROOT_DIR/dist/Ormma.icns" && "${ORMMA_REUSE_ICNS:-0}" == "1" ]]; then
    cp "$ROOT_DIR/dist/Ormma.icns" "$RESOURCES_DIR/Ormma.icns"
else
    ICONSET_DIR="$DIST_DIR/Ormma.iconset"
    rm -rf "$ICONSET_DIR"
    swift "$ROOT_DIR/scripts/generate-icon.swift" "$ICONSET_DIR"
    iconutil -c icns "$ICONSET_DIR" -o "$RESOURCES_DIR/Ormma.icns"
    rm -rf "$ICONSET_DIR"
fi

if [[ "$HAVE_MODELS" == true ]]; then
    echo "==> Bundling Core ML models and manifest.json into Resources/Models/..."
    rm -rf "$RESOURCES_DIR/Models"
    mkdir -p "$RESOURCES_DIR/Models"
    ditto "$ROOT_DIR/Models/OrmmaBiEncoder.mlmodelc" "$RESOURCES_DIR/Models/OrmmaBiEncoder.mlmodelc"
    ditto "$ROOT_DIR/Models/OrmmaQAReader.mlmodelc" "$RESOURCES_DIR/Models/OrmmaQAReader.mlmodelc"
    [[ -f "$ROOT_DIR/Models/OrmmaBiEncoder.emb4" ]] && cp "$ROOT_DIR/Models/OrmmaBiEncoder.emb4" "$RESOURCES_DIR/Models/OrmmaBiEncoder.emb4"
    [[ -f "$ROOT_DIR/Models/OrmmaQAReader.emb4" ]] && cp "$ROOT_DIR/Models/OrmmaQAReader.emb4" "$RESOURCES_DIR/Models/OrmmaQAReader.emb4"
    [[ -f "$ROOT_DIR/Models/spm_vocab.bin" ]] && cp "$ROOT_DIR/Models/spm_vocab.bin" "$RESOURCES_DIR/Models/spm_vocab.bin"
    [[ -f "$ROOT_DIR/Models/qa_vocab.txt" ]] && cp "$ROOT_DIR/Models/qa_vocab.txt" "$RESOURCES_DIR/Models/qa_vocab.txt"
    cp "$ROOT_DIR/Models/manifest.json" "$RESOURCES_DIR/Models/manifest.json"
    echo "==> Verifying the bundled copy against the bundled manifest..."
    verify_models_dir "$RESOURCES_DIR/Models" || { echo "ERROR: bundled models do not match the bundled manifest." >&2; exit 1; }
fi

# Sandboxed XPC parser service Info.plist
cat > "$XPC_CONTENTS/Info.plist" <<XPCPLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>OrmmaParser</string>
    <key>CFBundleIdentifier</key>
    <string>app.ormma.mac.parser</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>OrmmaParser</string>
    <key>CFBundlePackageType</key>
    <string>XPC!</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>XPCService</key>
    <dict>
        <key>ServiceType</key>
        <string>Application</string>
    </dict>
</dict>
</plist>
XPCPLIST

# Main Ormma.app Info.plist
cat > "$CONTENTS_DIR/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Ormma</string>
    <key>CFBundleIconFile</key>
    <string>Ormma</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Ormma</string>
    <key>CFBundleDisplayName</key>
    <string>Ormma</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Ravisankar. MIT License.</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
</dict>
</plist>
PLIST

# Sign each executable individually (inside-out, NEVER --deep) with Hardened Runtime + per-target entitlements.
# Default is ad-hoc signing, which needs no Apple developer account. Optionally set SIGN_IDENTITY to a
# signing identity from your keychain (for example a "Developer ID Application: ..." name). This script does
# not notarise.
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
SIGN_FLAGS=(--force --options runtime)
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    echo "==> Ad-hoc signing executables individually with Hardened Runtime..."
else
    echo "==> Signing executables individually with identity '${SIGN_IDENTITY}' + Hardened Runtime..."
    SIGN_FLAGS+=(--timestamp)
fi

codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/OrmmaParser.entitlements" --sign "$SIGN_IDENTITY" "$XPC_DIR"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/ormma-mcp.entitlements" --sign "$SIGN_IDENTITY" "$MACOS_DIR/ormma-mcp"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/ormma-cli.entitlements" --sign "$SIGN_IDENTITY" "$HELPERS_DIR/ormma"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/Ormma.entitlements" --sign "$SIGN_IDENTITY" "$APP_DIR"

echo "==> Verifying code signatures and sandboxed parser linkage..."
codesign --verify --strict --verbose=2 "$XPC_DIR"
codesign --verify --strict --verbose=2 "$MACOS_DIR/ormma-mcp"
codesign --verify --strict --verbose=2 "$HELPERS_DIR/ormma"
codesign --verify --strict --verbose=2 "$APP_DIR"
if otool -L "$XPC_MACOS/OrmmaParser" | grep -q "CFNetwork"; then
    echo "ERROR: OrmmaParser.xpc unexpectedly links CFNetwork!" >&2
    exit 1
fi
if otool -L "$MACOS_DIR/ormma-mcp" | grep -q "CFNetwork"; then
    echo "ERROR: ormma-mcp unexpectedly links CFNetwork!" >&2
    exit 1
fi

# Guard: fail the build if the bundle can hide the app behind the CLI (scripts/lib/check-bundle.sh).
echo "==> Checking the bundle layout..."
check_bundle_layout "$APP_DIR" || exit 1

echo "==> Done! App bundle ready at: $APP_DIR"
echo "    Command-line tool:          $HELPERS_DIR/ormma"
echo "    MCP server embedded at:     $MACOS_DIR/ormma-mcp"
echo "    XPC parser embedded at:     $XPC_DIR"
