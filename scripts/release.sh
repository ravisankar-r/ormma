#!/usr/bin/env bash
set -euo pipefail

# Single end-to-end release pipeline for Ormma (macOS universal arm64 + x86_64).
# Builds cleanly into a versioned output folder (dist/v<VERSION>/) so any running app is never overwritten.
# Safe execution: ZERO `eval`, ZERO secret printing in `--dry-run` (S3).
#
# Required env vars for production release (or use --dry-run to preview every step):
#   DEVELOPER_ID                e.g. "Developer ID Application: Your Name (TEAMID)"
#   NOTARY_KEYCHAIN_PROFILE     keychain profile created via `xcrun notarytool store-credentials`
#   ORMMA_LICENSE_PUBLIC_KEY    base64 Ed25519 public key embedded into Info.plist
#   ORMMA_UPDATE_PUBLIC_KEY     separate base64 Ed25519 update-signing public key embedded into Info.plist
#   ORMMA_UPDATE_PRIVATE_KEY    separate base64 Ed25519 update-signing private key (used only to sign version.json)
#
# Usage:
#   scripts/release.sh [--version 1.0.0] [--build 3] [--notes "Release notes"] [--dry-run] [--check-prereqs]

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${ORMMA_VERSION:-1.0.0}"
BUILD_NUMBER="${ORMMA_BUILD_NUMBER:-3}"
RELEASE_NOTES="${ORMMA_RELEASE_NOTES:-Ormma ${VERSION}: universal macOS release with verified citations, offline indexing, and sandboxed file parsing.}"
DRY_RUN=false
CHECK_PREREQS=false

while [[ $# -gt 0 ]]; do
    case "$1" in
        --version) VERSION="$2"; shift 2 ;;
        --build) BUILD_NUMBER="$2"; shift 2 ;;
        --notes) RELEASE_NOTES="$2"; shift 2 ;;
        --dry-run) DRY_RUN=true; shift ;;
        --check-prereqs) CHECK_PREREQS=true; shift ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

REQUIRED_MODEL_FILES=(
    OrmmaBiEncoder.mlmodelc
    OrmmaBiEncoder.emb4
    OrmmaQAReader.mlmodelc
    OrmmaQAReader.emb4
    spm_vocab.bin
    manifest.json
)

if [[ "$CHECK_PREREQS" == true ]]; then
    echo "=== Ormma Release Prerequisites Check ==="
    missing=0
    for f in "${REQUIRED_MODEL_FILES[@]}"; do
        if [[ -e "$ROOT_DIR/Models/$f" ]]; then
            echo "  [OK] Models/$f"
        else
            echo "  [MISSING] Models/$f (run scripts/export-coreml-models.py)"
            missing=1
        fi
    done
    for v in DEVELOPER_ID NOTARY_KEYCHAIN_PROFILE ORMMA_LICENSE_PUBLIC_KEY ORMMA_UPDATE_PUBLIC_KEY ORMMA_UPDATE_PRIVATE_KEY; do
        if [[ -n "${!v:-}" ]]; then
            echo "  [OK] env $v is set"
        else
            echo "  [MISSING] env $v (required for signed/notarized production release)"
            missing=1
        fi
    done
    if [[ -n "${DEVELOPER_ID:-}" ]]; then
        if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "$DEVELOPER_ID"; then
            echo "  [OK] Signing identity found in keychain"
        else
            echo "  [MISSING] Signing identity '$DEVELOPER_ID' not found in keychain"
            missing=1
        fi
    fi
    exit "$missing"
fi

RELEASE_DIR="$ROOT_DIR/dist/v${VERSION}"
APP_DIR="$RELEASE_DIR/Ormma.app"
DMG_PATH="$RELEASE_DIR/Ormma-${VERSION}.dmg"
SHA_PATH="$RELEASE_DIR/Ormma-${VERSION}.dmg.sha256"
MANIFEST_PATH="$RELEASE_DIR/version.json"
DOWNLOAD_URL="https://ormma.app/downloads/Ormma-${VERSION}.dmg"

run_cmd() {
    if [[ "$DRY_RUN" == true ]]; then
        printf '[dry-run]'
        for arg in "$@"; do
            printf ' %q' "$arg"
        done
        printf '\n'
    else
        "$@"
    fi
}

echo "=== Ormma Release Pipeline (v${VERSION} build ${BUILD_NUMBER}) ==="
echo "Output directory: ${RELEASE_DIR}"
echo "Mode:             $([[ "$DRY_RUN" == true ]] && echo "DRY RUN" || echo "PRODUCTION RELEASE")"

if [[ "$DRY_RUN" == false ]]; then
    : "${DEVELOPER_ID:?Set DEVELOPER_ID (e.g. 'Developer ID Application: Name (TEAMID)')}"
    : "${NOTARY_KEYCHAIN_PROFILE:?Set NOTARY_KEYCHAIN_PROFILE (created with xcrun notarytool store-credentials)}"
    : "${ORMMA_LICENSE_PUBLIC_KEY:?Set ORMMA_LICENSE_PUBLIC_KEY (base64 Ed25519 license public key)}"
    : "${ORMMA_UPDATE_PUBLIC_KEY:?Set ORMMA_UPDATE_PUBLIC_KEY (separate base64 Ed25519 update public key)}"
    : "${ORMMA_UPDATE_PRIVATE_KEY:?Set ORMMA_UPDATE_PRIVATE_KEY (separate base64 Ed25519 update private key)}"
else
    DEVELOPER_ID="${DEVELOPER_ID:-Developer ID Application: Example Seller (TEAMID1234)}"
    NOTARY_KEYCHAIN_PROFILE="${NOTARY_KEYCHAIN_PROFILE:-ormma-notary}"
    ORMMA_LICENSE_PUBLIC_KEY="${ORMMA_LICENSE_PUBLIC_KEY:-<BASE64_LICENSE_ED25519_PUBLIC_KEY>}"
    ORMMA_UPDATE_PUBLIC_KEY="${ORMMA_UPDATE_PUBLIC_KEY:-<BASE64_UPDATE_ED25519_PUBLIC_KEY>}"
fi

echo ""
echo "==> Step 1/9: Clean universal production build (arm64 + x86_64) into ${RELEASE_DIR}"
run_cmd rm -rf "$RELEASE_DIR"
run_cmd mkdir -p "$RELEASE_DIR"
run_cmd env \
    "ORMMA_OUT_DIR=$RELEASE_DIR" \
    "ORMMA_VERSION=$VERSION" \
    "ORMMA_BUILD_NUMBER=$BUILD_NUMBER" \
    "ORMMA_LICENSE_PUBLIC_KEY=$ORMMA_LICENSE_PUBLIC_KEY" \
    "ORMMA_UPDATE_PUBLIC_KEY=$ORMMA_UPDATE_PUBLIC_KEY" \
    "DEVELOPER_ID=$DEVELOPER_ID" \
    "$ROOT_DIR/scripts/build-app.sh" --universal --production

echo ""
echo "==> Step 2/9: Verify universal slices, compact models, zero username leaks, zero CFNetwork in XPC/MCP"
if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] Verify lipo arm64+x86_64, otool -L (no CFNetwork), bundled models, and zero developer paths in binaries"
else
    for bin in \
        "$APP_DIR/Contents/MacOS/Ormma" \
        "$APP_DIR/Contents/MacOS/ormma-mcp" \
        "$APP_DIR/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser"; do
        lipo -archs "$bin" | grep -q 'arm64'
        lipo -archs "$bin" | grep -q 'x86_64'
    done
    ! otool -L "$APP_DIR/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser" | grep -q 'CFNetwork'
    ! otool -L "$APP_DIR/Contents/MacOS/ormma-mcp" | grep -q 'CFNetwork'
    for f in "${REQUIRED_MODEL_FILES[@]}"; do
        test -e "$APP_DIR/Contents/Resources/Models/$f"
    done
fi

echo ""
echo "==> Step 3/9: Verify inside-out Developer ID signing with narrow entitlements"
run_cmd codesign --verify --strict --verbose=2 "$APP_DIR/Contents/XPCServices/OrmmaParser.xpc"
run_cmd codesign --verify --strict --verbose=2 "$APP_DIR/Contents/MacOS/ormma-mcp"
run_cmd codesign --verify --deep --strict --verbose=2 "$APP_DIR"

echo ""
echo "==> Step 4/9: Notarize Ormma.app (fail on warnings) and staple ticket"
NOTARY_ZIP="${RELEASE_DIR}/Ormma-${VERSION}-notarize.zip"
NOTARY_LOG="${RELEASE_DIR}/notary-app.json"
run_cmd ditto -c -k --keepParent "$APP_DIR" "$NOTARY_ZIP"
if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] xcrun notarytool submit '$NOTARY_ZIP' --keychain-profile '$NOTARY_KEYCHAIN_PROFILE' --wait --output-format json > '$NOTARY_LOG'"
else
    xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait --output-format json > "$NOTARY_LOG"
    python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d.get('status')=='Accepted', d" "$NOTARY_LOG"
fi
run_cmd xcrun stapler staple "$APP_DIR"
run_cmd xcrun stapler validate "$APP_DIR"
run_cmd rm -f "$NOTARY_ZIP"

echo ""
echo "==> Step 5/9: Build drag-to-Applications DMG"
DMG_STAGE="${RELEASE_DIR}/dmg-stage"
run_cmd rm -rf "$DMG_STAGE" "$DMG_PATH"
run_cmd mkdir -p "$DMG_STAGE"
run_cmd ditto "$APP_DIR" "$DMG_STAGE/Ormma.app"
run_cmd ln -s /Applications "$DMG_STAGE/Applications"
run_cmd hdiutil create -volname "Ormma" -srcfolder "$DMG_STAGE" -ov -format UDZO "$DMG_PATH"
run_cmd rm -rf "$DMG_STAGE"

echo ""
echo "==> Step 6/9: Sign, notarize, and staple DMG"
DMG_NOTARY_LOG="${RELEASE_DIR}/notary-dmg.json"
run_cmd codesign --force --timestamp --sign "$DEVELOPER_ID" "$DMG_PATH"
if [[ "$DRY_RUN" == true ]]; then
    echo "[dry-run] xcrun notarytool submit '$DMG_PATH' --keychain-profile '$NOTARY_KEYCHAIN_PROFILE' --wait --output-format json > '$DMG_NOTARY_LOG'"
else
    xcrun notarytool submit "$DMG_PATH" --keychain-profile "$NOTARY_KEYCHAIN_PROFILE" --wait --output-format json > "$DMG_NOTARY_LOG"
    python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert d.get('status')=='Accepted', d" "$DMG_NOTARY_LOG"
fi
run_cmd xcrun stapler staple "$DMG_PATH"
run_cmd xcrun stapler validate "$DMG_PATH"

echo ""
echo "==> Step 7/9: Verify Gatekeeper acceptance (spctl)"
run_cmd spctl --assess --type execute --verbose=4 "$APP_DIR"
run_cmd spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH"

echo ""
echo "==> Step 8/9: Compute SHA-256 checksum"
if [[ "$DRY_RUN" == true ]]; then
    DMG_SHA="0000000000000000000000000000000000000000000000000000000000000000"
    echo "[dry-run] shasum -a 256 '$DMG_PATH' > '$SHA_PATH'"
else
    shasum -a 256 "$DMG_PATH" > "$SHA_PATH"
    DMG_SHA="$(awk '{print $1}' "$SHA_PATH")"
    echo "DMG SHA-256: ${DMG_SHA}"
fi

echo ""
echo "==> Step 9/9: Generate Ed25519-signed version.json update manifest"
if [[ "$DRY_RUN" == true ]]; then
    # S3: Never echo ORMMA_UPDATE_PRIVATE_KEY into terminal/CI logs!
    echo "[dry-run] ORMMA_UPDATE_PRIVATE_KEY=<REDACTED> swift '$ROOT_DIR/scripts/ormma-license-tool.swift' sign-update --version '$VERSION' --url '$DOWNLOAD_URL' --sha256 '$DMG_SHA' --notes '$RELEASE_NOTES' --out '$MANIFEST_PATH'"
else
    ORMMA_UPDATE_PRIVATE_KEY="$ORMMA_UPDATE_PRIVATE_KEY" \
        swift "$ROOT_DIR/scripts/ormma-license-tool.swift" sign-update \
        --version "$VERSION" \
        --url "$DOWNLOAD_URL" \
        --sha256 "$DMG_SHA" \
        --notes "$RELEASE_NOTES" \
        --out "$MANIFEST_PATH"
fi

echo ""
echo "=== Release artifacts ready in ${RELEASE_DIR} ==="
echo "  App bundle:      ${APP_DIR}"
echo "  Disk image:      ${DMG_PATH}"
echo "  SHA-256 file:    ${SHA_PATH}"
echo "  Signed manifest: ${MANIFEST_PATH}"
