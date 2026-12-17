#!/usr/bin/env bash
# Zips the current Models/ directory so it can be attached to a GitHub release.
#
#   scripts/package-models.sh [output.zip]      default: dist/ormma-models-<digest>.zip
#
# Checks Models/ against Models/manifest.json first, adds THIRD_PARTY_NOTICES.md to the zip, then prints the zip's SHA-256
# and the two places to update.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
MODELS_DIR="$ROOT_DIR/Models"
# shellcheck source=lib/verify-models.sh
source "$ROOT_DIR/scripts/lib/verify-models.sh"

echo "==> Verifying Models/ before packaging"
verify_models_dir "$MODELS_DIR" || { echo "ERROR: fix Models/ first (scripts/fetch-models.sh or scripts/export-models.sh)." >&2; exit 1; }

DIGEST="$(plutil -extract bundle_digest raw -o - "$MODELS_DIR/manifest.json" 2>/dev/null || echo unknown)"
OUT="${1:-$ROOT_DIR/dist/ormma-models-${DIGEST}.zip}"
mkdir -p "$(dirname "$OUT")"
OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
rm -f "$OUT"

# Only what the manifest covers, plus the manifest itself. Anything else in Models/ (scratch files) stays out.
echo "==> Writing $OUT"
cd "$MODELS_DIR"
ITEMS=(manifest.json spm_vocab.bin)
for f in OrmmaBiEncoder.emb4 OrmmaQAReader.emb4 qa_vocab.txt; do
    [[ -f "$f" ]] && ITEMS+=("$f")
done
for d in OrmmaBiEncoder.mlmodelc OrmmaQAReader.mlmodelc; do
    [[ -d "$d" ]] && ITEMS+=("$d")
done
zip -q -r -X "$OUT" "${ITEMS[@]}"
# THIRD_PARTY_NOTICES.md goes in too: the zip redistributes converted weights. It is not listed in manifest.json,
# and the verifier only checks files the manifest lists. -j puts it at the top level of the zip.
zip -q -X -j "$OUT" "$ROOT_DIR/THIRD_PARTY_NOTICES.md"

SHA="$(shasum -a 256 "$OUT" | cut -d' ' -f1)"
SIZE="$(du -h "$OUT" | cut -f1)"
cat <<MSG

Zip:     $OUT ($SIZE)
SHA-256: $SHA

Next steps (maintainer):
  1. Attach the zip to a GitHub release on ravisankar-r/ormma.
  2. In scripts/fetch-models.sh set:
       RELEASE_TAG="<the release tag>"
       ASSET_NAME="$(basename "$OUT")"
       MODELS_ZIP_SHA256="$SHA"
  3. Commit scripts/fetch-models.sh.

When you publish a new models zip, update these three values (RELEASE_TAG, ASSET_NAME, MODELS_ZIP_SHA256).
MSG
