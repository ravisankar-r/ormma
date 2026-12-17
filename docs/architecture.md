# Architecture

A short tour of how Ormma is built. The [README](../README.md) has the commands.

## The pipeline

```
files on disk
   |  parse + chunk          OrmmaCore (DocumentParser); in the app, OrmmaParser.xpc does the parsing
   v
passages: text + file + page/line locator
   |  embed + tokenise       OrmmaReadCore (Core ML models, NaturalLanguage)
   v
encrypted SQLite index       OrmmaReadCore (Database, CryptoStore)
   |  hybrid search          HybridSearch: keyword (FTS5) + vector, fused, re-ranked
   v
top passages
   |  answer step            AnswerEngine: extractive reader, checks, optional local model
   v
verified quote  ->  answer with citations, or "not found"
   |
   +--> app (OrmmaApp)    +--> ormma (OrmmaCLI)    +--> ormma-mcp (OrmmaMCP), for coding agents
```

## Module map

Each folder under `Sources/` is one SwiftPM target. Arrows point at what a target depends on.

| Target | Product | What it does |
|---|---|---|
| `OrmmaReadCore` | library | Everything needed to read and query an index. No AppKit, PDFKit, Vision or networking. Database, encryption, embeddings, search, answers, MCP handler. |
| `OrmmaCore` | library | Everything needed to write an index. Parsers for every file type, the folder indexer, the folder watcher. Depends on `OrmmaReadCore` and `COrmmaObjCBridge`. |
| `OrmmaLLM` | library | Clients for local model servers (Ollama, OpenAI-compatible) and the optional Apple Foundation Models generator. The only target that makes network requests. Depends on `OrmmaReadCore`. |
| `OrmmaApp` | `OrmmaApp` (bundled as `Ormma`) | The SwiftUI app. Depends on `OrmmaCore` and `OrmmaLLM`. |
| `OrmmaCLI` | `ormma` | The command-line tool. Depends on `OrmmaCore` and `OrmmaLLM`. |
| `OrmmaMCP` | `ormma-mcp` | The stdio MCP server. Depends only on `OrmmaReadCore`. |
| `OrmmaParser` | `OrmmaParser` | The sandboxed XPC helper that parses untrusted files for the app. Depends only on `OrmmaCore`. |
| `OrmmaEval`, `OrmmaEvalKit` | `ormma-eval` | The evaluation tool and its scoring code. |
| `OrmmaStress` | `ormma-stress` | A stress harness for indexing and querying. |
| `COrmmaObjCBridge` | none | A tiny Objective-C shim that turns Objective-C exceptions from PDFKit and Vision into Swift errors. |

The split keeps risk where it belongs. `ormma-mcp` and `OrmmaParser` link no network framework, and `scripts/build-app.sh` checks that. Only `OrmmaLLM` can open a connection, and only to a server on your own machine (or private network, if you allow it).

## Key files

`OrmmaReadCore`
- `Database.swift`: the SQLite store (`OrmmaDatabase`, an actor). Schema, migrations, folders, documents, chunks, FTS, vectors, history.
- `CryptoStore.swift`: the per-install key (`.index.sqlite.key`, a hidden file), AES-256-GCM, and the keyed hashes used for blind search.
- `IndexWriteLock.swift`: the lock that keeps the app and `ormma` from writing at the same time.
- `Embedder.swift`, `NeuralModels.swift`, `SentencePieceTokenizer.swift`, `WordPieceTokenizer.swift`: the Core ML bi-encoder and reader, their tokenisers, and the built-in fallback.
- `ModelIntegrity.swift`: reads `Models/manifest.json`.
- `HybridSearch.swift`: keyword and vector search, fusion, re-ranking.
- `AnswerEngine.swift`: question analysis, the reader, answer checks, quote verification, the optional generator.
- `MCPServer.swift`, `MCPAuditLog.swift`, `PromptInjectionGuard.swift`: the MCP handler, its audit log and the filter for passages that read like instructions.
- `LocalEndpointPolicy.swift`: which addresses a model server may have.

`OrmmaCore`
- `DocumentParser.swift`, `StructuredFormatParsers.swift`, `SafeZipArchive.swift`: parsers, chunking, hidden-text removal, OCR, zip limits.
- `Indexer.swift`: walks a folder, skips what it should, parses, embeds and stores. Records a status and reason for every file.
- `FolderWatcher.swift`: re-indexes changed files in the app (FSEvents).

## Stages in more detail

**Parse and chunk.** A file is identified by extension. Its parser returns text and a list of passages, each with a locator (page, line range or heading). The parser limits time per file and rejects oversized or malformed input. Web pages lose hidden text. PDFs lose invisible text. Pages with little text go through Vision OCR (at most 40 pages per PDF). Images go through Vision OCR. The indexer skips hidden files, large files (over 30 MB), and symlinks that leave the folder, and records why. In the app, formats that come from untrusted sources are parsed in `OrmmaParser.xpc`, which has the App Sandbox and no network entitlement. If the helper fails, the app does not fall back to parsing in its own process. `ormma` parses in its own process.

**Store.** Text, titles, authors, paths and history are encrypted per row with AES-256-GCM. The keyword index is a contentless FTS5 table that holds keyed HMAC-SHA256 tokens instead of words. Embeddings are stored as int8 vectors with a scale. SQLite runs in WAL mode. The key lives in a file next to the index. The README explains what that does and does not protect.

**Search.** A query is turned into keyword terms and into a 384-dimension vector. Both searches return ranked passages. The rankings are fused with reciprocal rank fusion (k = 40). The top candidates (up to 12) are re-ranked by comparing token vectors (MaxSim). Folder and kind filters apply inside the query. The MCP server adds a filter so only shared folders are searched.

**Answer.** `AnswerEngine` analyses the question (what kind of answer it needs: a date, an amount, a person, a reason), searches, and gives the top passages to the reader. The reader is an extractive question-answering model. It marks a span in a passage, or says there is none. Rules then check the span: the right kind of value, the right subject, the right period, and no near-miss. The answer is shown with the verbatim sentence it came from. If no span passes, the result is "not found", with the closest passages marked as unverified. When a local model is switched on, it writes the answer from the passages. Each claim in it must cite a passage and quote a verbatim span from it, and the claim must pass fact and item-scope checks before it is shown.

**MCP.** `ormma-mcp` reads newline-delimited JSON-RPC from stdin. It opens the index read-only. It builds the same `AnswerEngine` without a generator. Four tools: `search_passages`, `ask_library`, `read_passage`, `list_sources`. Only folders marked shared are visible. Paths are relative to the shared folder. `read_passage` only accepts passages returned earlier in the same session. Passages that look like prompt injection are left out. Each call appends an encrypted line to `mcp-audit.jsonl`.

## Who writes the index

The app, `ormma add`, `remove`, `share` and `reindex` write. `ormma search`, `ask`, `list`, `mcp-config`, `ormma-mcp` and `ormma-eval ask` only read. A writer takes an exclusive `flock` on `index.sqlite.lock` first. The app holds it as long as it runs. A second writer gets "in use" and exits without changing anything. The kernel releases the lock when its holder exits, so a crash cannot leave it stuck. SQLite's own locking still protects the file.

## Models

Two Core ML models and one vocabulary, about 260 MB, in `Models/` (not in git). `Models/manifest.json` lists every file with its SHA-256. The app, `scripts/build-app.sh`, `scripts/fetch-models.sh` and `scripts/package-models.sh` check files against it. The first 16 hex digits of a hash over the sorted table (`bundle_digest`) go into the embedding model id. If a model file changes, the id changes and indexes are re-embedded.

See also: [local-models.md](local-models.md), [eval-ask.md](eval-ask.md), [../SECURITY.md](../SECURITY.md).
