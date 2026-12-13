# Changelog

All notable changes to Ormma are documented in this file.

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
- **Offline Ed25519 perpetual licensing**: 250-file offline trial with one-time perpetual license activation (`.ormmalicense` drag-and-drop or paste key) and zero phone-home checks.
- **Strictly manual update check**: `Help → Check for Updates…` checks `ormma.app/version.json` only when clicked.
