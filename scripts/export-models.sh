#!/usr/bin/env bash
# Builds the Core ML models from the original Hugging Face models. Most people should use
# scripts/fetch-models.sh instead. Run this only if you want to produce the models yourself.
#
#   scripts/export-models.sh              create .venv, install pinned packages, export, write Models/manifest.json
#   scripts/export-models.sh --dry-run    print what would happen and change nothing
#   scripts/export-models.sh --qa-model minilm|xlmr|both    passed through (default xlmr)
#
# Needs Python 3.10 to 3.12, the network (about 1 GB from
# Hugging Face, plus the pinned packages from PyPI) and several GB of free disk. It writes only Models/ (including Models/manifest.json,
# which is tracked in git, so the file will show as modified) and .venv/ and a staging directory (git-ignored).
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VENV_DIR="$ROOT_DIR/.venv"
REQUIREMENTS="$ROOT_DIR/scripts/requirements-models.txt"
EXPORT_PY="$ROOT_DIR/scripts/export-coreml-models.py"
STAGE_DIR="${ORMMA_MODEL_STAGE_DIR:-${TMPDIR:-/tmp}/ormma-coreml-stage-v4}"

DRY_RUN=false
EXPORT_ARGS=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY_RUN=true; shift ;;
        -h | --help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        --qa-model) EXPORT_ARGS+=("$1" "${2:?--qa-model needs a value}"); shift 2 ;;
        *) echo "Unknown option: $1" >&2; exit 2 ;;
    esac
done

# Pick a Python the pinned packages support.
PYTHON=""
for candidate in python3.12 python3.11 python3.10; do
    if command -v "$candidate" >/dev/null 2>&1; then PYTHON="$(command -v "$candidate")"; break; fi
done

if [[ "$DRY_RUN" == true ]]; then
    echo "Dry run. Nothing will be changed."
    echo "  python:        ${PYTHON:-NOT FOUND (install Python 3.10 to 3.12)}"
    echo "  virtualenv:    $VENV_DIR ($([[ -d "$VENV_DIR" ]] && echo "exists, would be reused" || echo "would be created"))"
    echo "  would run:     $VENV_DIR/bin/pip install -r $REQUIREMENTS"
    echo "  packages:"
    grep -vE '^\s*(#|$)' "$REQUIREMENTS" | sed 's/^/    /'
    echo "  would run:     $VENV_DIR/bin/python -I $EXPORT_PY ${EXPORT_ARGS[*]:-}"
    echo "  stage dir:     $STAGE_DIR"
    echo "  would write:   $ROOT_DIR/Models/ (model files and manifest.json)"
    echo "  would touch no other tracked file."
    exit 0
fi

[[ -n "$PYTHON" ]] || { echo "ERROR: need python3.10, python3.11 or python3.12 on PATH." >&2; exit 1; }

if [[ ! -d "$VENV_DIR" ]]; then
    echo "==> Creating $VENV_DIR with $PYTHON"
    "$PYTHON" -m venv "$VENV_DIR"
fi
echo "==> Installing pinned packages from scripts/requirements-models.txt"
"$VENV_DIR/bin/pip" install --quiet --upgrade pip
"$VENV_DIR/bin/pip" install --quiet -r "$REQUIREMENTS"

echo "==> Exporting models (this downloads about 1 GB and takes a while)"
ORMMA_MODEL_STAGE_DIR="$STAGE_DIR" "$VENV_DIR/bin/python" -I "$EXPORT_PY" ${EXPORT_ARGS[@]+"${EXPORT_ARGS[@]}"}

echo "==> Verifying Models/ against the new manifest"
# shellcheck source=lib/verify-models.sh
source "$ROOT_DIR/scripts/lib/verify-models.sh"
verify_models_dir "$ROOT_DIR/Models"
echo "==> Done. Models/manifest.json was rewritten; it is tracked in git, so 'git status' will show it as modified."
