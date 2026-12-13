# Ormma

**A private, local answer engine for your Mac's files.**

Ormma indexes the folders you choose entirely on your Mac, covering Markdown and plain-text notes, PDFs (with on-device Vision OCR), saved web articles (`.html`, `.webarchive`), emails (`.eml`, `.emlx`), subtitle transcripts (`.vtt`, `.srt`), and rich documents (`.rtf`, `.rtfd`, `.docx`). It answers questions with inline one-click citations, and when your files don't support an answer, it says so instead of guessing.

- **Offline by default**: Ormma makes no background network calls, requires no account, and collects no telemetry. Optional local LLM phrasing (Ollama) is locked strictly to loopback (`127.0.0.1` / `localhost` / `::1`) with redirects and proxies disabled, and verifies model locality via `/api/show` before sending any passage. The only other network call is a strictly user-initiated `Help → Check for Updates…` check.
- **Encrypted local index**: Extracted text, metadata, and history are encrypted at rest with AES-256-GCM using a local `0600` key file excluded from Time Machine backups, paired with a blind-indexed (HMAC-SHA256) contentless SQLite FTS5 index.
- **Sandboxed parsing**: Untrusted formats are parsed inside a dedicated App-Sandboxed XPC service (`OrmmaParser.xpc`) with no network or filesystem entitlements, reading only an already-opened read-only `FileHandle`.
- **Governed MCP server (`ormma-mcp`)**: Opt-in per-folder sharing (**off by default**), read-only SQLite access, session-scoped `read_passage`, prompt-injection filtering, relative-only paths, and a local JSONL audit log. *(Note: when you opt in to share a folder with a cloud assistant like Claude Desktop or Cursor, passages that assistant requests are sent to its provider under that provider's terms; Ormma itself still makes no background network calls.)*
- **One-time purchase, offline license**: Perpetual Ed25519 license verified locally, without an account, subscription, or license server.

---

## Requirements

- **macOS 15.0 (Sequoia) or later**
- **Universal Binary**: Native Apple Silicon (`arm64`) and Intel (`x86_64`)

---

## Build & Run

```bash
# Run unit, security, grounding, privacy, and MCP tests
swift test

# Run the offline grounding & retrieval benchmark
swift run ormma-eval

# Build a universal (arm64 + x86_64) Ormma.app bundle + drag-to-Applications DMG
chmod +x scripts/build-app.sh
./scripts/build-app.sh --universal --dmg

# Launch Ormma
open dist/Ormma.app
```

---

## Sharing with Claude Desktop, Cursor, or Claude Code via MCP

1. Open **Ormma → Settings (`⌘,`) → AI Assistants**.
2. Enable sharing for the specific folders you want to expose (**off by default**).
3. Click **Install for Claude Desktop** or **Install for Cursor** (creates a `.bak` backup before updating), or copy the command for **Claude Code**.
4. Inspect every assistant request in **Recent MCP Access Log**.

```json
{
  "mcpServers": {
    "ormma": {
      "command": "/Applications/Ormma.app/Contents/MacOS/ormma-mcp",
      "args": ["--db", "/Users/<you>/Library/Application Support/Ormma/index.sqlite"]
    }
  }
}
```

### Exposed MCP Tools (Read-Only)
- `ask_library`: Plain-language grounded answer with citations (`relative_path`, `locator`, `quote`) or explicit `found: false`.
- `search_passages`: Hybrid blind-FTS5 and on-device semantic search returning ranked passages and session `chunk_id`s.
- `read_passage`: Expanded surrounding context around a `chunk_id` returned earlier in the same session.
- `list_sources`: Shared folders, shared document counts, and index freshness (never reveals unshared folders).

---

## Architecture

- `Sources/OrmmaReadCore`: Read-side library shared by `Ormma.app` and `ormma-mcp` (AES-256-GCM + HMAC-blind FTS5 SQLite WAL store, int8 quantized on-device vector search, `NaturalLanguage` multilingual tokenization and token-level semantic reranking, structural item-scoped `AnswerEngine`, `PromptInjectionGuard`, `OrmmaMCPHandler`, `MCPAuditLog`, and offline Ed25519 `LicenseManager`).
- `Sources/OrmmaCore`: Indexing and parsing library (`DocumentParser` for `.md`, `.txt`, `.pdf`, `.html`, `.webarchive`, `.eml`, `.emlx`, `.vtt`, `.srt`, `.rtf`, `.rtfd`, `.docx`; `LibraryIndexer`; persisted-event-ID `FolderWatcher`; and loopback-only `LocalLLMClient`).
- `Sources/OrmmaParser`: Sandboxed XPC helper (`OrmmaParser.xpc`) with no network or filesystem entitlements.
- `Sources/OrmmaMCP`: Thin read-only stdio MCP server (`ormma-mcp`) linking only `OrmmaReadCore`.
- `Sources/OrmmaApp`: Native SwiftUI + AppKit 3-pane macOS app with Light/Dark palettes, New York serif answer prose, inline clickable citations, live `PDFKit` Source Inspector, and keyboard shortcuts (`⌘K`, `⌘N`, `⌘I`, `⌘O`, `⌘R`, `⌘⇧C`, `⌘1–⌘4`).

---

## Documentation

- [Privacy Policy](PRIVACY.md)
- [Security & Verification Guide](SECURITY.md)
- [Changelog](CHANGELOG.md)
- [License & Terms](TERMS.md)
