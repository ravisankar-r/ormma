# `ormma-eval ask`: headless answers and per-answer trace

Runs questions against an **existing** index and writes the exact `ask_library` payload for each.
The index is opened read-only and is never written.

```
swift build -c release --product ormma-eval
ormma-eval ask --db <index.sqlite> --questions <in.jsonl> --out <out.jsonl> \
               [--trace <trace.jsonl>] [--mode app|mcp] [--generator none|ollama|openai|apple]
               [--endpoint <url> --model <name>]
```

- Models are found as usual (`ORMMA_MODELS_DIR`).
- `--questions`: one JSON object per line, `{"id": "...", "question": "..."}`.
- `--out`: one line per question, `{"id", "elapsed_s", "payload"}`. `payload` is the object `ask_library`
  returns (built by `OrmmaMCPHandler.askLibraryPayload`, the same function `ormma-mcp` uses).
  A failing question writes `{"id", "error"}` and the run continues.
- `--mode mcp` builds the engine as `MCPServer.init` does (read-only, low-memory database, low-memory
  embedder, no generator, no MaxSim re-rank) and only searches folders marked shared, like `ormma-mcp`.
  If no folder is shared it returns the `no_shared_folders` payload.
- `--mode app` (default) builds it as `AppState` does (full mode, shared embedder, MaxSim re-rank on)
  and searches every folder. `--generator none` (default) passes no generator. `ollama`, `openai` and `apple`
  pass a `LocalLLMClient` with the matching `LocalLLMConfig`. `openai` means any OpenAI-compatible local server
  and needs `--endpoint <url>` (loopback only) and `--model <name>`; `ollama` takes the same two flags as optional
  overrides of `http://127.0.0.1:11434` and `qwen3:4b-instruct-2507`.
- Apple Foundation Models are off by default (`LocalLLMConfig.preferAppleFoundationModels == false`).
  `--generator apple` turns them on for the run.

Other `ormma-eval` flags used for regression proofs: `--keep-dir <dir>` keeps the generated index, corpus and
`questions.jsonl`; `--dump-answers <file>` writes each MCP payload (without `elapsed_ms`) as JSONL.

## Trace

Off unless `--trace <file>` is given. The app writes the same lines when it is started with the environment
variable `ORMMA_ANSWER_TRACE=/path/trace.jsonl` (hidden; the main question box only).
Tracing only reads values the engine already computes. Nothing is written when it is off.
Implementation: `Sources/OrmmaReadCore/AnswerTrace.swift`, bound with a task-local so no signature changed.

One JSON line per answer:

| Field | Meaning |
|---|---|
| `id`, `question`, `mode`, `generator_setting`, `elapsed_s` | Request. |
| `engine` | `extractive`, `apple_fm`, `ollama`, or `none`. |
| `deciding_rule`, `status` | The rule or stage that decided the final result, and its status (`answered`, `relevantPassages`, `notFound`, `emptyLibrary`). `payload_status` is the MCP-level status. |
| `retrieval[]` | One entry per search (the question, and each sub-question after decomposition): `hits[]` with `rank`, `chunk_id`, `keyword_bm25`, `keyword_rank`, `dense_cosine`, `dense_rank`, `fused_rank` (before re-rank), `final_score`, and `maxsim` (body/full mean and min similarity, blended score) when re-rank ran. |
| `reader_input[]` | The passage (`chunk_id`, header, full text, retrieval rank and score) handed to the reader, or the generator pool. |
| `reader_output[]` | Per passage read: best `span`, `margin`, `span_score`, `null_score`, `runner_up_spans[]`; `reread: true` marks a re-read inside a sibling-scoped block. |
| `generator[]` | Raw generator output when a generator ran. |
| `gates[]` | `{rule, chunk_id, outcome, detail}`. Outcomes: `reject`, `demote`, `veto`, `exit`, `rescue`, `fallback`, `pass`. |
| `gate_counts` | Count per `rule:outcome`. |
| `timings_ms` | `search_total`, `rerank` (inside search), `read_and_gates`, `generation`. |

Gate rules recorded: `injection_filter`, `quoted_phrase`, `strict_names_codes`, `year_quarter_version`,
`reader_no_result`, `item_scope_cooccurrence`, `sibling_block_reread`, `sibling_block_property`,
`cross_document_compound_split`, `off_topic_guard`, `card_attribute_guard`, `expected_shape_runner_up`,
`expected_shape_adjustment` / `wrong_kind`, `missing_month`, `table_of_contents`, `possessive_owner`,
`minimum_margin`, `relevant_passages_pool`, `relevant_passages_demotion`, `zero_overlap_paraphrase_drop`,
`two_documents_disagree`, `runner_up_pruning`, `early_exit`, `fast_not_found`, `dual_query_decomposition`,
`recency_conflict_ordering`, `generator_verification`.
Deciding rules: `extractive_answered`, `no_grounded_candidates_relevant_passages`,
`no_grounded_candidates_not_found`, `empty_synthesis_not_found`, `generator_verified`,
`generator_abstained`, `generator_not_found`, `empty_library`, `no_shared_documents`, `no_shared_folders`.

## Known gaps

- Per-gate records exist for the QA-reader path (the one used when the reader model is present). The older
  cross-encoder (no cross-encoder model is shipped) and word-similarity paths (`selectGroundedWithCrossEncoder`, `selectGroundedHits`) record
  retrieval and the final outcome but not their inner gates.
- For `notFound` the deciding rule names the stage; the cause is in `gates` and `gate_counts`.
- The `mcp` payload excludes anything `ormma-mcp` adds outside `ask_library` (audit log, session chunk ids).
- The Quick Ask panel does not write traces.

# `ormma-eval devset`: score the answer path on an external dev set

```
ormma-eval devset --devset <dir> --out <dir> [--mode app|mcp] [--generator none|ollama|openai|apple]
                  [--endpoint <url> --model <name>]
                  [--compare <earlier out dir>] [--cache <dir>]
```

`<dir>` is the dev set (`corpus/`, `questions.jsonl`, `MANIFEST.sha256`). It is only read, never copied into the repo.
Rules for using it: do not add code, word lists or tests keyed to its questions or documents.

### Devset questions format

`questions.jsonl` has one JSON object per line:

| Field | Meaning |
|---|---|
| `id` | Question id (string). |
| `category` | Free-text label used for the per-category table (for example `direct`). |
| `expect` | `"answer"` or anything else (treated as an abstain question: the right result is "not found"). |
| `question` | The question text. |
| `required_facts` | List. Each item is a string, or a list of alternative strings (any one counts). All items must be present. Optional. |
| `forbidden_facts` | List of strings that must not appear in the answer text. Optional. |
| `gold_sources` | List of `{"file": "<path under corpus/>", ...}`. The answer must cite one of these files, and coverage counts only passages from them. Other keys such as `locator` are ignored. Optional. |

`MANIFEST.sha256` is a list of `<sha256>  <relative path>` lines for the corpus files. Ormma hashes the file to key the index cache; it does not check the individual files.

1. **Index** `corpus/` with `LibraryIndexer` (the app's indexer) into `<cache>/index-<key>/`. `--cache` defaults to
   `$TMPDIR/ormma-devset-cache`. The key hashes `MANIFEST.sha256`, the parser and chunker versions and the embedding
   model id; if all match, the index is reused. A fresh index prints its time on stderr and in `summary.json`.
   Indexing the 44 MB corpus took about 38 minutes on the development Mac (Core ML embedding of about 11,000 chunks).
2. **Ask** every question through the same path as `ask` (`--mode`, `--generator` mean the same), with a trace bound.
3. **Score.** Answered means payload status `answered`. A fact is present when it, or one of its alternatives, is in the
   answer text or a shown citation quote, after lowercasing, folding Unicode quotes, dashes and spaces, and removing
   thousands separators (`,` `.` thin space, space between a digit and exactly three digits).
   - Answer question: correct = answered, all facts present, no forbidden fact in the answer text, and a citation from a
     gold file (when gold files are listed).
   - Abstain question: correct = not answered; `false_answer` = answered.
   - `wrong_answer` (extra field): an answer question that was answered but is not correct.
4. **Coverage@k** (k = 1, 3, 5, 10, 18): all required facts appear in the union of the top-k retrieved passages that come
   from gold files. Retrieval is the first search in the trace (the question itself). Chunk text comes from the index.
5. **Stage split**, for each wrong answer question, first failing stage:
   1. facts are not anywhere in the index;
   2. facts are not in the gold passages handed to the answer step (`reader_input`; retrieval hits if none);
   3. the reader's spans (best and runner-up) never contain all facts;
   4. the reader had them, but gates or selection lost them;
   5. (extra) the facts were in the shown answer, but a forbidden fact or a missing gold citation made it wrong.

Output in `--out`: `results.jsonl` (per question: id, category, expect, status, correct, false_answer, wrong_answer,
false_refusal, deciding_rule, stage, coverage_rank, latency_s), `summary.json`, `summary.md`, and `traces.jsonl`
(the full trace per question, for diagnosis; it contains passage text, so keep it out of the repo).
With `--compare`, `summary.*` also list questions gained, lost and new false answers against the earlier run.

Scoring code: `Sources/OrmmaEvalKit/DevsetScoring.swift` (pure, unit-tested in `Tests/OrmmaCoreTests/DevsetScoringTests.swift`).
Command: `Sources/OrmmaEval/DevsetCommand.swift`.

## Evaluate it yourself (short version)

`ormma-eval devset` indexes a set of documents, asks every question, scores the answers and writes a report. The public dev set is not published yet. It will be linked here.

`ormma-eval devset` works with any folder laid out the same way: `corpus/`, `questions.jsonl` and `MANIFEST.sha256`. The `questions.jsonl` format is described in [Devset questions format](#devset-questions-format).

```bash
swift build -c release --product ormma-eval
.build/release/ormma-eval devset --devset <dev set directory> --out /tmp/ormma-devset-run
```

- The dev set directory holds `corpus/`, `questions.jsonl` and `MANIFEST.sha256`. It is only read.
- The first run indexes the corpus, which took about 38 minutes on an Intel Mac. The questions then take about 25 minutes.
- Pass `--cache <dir>` to keep the index between runs, and `--compare <earlier out dir>` to see which answers changed.
- The report goes to `--out`: `results.jsonl`, `summary.json`, `summary.md` and `traces.jsonl`.
