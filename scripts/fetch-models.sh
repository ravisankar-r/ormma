#!/usr/bin/env bash
# Downloads the prebuilt Core ML models into Models/ and verifies them.
#
#   scripts/fetch-models.sh                       download from the GitHub release
#   scripts/fetch-models.sh --from <models.zip>   use a zip you already have (offline; also for testing)
#       [--sha256 <hex>]                          with --from: also check the zip against this SHA-256
#
# The zip is made by scripts/package-models.sh. Its SHA-256 is pinned below.
# Every file is then checked against the manifest.json inside the zip. Nothing is installed if a check fails.
set -euo pipefail

# ---- Release that holds the prebuilt models, and the zip's pinned SHA-256. ----
REPO="ravisankar-r/ormma"
RELEASE_TAG="models-v1"
ASSET_NAME="ormma-models-6ebe6685b38c7c05.zip"
MODELS_ZIP_SHA256="bc5ac07d1a6c6fb3b5eceb9239ab6a90e3d1c4b532734b67fe4a37d1d5919a7b"
# ----------------------------------------------------------------------------------------------------------------------
RELEASE_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}/${ASSET_NAME}"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/Models"
# shellcheck source=lib/verify-models.sh
source "$ROOT_DIR/scripts/lib/verify-models.sh"

FROM_ZIP=""
EXPECTED_SHA=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --from) FROM_ZIP="${2:?--from needs a path}"; shift 2 ;;
        --sha256) EXPECTED_SHA="${2:?--sha256 needs a value}"; shift 2 ;;
        -h | --help) sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ormma-fetch-models.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

if [[ -n "$FROM_ZIP" ]]; then
    [[ -f "$FROM_ZIP" ]] || { echo "No such file: $FROM_ZIP" >&2; exit 1; }
    ZIP="$FROM_ZIP"
    if [[ -z "$EXPECTED_SHA" ]]; then
        EXPECTED_SHA="$MODELS_ZIP_SHA256"
    fi
else
    EXPECTED_SHA="$MODELS_ZIP_SHA256"
    ZIP="$WORK_DIR/models.zip"
    echo "==> Downloading $RELEASE_URL"
    curl --fail --location --proto '=https' --tlsv1.2 --output "$ZIP" "$RELEASE_URL"
fi

ACTUAL_SHA="$(shasum -a 256 "$ZIP" | cut -d' ' -f1)"
if [[ -n "$EXPECTED_SHA" ]]; then
    if [[ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]]; then
        echo "ERROR: the zip's SHA-256 is $ACTUAL_SHA" >&2
        echo "       expected             $EXPECTED_SHA" >&2
        exit 1
    fi
    echo "==> Zip SHA-256 matches: $ACTUAL_SHA"
else
    echo "==> Zip SHA-256 is $ACTUAL_SHA (not checked: no pinned value and no --sha256 given)"
fi

echo "==> Checking the zip's file names"
if unzip -Z1 "$ZIP" | grep -qE '(^/|(^|/)\.\.(/|$))'; then
    echo "ERROR: the zip contains absolute or parent-directory paths. Refusing to unpack it." >&2
    exit 1
fi

STAGE="$WORK_DIR/unpacked"
mkdir -p "$STAGE"
echo "==> Unpacking"
unzip -q "$ZIP" -d "$STAGE"

echo "==> Verifying every file against the zip's manifest.json"
if ! verify_models_dir "$STAGE"; then
    echo "ERROR: integrity check failed. Models/ was not changed." >&2
    exit 1
fi

echo "==> Installing into $MODELS_DIR"
mkdir -p "$MODELS_DIR"
for item in "$STAGE"/* "$STAGE"/.[!.]*; do
    [[ -e "$item" ]] || continue
    name="$(basename "$item")"
    # The notices file ships in the zip for people who unpack it by hand. The repo already has its own copy.
    [[ "$name" == "THIRD_PARTY_NOTICES.md" ]] && continue
    rm -rf "${MODELS_DIR:?}/$name"
    mv "$item" "$MODELS_DIR/$name"
done

echo "==> Re-checking the installed copy"
verify_models_dir "$MODELS_DIR"
echo "==> Done. Models are in $MODELS_DIR"
