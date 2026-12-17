# Changelog

All notable changes to Ormma are documented in this file.

## [Unreleased]

### Added
- GitHub Actions CI on Apple Silicon (`.github/workflows/ci.yml`), a bundle-layout check in `build-app.sh`, `ORMMA_BUNDLE_ID` and `ORMMA_ALLOW_NO_MODELS` build options, and an Uninstall section in the README.
- `ormma`, a command-line tool on the same index as the app: `add`, `remove`, `share`, `list`, `reindex`, `search`, `ask` and `mcp-config` for Claude Code, Cursor and Claude Desktop. Every command takes `--db`; most take `--json`. A file that cannot be parsed is skipped with a reason. `ormma` is also copied into `Ormma.app/Contents/Helpers/`.
- A write lock (`index.sqlite.lock`). The app holds it while it runs. `ormma add`, `remove`, `share` and `reindex` refuse to write while the app, or another `ormma` command, holds it (exit code 3, nothing changed). Reading commands are unaffected.
- `scripts/fetch-models.sh` (download the prebuilt models from the GitHub release, or `--from` a local zip, with a pinned zip SHA-256 and a per-file check against the manifest), `scripts/export-models.sh` (virtualenv with pinned packages, `--dry-run`), `scripts/package-models.sh` (zip `Models/` for a release) and `scripts/requirements-models.txt` (versions untested).
- A new README, and `docs/architecture.md`.
- Connect any local model server: Ollama or any OpenAI-compatible server (LM Studio, llama.cpp `llama-server`, Jan, MLX-LM, vLLM). The OpenAI-compatible client asks for `json_schema` output, retries once with `json_object`, then with none, and remembers which worked. A base URL may end in `/v1`.
- Optional API key for the model server, stored in the Keychain.
- Settings, "Local model (optional)": Off/On switch, a Detect button (loopback ports 11434, 1234, 8080, 1337, 8000, 300 ms each), manual entry, a Test button (time to first token, total time, structured JSON), and model suggestions. `docs/local-models.md` has the same guidance.
- "Allow a model server on my local network" (off by default): permits private addresses only. Public addresses and host names that resolve to public addresses are always refused.
- `ormma-eval ask` and `ormma-eval devset` accept `--generator openai --endpoint <url> --model <name>`.

### Fixed
- The app bundle's main executable was the CLI on case-insensitive volumes. The CLI now lives in `Contents/Helpers/ormma`.
- `ormma-mcp` no longer lets Core ML's diagnostics (a line starting `E5RT encountered an STL exception`) reach stdout, where it could break strict MCP clients. Standard output is now reserved for protocol output; stray library output goes to stderr. The same applies to `ormma --json`.
- Leftovers from the clean-up run: the `export-coreml-models.py` docstring now names the real default reader (`xlmr`), the `Theme.swift` comment no longer mentions licence keys, and internal finding codes are gone from test messages.

### Changed
- Model integrity hashes moved out of Swift source into `Models/manifest.json` (`files` and `bundle_digest`). `ModelIntegrity.swift` now only reads that manifest. The export script no longer edits any Swift file. `bundle_digest` is unchanged (`6ebe6685b38c7c05`), so existing indexes and caches stay valid. `scripts/build-app.sh` verifies the models before building and again after bundling, and fails if `Models/` is missing.
- The app's SwiftPM product is now `OrmmaApp` (the bundled executable is still `Ormma`), because `Ormma` and `ormma` would collide on a case-insensitive disk.
- Ormma is now open source under the MIT licence. There is no paid tier, licence key, trial limit or update service.
- The only network traffic the app can produce is to a local model server on loopback, if you enable one.
- Removed the licence, update-check and website code, and the release and notarisation tooling. `scripts/build-app.sh` builds an ad-hoc signed app with no Apple developer account.

## [1.0.0] — 2026-12-10

### Highlights
- **Private on-device answer engine for macOS 15+** (Universal Apple Silicon + Intel binary).
- **Multi-format local indexing**: Markdown & plain text (`.md`, `.txt`), PDFs with on-device Vision OCR, saved web pages (`.html`, `.webarchive`), emails (`.eml`, `.emlx`), subtitle transcripts (`.vtt`, `.srt`), and rich documents (`.rtf`, `.rtfd`, `.docx`).
- **Inline clickable citations & live Source Inspector**: Click `[1]`, `[2]` or press `⌘1–⌘4` to inspect the exact passage, jump to the PDF page, or open the original file (`⌘O`).
- **Honest abstention**: Refuses to guess when indexed files do not support an answer, using structural item-scoping and answer-shape verification.
- **Encrypted local index (schema v4)**: AES-256-GCM at rest with atomic `0600` local key + key-canary verification, streaming zlib decompression, and HMAC-SHA256 blind-indexed SQLite FTS5 with native in-FTS5 scope filtering.
- **Sandboxed XPC parsing (`OrmmaParser.xpc`)**: App-Sandboxed, zero-network, zero-filesystem parser helper with fail-closed error handling, hardened HTML/CSS hidden-text stripping, PDF invisible-text filtering, and ZIP-bomb guards.
- **Governed MCP server (`ormma-mcp`)**: Read-only stdio MCP server for Claude Desktop, Cursor, and Claude Code with per-folder opt-in (off by default), one-click config installer with `.bak` backups, session-scoped `read_passage`, prompt-injection filtering, and atomic POSIX `O_APPEND` audit logging.
- **Optional loopback-only local LLM synthesis (Ollama)**: Strictly restricted to `127.0.0.1` / `localhost` / `::1`, fail-closed `/api/show` locality check, verbatim quote-bound claim verification, and clean abstention handling.
