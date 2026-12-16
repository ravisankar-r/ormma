# Ormma Product & Engineering Roadmap

**Last updated:** 2026-12-14  
**Current baseline (v1.2 Universal — `arm64` + `x86_64`, P0 + P1 + P2 complete):**
- **Quality signal (independent held-out set, 2026-12-16):** at tag `eval-ready-2026-12-15-2`, **19 of 92 answerable questions answered correctly**, scored through the MCP `ask_library` path. This is the figure to track. The in-repo `ormma-eval` set below is a **smoke test only**: its corpus and questions were written alongside the code, so it is not a quality signal. It is kept to catch regressions and crashes, not to measure answer quality. Run answers headlessly with `ormma-eval ask` (see `docs/eval-ask.md`).
- **Smoke test (`ormma-eval`, 90 questions, not a quality signal):** 91.1% overall (93.3% dev / 86.7% held-out), 90.6% answerable, 3.3% confident-wrong, 7.8% false refusal, 100.0% Exact Locator Accuracy, 100.0% Recall@10, ALL security checks passed.
- **Test suite:** 55/55 unit tests passing (zero compiler warnings).
- **Neural stack:** Split-embedding CoreML FP16 + mmap'd `.emb4` (`intfloat/multilingual-e5-small` + `BAAI/bge-reranker-base`) with sequence-bucketed batching (`predictions(fromBatch:)`) and single-subject early-exit reranking.
- **Performance (2019 Intel Core i9 CPU):** `p50 = 1,007.5 ms` (-44% vs v1.0.0's `1,792.5 ms`), `6.6 passages/sec` indexing, background prewarm on launch, `SIMD16<Int8>` + 50k+ coarse IVF vector scan.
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

| # | Feature / Improvement | Status | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|---|
| 6 | **Batched CoreML inference (`batch = 4` / `8`)** | Done | Speed | Very High | Medium | `NeuralModels.swift`, `Embedder.swift`, `DocumentParser.swift`, `Indexer.swift` — sequence-length-bucketed `MLArrayBatchProvider` + `predictions(fromBatch:)` for both bi-encoder passage embedding and cross-encoder reranking. |
| 7 | **Global Quick-Ask floating panel (`⌘⇧Space`) + Menu Bar icon** | Done | Feature / UX | Very High | Medium | `QuickAskPanel.swift`, `OrmmaApp.swift`, `AppState.swift` — zero-permission Carbon `⌘⇧Space` hotkey + Spotlight-style floating NSPanel + `MenuBarExtra` with instant preliminary hits, cited answers, `⌘O` open file, and `"Open in Ormma"`. |
| 8 | **Progressive two-stage search UI + early-exit reranking** | Done | Speed / UX | High | Medium | `AnswerEngine.swift`, `AnswerCanvasView.swift`, `AppState.swift` — live `onPreliminaryHits` Stage-1 source pills during search + single-subject early-exit cascade when top candidate is overwhelmingly grounded (`logit >= 4.0`, dominant margin). |
| 9 | **Drag-and-drop folders & single files** | Done | UX | High | Small | `AppState.swift`, `AnswerCanvasView.swift`, `HybridSearch.swift` — drop any supported file to index in <1 s and scope search directly to that file with a dismissible focus bar. |
| 10 | **Keyboard-first power-user navigation & Copy with Citations** | Done | UX | High | Small | `OrmmaApp.swift`, `AppState.swift`, `AnswerCanvasView.swift` — `⌘1`–`⌘5` citations, `⌘↑`/`⌘↓` citation stepping, `⌘↵` & `⌘O` open cited file, `⌘K` focus search, `⌘⇧C` Copy Answer with Citations. |
| 11 | **Clear password-protected file detection** | Done | Reliability / UX | Medium | Small | `DocumentParser.swift`, `Models.swift`, `LibraryFilesView.swift` — detects locked PDFs (`pdf.isLocked`), OLE2-encrypted Office files, and encrypted ZIP archives with a dedicated `"Password-protected"` lock badge. |

---

## P2 — v1.2 Sprint: 95%+ Accuracy, Rich Inspector & Scale

| # | Feature / Improvement | Status | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|---|
| 12 | **Dual-clause & comparative query decomposition** | Done | Accuracy | Very High | Medium | `AnswerEngine.swift` — general syntactic `QuestionAnalyzer.decomposeDualQuery` splits dual-clause (`"What are the X and the Y?"`, two-wh queries) and comparative (`"Compare A vs B"`) questions into 2 sub-queries and merges verified citations only when both sides ground cleanly. |
| 13 | **Layout-aware PDF table reconstruction** | Done | Accuracy | High | Medium | `DocumentParser.swift` — detects repeating multi-column aligned visual rows on `PDFPage` and emits structured `Columns: ...` / `Row N — Col1: Val1 \| Col2: Val2` rows while preserving SEC-06 invisible-text filtering. |
| 14 | **Date- & metadata-aware search filters** | Done | Accuracy / Feature | High | Medium | `HybridSearch.swift` — `QueryMetadataHints` extracts explicit file-recency (`edited/modified this week/month/today/last week`) and email sender (`emails from <Name>`) cues and boosts matching `documentDate`, `documentAuthor`, and `documentKind`. |
| 15 | **Rich Source Inspector previews** | Done | UX | High | Medium | `SourceInspectorView.swift` — native scrollable grid table for `.spreadsheet` with highlighted cited row, Mail-style header card for `.email`, and rendered Markdown blocks/code/headings for `.note`. |
| 16 | **Scoped follow-up questions (multi-turn thread)** | Done | Feature / UX | High | Medium | `AppState.swift`, `AnswerCanvasView.swift` — one-click *"Follow up in these N files"* scopes follow-ups to cited documents with a clickable thread history trail, resetting cleanly on Home / `⌘N`. |
| 17 | **Accelerate `vDSP` / `SIMD16<Int8>` vector search + IVF at 50k+** | Done | Speed / Scale | Medium | Medium | `Database.swift` — 4-way unrolled `SIMD16<Int8>` block loads + widening into `SIMD16<Int32>` accumulators, plus deterministic coarse-centroid IVF clustering automatically active at 50k+ passages. |
| 18 | **Hard per-file watchdog & auto-respawn for `OrmmaParser.xpc`** | Done | Security / Reliability | Medium | Small | `DocumentParser.swift` — cancellable 30 s `DispatchWorkItem` watchdog immediately calls `connection.invalidate()` on timeout so launchd auto-respawns a fresh worker and isolates the offending file. |

---

## P3 — v1.3+: New Modalities, Multilingual & Ecosystem

| # | Feature / Improvement | Area | Impact | Effort | Key Files / Notes |
|---|---|---|---|---|---|
| 19 | **On-device audio & Voice Memos transcription (`.m4a`, `.mp3`, `.wav`)** | Feature | High | Large | On-device WhisperKit CoreML / Apple Speech transcription producing exact timestamped segments (`02:14–02:30`) searchable alongside VTT/SRT transcripts. |
| 20 | **Multilingual Cross-Encoder reranker** | Accuracy | High | Medium | Upgrade cross-encoder to a split-emb4 multilingual reranker (covering German, French, Spanish, Japanese, Hindi, etc.) so non-English queries get the same cross-attention accuracy as English/Chinese. |
| 21 | **Optional Touch ID / Keychain vault lock** | Security | Medium | Medium | `CryptoStore.swift`, `SettingsView.swift` — bind index key to `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` with optional Touch ID unlock on app launch/wake. |
| 22 | **Bundle size reduction (`389 MB` → `< 250 MB` or thin installer)** | Distribution | Medium | Medium | Prune unused rare vocab rows from `OrmmaCrossEncoder.emb4` (~60 MB savings) and/or offer a lightweight ~30 MB app that downloads and SHA-256-verifies CoreML models once on first run. |
| 23 | **Mac ecosystem presets & Finder Quick Actions** | Feature / Growth | Medium | Medium | One-click presets for **Obsidian Vaults**, **Zotero Storage**, **Apple Mail**, **Documents/Desktop**, plus a Finder right-click *"Ask Ormma about this folder"* Quick Action. |
