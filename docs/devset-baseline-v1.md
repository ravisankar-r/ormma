# Dev-set baseline, v1 answerer

- Date: 2026-12-16
- Code: `main` at 13bd7e3 (answer code) plus b882b50 (the `ormma-eval devset` command; no answer-path changes)
- Dev set: `~/Workspace/ormma-devset/` (202 questions, 75 documents), not copied here
- Command: `ormma-eval devset --devset ~/Workspace/ormma-devset --out <dir> --mode app` (generator none)
- Runs: two full runs gave byte-identical `results.jsonl` apart from latency; the second reused the cached index
  (`--compare` against run 1: 0 gained, 0 lost, 0 new false answers).
- Indexing the corpus once took 2259 s (about 38 min; 11,105 chunks); reruns skip it.
- "Numeric" facts are computed results, so many are not in any document text and land in stage 1.


- mode: app, generator: none
- answer questions: 33 / 157 correct (21.0%)
- false answers (abstain questions answered): 3 of 202 questions (1.5%)
- wrong answers on answer questions (answered but incorrect): 21
- false refusals (answer questions not answered): 103
- abstain correct: 42 / 45 (93.3%)
- latency: p50 6.204 s, p95 11.214 s
- index: 11105 chunks, key bdbfa05cbe9f1065, reused: true

## Per category (correct / n)

| category | correct | n |
|---|---|---|
| direct | 15 | 50 |
| entity_trap | 15 | 16 |
| format_locator | 3 | 12 |
| injection | 3 | 4 |
| multi_passage | 0 | 16 |
| near_miss | 12 | 13 |
| non_english | 7 | 13 |
| numeric | 0 | 13 |
| paraphrase | 5 | 37 |
| temporal | 0 | 12 |
| unanswerable | 15 | 16 |

## Coverage@k (answer questions; all facts in top-k passages from gold files)

- @1: 40.8%
- @3: 53.5%
- @5: 60.5%
- @10: 68.2%
- @18: 73.2%

## Stage split (wrong answer questions)

- 1_facts_not_in_index: 15
- 2_not_in_passages_handed_to_answer_step: 37
- 3_reader_spans_miss_facts: 24
- 4_lost_by_gates_or_selection: 48

## Deciding rules

- extractive_answered: 57
- no_grounded_candidates_not_found: 136
- no_grounded_candidates_relevant_passages: 9

