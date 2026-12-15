#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DIST_DIR="${ORMMA_OUT_DIR:-$ROOT_DIR/dist}"
APP_DIR="$DIST_DIR/Ormma.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
XPC_DIR="$CONTENTS_DIR/XPCServices/OrmmaParser.xpc"
XPC_CONTENTS="$XPC_DIR/Contents"
XPC_MACOS="$XPC_CONTENTS/MacOS"
ENTITLEMENTS_DIR="$ROOT_DIR/scripts/entitlements"

VERSION="${ORMMA_VERSION:-1.0.0}"
BUILD_NUMBER="${ORMMA_BUILD_NUMBER:-3}"
UNIVERSAL=true
CREATE_DMG=false
PRODUCTION=false

for arg in "$@"; do
    case "$arg" in
        --universal) UNIVERSAL=true ;;
        --host-only) UNIVERSAL=false ;;
        --dmg) CREATE_DMG=true ;;
        --production) PRODUCTION=true ;;
        *) echo "Unknown option: $arg" >&2; exit 2 ;;
    esac
done

# S3: Production / Developer ID builds MUST provide real Ed25519 keys — never fall back to dev keys.
if [[ "$PRODUCTION" == true || -n "${DEVELOPER_ID:-}" ]]; then
    if [[ -z "${ORMMA_LICENSE_PUBLIC_KEY:-}" || -z "${ORMMA_UPDATE_PUBLIC_KEY:-}" ]]; then
        echo "ERROR: Production / signed builds require ORMMA_LICENSE_PUBLIC_KEY and ORMMA_UPDATE_PUBLIC_KEY." >&2
        exit 1
    fi
fi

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

if [[ "$UNIVERSAL" == true ]]; then
    echo "==> Building universal (arm64 + x86_64) Ormma, ormma-mcp, and OrmmaParser (release)..."
    for ARCH in arm64 x86_64; do
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product Ormma
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product ormma-mcp
        swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch "$ARCH" --product OrmmaParser
    done
    ARM_BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch arm64 --show-bin-path)"
    X86_BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --arch x86_64 --show-bin-path)"
else
    echo "==> Building host-arch Ormma, ormma-mcp, and OrmmaParser (release)..."
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product Ormma
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product ormma-mcp
    swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --product OrmmaParser
    BIN_DIR="$(swift build "${SWIFT_EXTRA_FLAGS[@]}" -c release --show-bin-path)"
fi

echo "==> Assembling Ormma.app bundle + sandboxed OrmmaParser.xpc (v${VERSION})..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$XPC_MACOS"

if [[ "$UNIVERSAL" == true ]]; then
    lipo -create "$ARM_BIN_DIR/Ormma" "$X86_BIN_DIR/Ormma" -output "$MACOS_DIR/Ormma"
    lipo -create "$ARM_BIN_DIR/ormma-mcp" "$X86_BIN_DIR/ormma-mcp" -output "$MACOS_DIR/ormma-mcp"
    lipo -create "$ARM_BIN_DIR/OrmmaParser" "$X86_BIN_DIR/OrmmaParser" -output "$XPC_MACOS/OrmmaParser"
else
    cp "$BIN_DIR/Ormma" "$MACOS_DIR/Ormma"
    cp "$BIN_DIR/ormma-mcp" "$MACOS_DIR/ormma-mcp"
    cp "$BIN_DIR/OrmmaParser" "$XPC_MACOS/OrmmaParser"
fi
chmod +x "$MACOS_DIR/Ormma" "$MACOS_DIR/ormma-mcp" "$XPC_MACOS/OrmmaParser"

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

if [[ -d "$ROOT_DIR/Models/OrmmaBiEncoder.mlmodelc" && -d "$ROOT_DIR/Models/OrmmaQAReader.mlmodelc" ]]; then
    echo "==> Bundling compact int8 CoreML neural models into Resources/Models/..."
    rm -rf "$RESOURCES_DIR/Models"
    mkdir -p "$RESOURCES_DIR/Models"
    ditto "$ROOT_DIR/Models/OrmmaBiEncoder.mlmodelc" "$RESOURCES_DIR/Models/OrmmaBiEncoder.mlmodelc"
    ditto "$ROOT_DIR/Models/OrmmaQAReader.mlmodelc" "$RESOURCES_DIR/Models/OrmmaQAReader.mlmodelc"
    [[ -f "$ROOT_DIR/Models/OrmmaBiEncoder.emb4" ]] && cp "$ROOT_DIR/Models/OrmmaBiEncoder.emb4" "$RESOURCES_DIR/Models/OrmmaBiEncoder.emb4"
    [[ -f "$ROOT_DIR/Models/OrmmaQAReader.emb4" ]] && cp "$ROOT_DIR/Models/OrmmaQAReader.emb4" "$RESOURCES_DIR/Models/OrmmaQAReader.emb4"
    [[ -f "$ROOT_DIR/Models/spm_vocab.bin" ]] && cp "$ROOT_DIR/Models/spm_vocab.bin" "$RESOURCES_DIR/Models/spm_vocab.bin"
    [[ -f "$ROOT_DIR/Models/qa_vocab.txt" ]] && cp "$ROOT_DIR/Models/qa_vocab.txt" "$RESOURCES_DIR/Models/qa_vocab.txt"
    [[ -f "$ROOT_DIR/Models/manifest.json" ]] && cp "$ROOT_DIR/Models/manifest.json" "$RESOURCES_DIR/Models/manifest.json"
fi

# Sandboxed XPC parser service Info.plist (SEC-04)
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
    <string>app.ormma.mac</string>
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
    <string>Copyright © 2026 Ormma. All rights reserved.</string>
    <key>LSMinimumSystemVersion</key>
    <string>15.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.productivity</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key>
    <true/>
    <key>CFBundleDocumentTypes</key>
    <array>
        <dict>
            <key>CFBundleTypeName</key>
            <string>Ormma License File</string>
            <key>CFBundleTypeExtensions</key>
            <array>
                <string>ormmalicense</string>
            </array>
            <key>CFBundleTypeRole</key>
            <string>Viewer</string>
        </dict>
    </array>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>OrmmaLicensePublicKey</key>
    <string>${ORMMA_LICENSE_PUBLIC_KEY:-DEV_PLACEHOLDER_UNSET}</string>
    <key>OrmmaUpdatePublicKey</key>
    <string>${ORMMA_UPDATE_PUBLIC_KEY:-DEV_PLACEHOLDER_UNSET}</string>
</dict>
</plist>
PLIST

# Sign each executable individually (inside-out, NEVER --deep) with Hardened Runtime + per-target entitlements (DIST-02).
if [[ -n "${DEVELOPER_ID:-}" ]]; then
    echo "==> Signing executables individually with Developer ID (${DEVELOPER_ID}) + Hardened Runtime..."
    SIGN_IDENTITY="$DEVELOPER_ID"
    SIGN_FLAGS=(--force --options runtime --timestamp)
else
    echo "==> Ad-hoc signing executables individually with Hardened Runtime (set DEVELOPER_ID + NOTARY_KEYCHAIN_PROFILE for distribution)..."
    SIGN_IDENTITY="-"
    SIGN_FLAGS=(--force --options runtime)
fi

codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/OrmmaParser.entitlements" --sign "$SIGN_IDENTITY" "$XPC_DIR"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/ormma-mcp.entitlements" --sign "$SIGN_IDENTITY" "$MACOS_DIR/ormma-mcp"
codesign "${SIGN_FLAGS[@]}" --entitlements "$ENTITLEMENTS_DIR/Ormma.entitlements" --sign "$SIGN_IDENTITY" "$APP_DIR"

echo "==> Verifying code signatures and sandboxed parser linkage..."
codesign --verify --strict --verbose=2 "$XPC_DIR"
codesign --verify --strict --verbose=2 "$MACOS_DIR/ormma-mcp"
codesign --verify --strict --verbose=2 "$APP_DIR"
if otool -L "$XPC_MACOS/OrmmaParser" | grep -q "CFNetwork"; then
    echo "ERROR: OrmmaParser.xpc unexpectedly links CFNetwork!" >&2
    exit 1
fi
if otool -L "$MACOS_DIR/ormma-mcp" | grep -q "CFNetwork"; then
    echo "ERROR: ormma-mcp unexpectedly links CFNetwork!" >&2
    exit 1
fi

if [[ -n "${DEVELOPER_ID:-}" && -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
    echo "==> Submitting to Apple Notary Service..."
    ZIP_PATH="$DIST_DIR/Ormma-notarize.zip"
    ditto -c -k --keepParent "$APP_DIR" "$ZIP_PATH"
    xcrun notarytool submit "$ZIP_PATH" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait
    xcrun stapler staple "$APP_DIR"
    rm -f "$ZIP_PATH"
fi

if [[ "$CREATE_DMG" == true ]]; then
    DMG_PATH="$DIST_DIR/Ormma-${VERSION}.dmg"
    DMG_STAGE="$DIST_DIR/dmg-stage"
    echo "==> Creating drag-to-Applications DMG at ${DMG_PATH}..."
    rm -rf "$DMG_STAGE" "$DMG_PATH"
    mkdir -p "$DMG_STAGE"
    ditto "$APP_DIR" "$DMG_STAGE/Ormma.app"
    ln -s /Applications "$DMG_STAGE/Applications"
    hdiutil create -volname "Ormma" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"
    rm -rf "$DMG_STAGE"
    if [[ -n "${DEVELOPER_ID:-}" ]]; then
        codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG_PATH"
        if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
            xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait
            xcrun stapler staple "$DMG_PATH"
        fi
    fi
fi

echo "==> Done! Universal app bundle ready at: $APP_DIR"
echo "    MCP server embedded at:     $MACOS_DIR/ormma-mcp"
echo "    XPC parser embedded at:     $XPC_DIR"
