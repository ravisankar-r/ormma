# Ormma Product & Engineering Roadmap

**Last updated:** 2026-12-11  
**Current baseline (v1.0.0 Universal — `arm64` + `x86_64`):**
- **Accuracy (`ormma-eval`, 90 questions):** 91.1% overall (93.3% dev / 86.7% held-out), 90.6% answerable, 3.3% confident-wrong, 7.8% false refusal, 100.0% Exact Locator Accuracy, 100.0% Recall@10, ALL security checks passed.
- **Test suite:** 46/46 unit tests passing.
- **Neural stack:** Split-embedding CoreML FP16 + mmap'd `.emb4` (`intfloat/multilingual-e5-small` + `BAAI/bge-reranker-base`).
- **Performance (2019 Intel Core i9 CPU):** `p50 = 1,792 ms` / `p95 = 4,105 ms`, `6.3 passages/sec` indexing, `~5.3 s` cold model load.
- **Bundle size:** 389 MB Universal `.app` (365 MB bundled neural models).
- **Supported formats:** Notes (`.md`, `.txt`, `.rst`, `.org`), PDFs (`.pdf`), Saved Articles (`.html`, `.webarchive`), Emails (`.eml`, `.emlx`), Transcripts (`.vtt`, `.srt`), Documents & Books (`.docx`, `.rtf`, `.rtfd`, `.epub`), Spreadsheets (`.csv`, `.tsv`, `.xlsx`), Presentations (`.pptx`), Images/Screenshots via Vision OCR (`.png`, `.jpg`, `.heic`, `.tiff`, `.webp`).

---

## Priority Legend

- **P0 — Immediate / Pre-Launch:** Reliability, security polish, and zero-friction upgrades before wider distribution.
- **P1 — Next Sprint (v1.1 — Speed & Daily Habit):** Biggest perceived speed and daily usability leap.
- **P2 — Accuracy & Richness (v1.2):** Pushing accuracy from 91% toward 95%+ and elevating the Source Inspector.
- **P3 — Expansion (v1.3+):** New modalities, ecosystem integrations, and vault/distribution options.

---

## P0 — Immediate / Pre-Launch Polish

| # | Feature / Improvement | Status | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|---|
| 1 | **Background CoreML prewarming on launch** | Done | Speed | High | Small | `NeuralModels.swift`, `AppState.swift` — `CoreMLNeuralPrewarmer.prewarmInBackground()` warms `CoreMLBiEncoder` & `CoreMLCrossEncoder` on a `.utility` background task during `bootstrap()`. |
| 2 | **Automatic index-upgrade detection** | Done | UX / Accuracy | High | Small | `Database.swift`, `Indexer.swift`, `AppState.swift`, `ContentView.swift` — preserves `indexed_embedding_model_id` / `indexed_parser_version` across upgrades, surfaces a persistent one-click *"Upgrade Index"* banner, and runs true `forceReindex` bypassing mtime/hash skips. |
| 3 | **Verify Vision OCR inside signed `OrmmaParser.xpc` + remove deprecated API** | Done | Reliability / Security | High | Small | `DocumentParser.swift` — migrated `request.usesCPUOnly` to macOS 15 `MLComputeDevice` (zero compiler warnings) and verified signed XPC OCR end-to-end. |
| 4 | **Explicit XML entity-expansion (XXE / Billion Laughs) caps** | Done | Security | Medium | Small | `StructuredFormatParsers.swift` — blocks `<!ENTITY` declarations, sets `shouldResolveExternalEntities = false` + `externalEntityResolvingPolicy = .never`, and caps XML elements (200k) and characters (4M) across DOCX/XLSX/PPTX/EPUB. |
| 5 | **Developer ID signing, notarization & EdDSA update feed** | Tooling ready (needs Apple Dev credentials) | Distribution | High | Medium | `scripts/release.sh` — added bundled neural-model verification and `--check-prereqs`; ready to run once `DEVELOPER_ID`, `NOTARY_KEYCHAIN_PROFILE`, and Ed25519 keys are exported. |

---

## P1 — v1.1 Sprint: Speed & Daily Habit

| # | Feature / Improvement | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|
| 6 | **Batched CoreML inference (`batch = 4` / `8`)** | Speed | Very High | Medium | `scripts/export-coreml-models.py`, `NeuralModels.swift`, `Indexer.swift` — export batched shapes / use `predictions(fromBatch:)` to cut rerank latency 2–3× and boost indexing throughput 3–5× (especially on Apple Silicon ANE). |
| 7 | **Global Quick-Ask floating panel (`⌘⇧Space`) + Menu Bar icon** | Feature / UX | Very High | Medium | New `QuickAskPanel.swift`, `OrmmaApp.swift` — Spotlight/Raycast-style floating ask bar from any app; cited answers in place, `⌘O` opens cited file, `Esc` dismisses. |
| 8 | **Progressive two-stage search UI + early-exit reranking** | Speed / UX | High | Medium | `AnswerEngine.swift`, `AnswerCanvasView.swift`, `AppState.swift` — show instant `< 100 ms` hybrid retrieval matches while cross-encoder verifies; short-circuit reranking when top hit is already overwhelmingly grounded (`logit >= +4.0`). |
| 9 | **Drag-and-drop folders & single files** | UX | High | Small | `ContentView.swift`, `SidebarView.swift` — drop folders onto the sidebar to add & index, or drop a single PDF/spreadsheet onto the canvas to ask questions scoped to that file. |
| 10 | **Keyboard-first power-user navigation & Copy with Citations** | UX | High | Small | `AnswerCanvasView.swift`, `ContentView.swift` — `⌘1`–`⌘5` to open citations `[1]`–`[5]`, `↑`/`↓` to step citations, `⌘↵` to open cited file, `⌘K` to switch scope, plus **Copy Answer with Citations** (Markdown footnote format for Obsidian/Notion/Slack). |
| 11 | **Clear password-protected file detection** | Reliability / UX | Medium | Small | `DocumentParser.swift`, `LibraryFilesView.swift` — detect locked PDFs (`pdfDoc.isLocked`) and encrypted OOXML (`EncryptedPackage`) and display a clear *"Password-protected"* status instead of generic failure. |

---

## P2 — v1.2 Sprint: 95%+ Accuracy, Rich Inspector & Scale

| # | Feature / Improvement | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|
| 12 | **Dual-clause & comparative query decomposition** | Accuracy | Very High | Medium | `AnswerEngine.swift` — split multi-part queries (`"What are X and Y?"`, `"Compare A vs B"`) into independent sub-queries and merge their verified citations cleanly. |
| 13 | **Layout-aware PDF table reconstruction** | Accuracy | High | Medium | `DocumentParser.swift` — detect repeating X-column alignments from `PDFPage` character bounds on invoices/statements and emit structured `Row N — Col1: Val1 | Col2: Val2` rows. |
| 14 | **Date- & metadata-aware search filters** | Accuracy / Feature | High | Medium | `HybridSearch.swift`, `Database.swift` — understand temporal and sender filters (*"invoices from last month"*, *"emails from Clara in 2026"*, *"edited this week"*) using indexed timestamps and parsed email/frontmatter metadata. |
| 15 | **Rich Source Inspector previews** | UX | High | Medium | `SourceInspectorView.swift` — render `.csv`/`.xlsx` as a native scrollable table with the cited row highlighted, `.eml` as formatted header + body, and Markdown with rendered headings/tables/lists instead of raw text. |
| 16 | **Scoped follow-up questions (multi-turn thread)** | Feature / UX | High | Medium | `AppState.swift`, `AnswerEngine.swift` — let users ask follow-up questions scoped to the currently cited document(s), resetting cleanly on Home / `⌘N`. |
| 17 | **Accelerate `vDSP` / `SIMD16<Int8>` vector search + IVF at 50k+** | Speed / Scale | Medium | Medium | `Database.swift` — vectorize `QuantizedVectorMatrix.topK` with Accelerate/SIMD and add coarse clustering once libraries exceed 50k–100k passages. |
| 18 | **Hard per-file watchdog & auto-respawn for `OrmmaParser.xpc`** | Security / Reliability | Medium | Small | `DocumentParser.swift`, `Indexer.swift` — forcibly invalidate and respawn a wedged XPC connection after 30 s and quarantine only the offending file. |

---

## P3 — v1.3+: New Modalities, Multilingual & Ecosystem

| # | Feature / Improvement | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|
| 19 | **On-device audio & Voice Memos transcription (`.m4a`, `.mp3`, `.wav`)** | Feature | High | Large | On-device WhisperKit CoreML / Apple Speech transcription producing exact timestamped segments (`02:14–02:30`) searchable alongside VTT/SRT transcripts. |
| 20 | **Multilingual Cross-Encoder reranker** | Accuracy | High | Medium | Upgrade cross-encoder to a split-emb4 multilingual reranker (covering German, French, Spanish, Japanese, Hindi, etc.) so non-English queries get the same cross-attention accuracy as English/Chinese. |
| 21 | **Optional Touch ID / Keychain vault lock** | Security | Medium | Medium | `CryptoStore.swift`, `SettingsView.swift` — bind index key to `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` with optional Touch ID unlock on app launch/wake. |
| 22 | **Bundle size reduction (`389 MB` → `< 250 MB` or thin installer)** | Distribution | Medium | Medium | Prune unused rare vocab rows from `OrmmaCrossEncoder.emb4` (~60 MB savings) and/or offer a lightweight ~30 MB app that downloads and SHA-256-verifies CoreML models once on first run. |
| 23 | **Mac ecosystem presets & Finder Quick Actions** | Feature / Growth | Medium | Medium | One-click presets for **Obsidian Vaults**, **Zotero Storage**, **Apple Mail**, **Documents/Desktop**, plus a Finder right-click *"Ask Ormma about this folder"* Quick Action. |
