#!/usr/bin/env bash
# Sourced by build-app.sh. Fails if the bundle can hide the app behind the CLI.

check_bundle_layout() {
    local app="$1" exe_name exe cli dups
    # 1. No two paths may be equal once lower-cased (they are the same file on a case-insensitive volume).
    dups="$(find "$app" -print | tr '[:upper:]' '[:lower:]' | sort | uniq -d)"
    if [[ -n "$dups" ]]; then
        echo "ERROR: bundle has paths that differ only by case:" >&2
        echo "$dups" >&2
        return 1
    fi
    # 2. CFBundleExecutable must be the GUI app, not the CLI.
    exe_name="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")"
    exe="$app/Contents/MacOS/$exe_name"
    cli="$app/Contents/Helpers/ormma"
    if [[ ! -f "$exe" ]]; then
        echo "ERROR: CFBundleExecutable '$exe_name' is missing from Contents/MacOS." >&2
        return 1
    fi
    if ! otool -L "$exe" | grep -Eq "SwiftUI|AppKit"; then
        echo "ERROR: Contents/MacOS/$exe_name does not link SwiftUI or AppKit. It is not the GUI app." >&2
        return 1
    fi
    if [[ -f "$cli" ]] && [[ "$(shasum -a 256 < "$exe")" == "$(shasum -a 256 < "$cli")" ]]; then
        echo "ERROR: Contents/MacOS/$exe_name is byte-identical to the CLI." >&2
        return 1
    fi
    return 0
}
