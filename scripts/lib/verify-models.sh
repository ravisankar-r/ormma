#!/usr/bin/env bash
# Shared helper, sourced by other scripts. Needs only tools that ship with macOS (plutil, shasum, sed).
#
#   verify_models_dir <dir>
#
# Reads <dir>/manifest.json (key "files": relative path -> SHA-256) and checks every listed file.
# Prints one line per problem. Returns 0 only when the manifest is readable and every file matches.

verify_models_dir() {
    local dir="$1" manifest="$1/manifest.json" table line path want got bad=0 count=0
    if [[ ! -f "$manifest" ]]; then
        echo "  missing: $manifest" >&2
        return 1
    fi
    if ! table="$(plutil -extract files json -o - "$manifest" 2>/dev/null)" || [[ -z "$table" ]]; then
        echo "  $manifest has no usable \"files\" table" >&2
        return 1
    fi
    # {"a/b":"<hex>","c":"<hex>"}  ->  one "path hex" pair per line.
    table="$(printf '%s' "$table" | sed -e 's/\\\//\//g' -e 's/^{//' -e 's/}$//' -e 's/","/"\n"/g' | sed -e 's/^"//' -e 's/"$//' -e 's/":"/ /')"
    while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        path="${line% *}"
        want="${line##* }"
        case "$path" in
            /* | *..*) echo "  refused path in manifest: $path" >&2; bad=$((bad + 1)); continue ;;
        esac
        count=$((count + 1))
        if [[ ! -f "$dir/$path" ]]; then
            echo "  missing file: $path" >&2
            bad=$((bad + 1))
            continue
        fi
        got="$(shasum -a 256 "$dir/$path" | cut -d' ' -f1)"
        if [[ "$got" != "$want" ]]; then
            echo "  SHA-256 mismatch: $path" >&2
            bad=$((bad + 1))
        fi
    done <<< "$table"
    if [[ "$count" -eq 0 ]]; then
        echo "  manifest lists no files" >&2
        return 1
    fi
    if [[ "$bad" -ne 0 ]]; then
        echo "  $bad of $count files failed verification" >&2
        return 1
    fi
    echo "  verified $count files against manifest.json"
    return 0
}
