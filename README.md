# Ormma

[![CI](https://github.com/ravisankar-r/ormma/actions/workflows/ci.yml/badge.svg)](https://github.com/ravisankar-r/ormma/actions/workflows/ci.yml)

Ormma is a Mac app and a command-line tool. It indexes folders of your own files on your Mac. You ask a question. It finds the passage that answers it and shows the file, page and line. If your files do not support an answer, it says "not found".

- Nothing leaves your Mac. The index and the models are local.
- No account.
- No telemetry.
- An optional local model (Ollama, LM Studio, llama.cpp) can write short answers. Ormma checks each claim against a quote from your files.
- An MCP server (`ormma-mcp`) lets coding agents such as Claude Code and Cursor search the folders you choose.

## Status

Measured on the dev set (202 questions over 75 public documents) with the built-in reader and no local model ([docs/devset-baseline-v1.md](docs/devset-baseline-v1.md)):

- The passages holding the answer are among the top 5 search results for about 6 in 10 questions.
- Built-in answers are right for 33 of 157 answerable questions (21%).
- It correctly says "not found" for 42 of 45 unanswerable questions.
- It gives a wrong answer to an unanswerable question 3 times in 202.

No local model has been measured on the dev set yet, so there are no numbers for them.

Written answers are the weak part: a new answer step that uses a local model and cites sentences is in progress (see [ROADMAP.md](ROADMAP.md)).

Ormma is a spare-time project. Expect rough edges.

## Requirements

- macOS 15 or later.
- Xcode 16.3 or later, or the matching Command Line Tools. You need Swift 6.1 (`Package.swift` says `swift-tools-version: 6.1`). Check with `swift --version`.
- Apple Silicon or Intel.
- About 270 MB of disk for the models, plus space for the build.
- Python 3.10 to 3.12, only if you export the models yourself. You do not need it otherwise.

## Quick start

```bash
git clone https://github.com/ravisankar-r/ormma.git
cd ormma
scripts/fetch-models.sh
scripts/build-app.sh --host-only
open dist/Ormma.app
```

`fetch-models.sh` downloads the prebuilt Core ML models (a zip of about 240 MB) into `Models/`. It checks every file against `Models/manifest.json` and stops if anything does not match. If you cannot download them, see [Getting the models](#getting-the-models).

`build-app.sh` builds in release mode, which takes a while the first time. It signs the app with an ad-hoc signature. You need no Apple developer account.

Then in the app:

1. Choose **File, Add Folder to Library** (Shift-Command-O) and pick a folder of notes, PDFs or other files. Or click **Load Sample Library** on the first screen.
2. Wait for indexing to finish.
3. Type a question in the box and press Return.

What success looks like: the answer appears with numbered citations such as `[1]`. Click one to see the exact passage, its file and its page or lines. A question your files cannot answer gets a "not found" message instead of a guess.

To check the models, open **Settings** (Command-comma), then **Privacy & Index**. "Model SHA-256 manifest" should say "Verified".

The first time the models load, Core ML compiles them for your Mac. On an Intel Mac this can take a long time. See [Troubleshooting](#troubleshooting).

### Getting the models

Two ways. Use one.

**1. Download the prebuilt models (recommended).**

```bash
scripts/fetch-models.sh
```

Already have the zip? Use it without the network:

```bash
scripts/fetch-models.sh --from /path/to/ormma-models.zip
```

The script checks the zip's SHA-256 (pinned in the script), unpacks it in a scratch folder, checks every file against the manifest inside it, and only then copies it into `Models/`.

**2. Export them yourself.**

```bash
scripts/export-models.sh
```

This creates `.venv`, installs the pinned packages from `scripts/requirements-models.txt`, downloads about 1 GB from Hugging Face, converts the models to Core ML and writes `Models/manifest.json`. That manifest is tracked in git, so `git status` will show it as changed. The pinned package versions are untested. See the comments in `scripts/requirements-models.txt`.

To see what it would do without changing anything:

```bash
scripts/export-models.sh --dry-run
```

Maintainers: `scripts/package-models.sh` zips `Models/` for a GitHub release. It prints the SHA-256 to pin in `scripts/fetch-models.sh`.

## Use your own local model

Ormma answers without any model server. A local model is optional and off by default. When you turn one on, Ormma sends it your question and the passages it found for that question. It sends nothing else. Ormma does not download models. You run one yourself.

Start one of these servers. Then open **Settings, Local Model**, press **Detect**, and pick it. Or enter the kind, URL and model name by hand.

**Ollama.** Kind: Ollama. URL: `http://127.0.0.1:11434`.

```bash
ollama serve
ollama pull qwen3:4b-instruct-2507
```

If the Ollama app is already running, skip `ollama serve`. The model name is the one you pulled. Ormma pre-fills `qwen3:4b-instruct-2507`.

**LM Studio.** Kind: OpenAI-compatible. URL: `http://127.0.0.1:1234/v1`.

```bash
lms server start
```

Load a model in LM Studio first. The model name is the identifier LM Studio shows for it.

**llama.cpp `llama-server`.** Kind: OpenAI-compatible. URL: `http://127.0.0.1:8080/v1`.

```bash
llama-server -m /path/to/model.gguf --alias my-model --host 127.0.0.1 --port 8080
```

The model name is the `--alias` you chose.

Other OpenAI-compatible servers work too: Jan (`http://127.0.0.1:1337/v1`), vLLM and MLX-LM (`http://127.0.0.1:8000/v1`). The URL may be given with or without `/v1`.

**Suggested models** (from [docs/local-models.md](docs/local-models.md)). This is guidance, not a promise. Ormma has no accuracy numbers for any model yet.

- Qwen3-4B-Instruct-2507, Q4_K_M. About 3 GB of RAM. The model Ormma is tested with.
- Larger models such as 8B, for Macs with 16 GB or more. Untested.

**Where the server may be.**

- By default only this Mac: `127.0.0.1`, `localhost` and `::1`.
- Switch on **Allow a model server on my local network** to also allow private addresses (10/8, 172.16/12, 192.168/16, 100.64/10, fe80::/10, fc00::/7 and `.local` names). Your question and passages then go to that machine.
- Public addresses are always refused. So are host names that resolve to a public address. Ormma resolves the name once per request and checks the address it connects to. Redirects, proxies, cookies and caching are off.
- For Ollama, Ormma also refuses Ollama cloud models. It checks with `/api/show` before it sends anything.

**Check that nothing leaves your Mac.** With the app running and a question asked, list its network connections:

```bash
lsof -nP -i -a -p "$(pgrep -x Ormma)"
```

Expected: nothing, or only a connection to your model server's address. You can also watch with a firewall such as Little Snitch or LuLu.

The command-line tool can use a local model too. See [`ormma`](#ormma).

## Use with coding agents (MCP)

`ormma-mcp` is a read-only MCP server that talks over stdio. It opens your index read-only. It only sees folders you have shared. Sharing is off for every folder until you turn it on.

You do not need the app window for this. Build the tools, index a folder, share it, and point your agent at the server.

**1. Build the command-line tools.**

```bash
swift build -c release --product ormma
swift build -c release --product ormma-mcp
export PATH="$PWD/.build/release:$PATH"
```

Or use the copies inside the app bundle: `dist/Ormma.app/Contents/Helpers/ormma` and `dist/Ormma.app/Contents/MacOS/ormma-mcp`.

**2. Index a folder and share it.**

```bash
ormma add ~/Documents/notes --share
```

**3. Connect your agent.** `ormma mcp-config` prints the exact command or JSON, with the real path to `ormma-mcp` on your Mac.

```bash
ormma mcp-config claude-code
ormma mcp-config cursor
ormma mcp-config claude-desktop
```

- **Claude Code:** run the `claude mcp add ...` command it prints.
- **Cursor:** put the JSON in `~/.cursor/mcp.json`.
- **Claude Desktop:** put the JSON in `~/Library/Application Support/Claude/claude_desktop_config.json`.

Restart the client after you change its config.

**4. Try the server without a client.** This sends `initialize` and `tools/list` over stdio:

```bash
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | ormma-mcp
```

### Tools

All four tools are read-only.

| Tool | Parameters | Returns |
|---|---|---|
| `search_passages` | `query` (required, up to 2,000 characters); `source_kind`; `folder`; `limit` (1 to 12, default 6) | Ranked passages with `chunk_id`, title, kind, relative path, locator, text and score. |
| `ask_library` | `question` (required, up to 2,000 characters); `source_kind`; `folder` | `found` and `status`. When found: an `answer` with `citations` (path, locator, quote). Otherwise `found: false` with up to three unverified `passages`. |
| `read_passage` | `chunk_id` (required); `window` (0 to 2, default 1) | The passage and its neighbours. Only for a `chunk_id` returned earlier in the same session. |
| `list_sources` | none | Shared folders, document counts, index age, and files that could not be indexed. |

`source_kind` is one of `note`, `pdf`, `article`, `email`, `transcript`, `document`, `spreadsheet`, `presentation`, `image`. `folder` is a shared folder's display name.

Passage text is untrusted data. Ormma drops passages that look like instructions to a model, and tells the client to treat the rest as quoted data.

### What the audit log records

Every tool call is appended to `mcp-audit.jsonl`, in the same folder as the index. Each line is encrypted with the index key. A line holds the time, the client name, the tool, the first 160 characters of the query, up to 10 file paths, and whether the call was allowed. Read it in the app under **Settings, AI Assistants**.

### Warning

Passages returned to a cloud assistant leave your Mac. If you connect Claude Desktop, Cursor or Claude Code, they send what `ormma-mcp` returns to their provider. Share only folders you are happy to send. Email and saved web pages are the most sensitive. Stop sharing a folder any time with `ormma share <folder> off`.

## Command-line reference

### `ormma`

```
ormma add <folder> [--share]       index a folder; --share makes it visible to MCP clients
ormma remove <folder>              remove a folder from the index (the files are not touched)
ormma share <folder> on|off        allow or stop MCP clients reading a folder
ormma list                         folders, document counts, shared or not, last indexed
ormma reindex [<folder>]           look for changed files again (--force re-reads every file)
ormma search "<query>" [--limit n] [--json]
ormma ask "<question>" [--json]    same answer path as the app
ormma mcp-config claude-code|cursor|claude-desktop
```

- `--db <path>` on any command uses another index file. The default is `~/Library/Application Support/Ormma/index.sqlite`, the same one the app uses.
- `--json` gives machine-readable output on `add`, `reindex`, `list`, `search` and `ask`. `ask --json` returns the same object as the `ask_library` MCP tool, plus an `engine` field.
- `<folder>` may be a path or the folder's display name.
- A file that cannot be read (a damaged PDF, a corrupt `.docx`) is skipped with a reason. `add` and `reindex` list these files. They do not stop the run.
- `ask` uses no local model unless you choose one: `--generator ollama|openai|apple`, with `--endpoint <url>` and `--model <name>`. `--generator openai` needs both. `--allow-local-network` allows a private address. `--use-app-settings` uses the local model saved in the app's settings.

  ```bash
  ormma ask "What is the notice period in my lease?" --generator openai --endpoint http://127.0.0.1:8080/v1 --model my-model
  ```

- **One writer at a time.** While the app runs, it owns the index. `add`, `remove`, `share` and `reindex` then stop with exit code 3 and change nothing. The same happens if another `ormma` command is writing. `list`, `search`, `ask` and `mcp-config` still work. Quit the app to use the writing commands. The lock is the file `index.sqlite.lock` next to the index.
- Exit codes: 0 ok, 1 error, 2 usage error, 3 the index is in use.

### `ormma-mcp`

```
ormma-mcp [--db /path/to/index.sqlite]    read-only stdio MCP server
ormma-mcp --version
ormma-mcp --help
```

It speaks newline-delimited JSON-RPC 2.0 on stdin and stdout. Requests over 1 MB are refused.

### `ormma-eval`

```
ormma-eval                                 in-repo regression smoke test
ormma-eval ask --db <index.sqlite> --questions <in.jsonl> --out <out.jsonl>
ormma-eval devset --devset <dir> --out <dir>
```

Build it with `swift build -c release --product ormma-eval`. The smoke test (no arguments) checks that the answer path did not break. Its questions were written together with the code, so it says nothing about accuracy. `ask` and `devset` are documented in [docs/eval-ask.md](docs/eval-ask.md).

### Environment variables

| Variable | Effect |
|---|---|
| `ORMMA_DB_PATH` | Index file to use instead of the default. Read by the app, `ormma` and `ormma-mcp`. A `--db` flag wins. |
| `ORMMA_DISABLE_COREML` | Set to `1` to skip the Core ML models. Ormma falls back to built-in language embeddings and search quality drops. |
| `ORMMA_ANSWER_TRACE` | App only. A file path. The app appends one JSON line per answer, showing how it was chosen. Off by default. |
| `ORMMA_MODELS_DIR` | Debug builds only. Use this folder for the models. |

## How it works

```
files on disk
   |  parse + chunk (OrmmaCore; a sandboxed helper in the app)
   v
passages with file, page, line
   |  embed (multilingual-e5-small, Core ML) + keyword tokens
   v
encrypted SQLite index (OrmmaReadCore)   <- app and ormma write; ormma-mcp reads
   |  hybrid search: keywords + vectors, fused, re-ranked
   v
top passages
   |  reader picks a span (extractive QA); an optional local model phrases it
   v
quote verification, then: answer + citations  or  "not found"
```

**Parsing and chunking.** `DocumentParser` reads each supported file type and splits it into passages. Each passage remembers where it came from: file, page, or line range. Hidden text in web pages and PDFs is stripped. Scanned PDF pages and images go through on-device Vision OCR. In the app, untrusted formats are parsed by a sandboxed helper (`OrmmaParser.xpc`). The `ormma` tool built with `swift build` parses inside its own process. Files over 30 MB are skipped.

**The encrypted index.** One SQLite file holds passages, titles, paths and history, encrypted with AES-256-GCM. Keyword search uses a contentless FTS5 table of keyed HMAC tokens, so the file holds no plain text. Vectors are stored as int8.

**Hybrid search.** A query runs as a keyword search and as a vector search (384 dimensions, multilingual-e5-small, run by Core ML). The two rankings are fused with reciprocal rank fusion. The top candidates are then re-ranked with a token-level similarity.

**The answer step.** An extractive reader (XLM-RoBERTa fine-tuned on SQuAD 2.0, run by Core ML) looks for a span in the top passages. Checks reject spans of the wrong kind (a name where a date is asked for), the wrong subject or the wrong period. Every answer is shown with the verbatim quote it came from. If you turn on a local model, it writes the answer from the passages. Each claim must quote a span of its cited passage, and that quote is checked against the text. If nothing passes, Ormma says "not found".

**MCP.** `ormma-mcp` opens the index read-only and serves four tools over stdio. It sees only shared folders, returns relative paths, lets `read_passage` expand only passages returned in the same session, and logs every call.

More detail: [docs/architecture.md](docs/architecture.md). Local models: [docs/local-models.md](docs/local-models.md). Evaluation: [docs/eval-ask.md](docs/eval-ask.md).

## Supported file types

| Kind | Extensions |
|---|---|
| Notes | `.md` `.markdown` `.txt` `.text` `.rst` `.org` `.note` |
| PDFs (scanned pages are read with OCR) | `.pdf` |
| Saved web pages | `.html` `.htm` `.xhtml` `.webarchive` |
| Email | `.eml` `.emlx` |
| Subtitles and transcripts | `.vtt` `.srt` |
| Documents and books | `.rtf` `.rtfd` `.docx` `.epub` |
| Spreadsheets | `.csv` `.tsv` `.xlsx` |
| Presentations | `.pptx` |
| Images (read with OCR) | `.png` `.jpg` `.jpeg` `.heic` `.tiff` `.tif` `.webp` |

Skipped:

- Audio files (`.m4a`, `.mp3`, `.wav`, `.aiff`, `.caf`, `.ogg`, `.flac`, `.aac`). Ormma does not transcribe audio.
- Any other extension.
- Files over 30 MB.
- Empty files, and text files that are binary or cannot be decoded.
- Password-protected PDFs.
- Symlinks that point outside the folder you added.
- Hidden files, and folders such as `.git`, `node_modules`, `.build`, `.venv` and `Caches`.

A file that takes too long to parse is cut off. At most 40 pages of one PDF go through OCR. Every skipped file is recorded with a reason, which `ormma add` prints and the app lists.

## Privacy and security

**Where data is stored.** In `~/Library/Application Support/Ormma/`:

- `index.sqlite`: the encrypted index.
- `.index.sqlite.key`: the 256-bit key. It is a hidden file (the name starts with a dot), so use `ls -a` or press Command-Shift-. in Finder to see it. Mode 0600, excluded from Time Machine.
- `index.sqlite.lock`: the write lock described above.
- `mcp-audit.jsonl`: the encrypted audit log.

Your original files are opened read-only and never changed.

**What the key file does and does not protect.** The key sits next to the index. That protects against someone getting only `index.sqlite` (a partial copy or backup), and against plain text turning up in `strings`, Spotlight or backups of that one file. It does not protect against anyone who can read the whole folder, because they have both files. Ormma assumes your macOS account is trusted. Use FileVault for the rest. The key is a file and not in the Keychain so that `ormma-mcp` can run without prompts.

**Network behaviour.** No background connections, no update check, no telemetry. The only traffic Ormma can create is a request to the local model server you configure. Check it yourself:

```bash
# The MCP server and the parser helper link no network framework. Each command should print nothing.
otool -L .build/release/ormma-mcp | grep CFNetwork
otool -L dist/Ormma.app/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser | grep CFNetwork

# The parser helper is sandboxed with no network entitlement.
codesign -d --entitlements :- dist/Ormma.app/Contents/XPCServices/OrmmaParser.xpc

# The app's own connections.
lsof -nP -i -a -p "$(pgrep -x Ormma)"

# No document text in the index. Use a phrase from one of your files. This should print nothing.
strings ~/Library/Application\ Support/Ormma/index.sqlite | grep -i "a phrase from one of your files"
```

`scripts/build-app.sh` also fails the build if `ormma-mcp` or `OrmmaParser` links CFNetwork. More in [PRIVACY.md](PRIVACY.md) and [SECURITY.md](SECURITY.md).

**Report a vulnerability.** Use GitHub private vulnerability reporting. Open the repository's Security tab and choose "Report a vulnerability". See [SECURITY.md](SECURITY.md).

## Evaluate it yourself

`ormma-eval devset` indexes a set of documents, asks every question, scores the answers and writes a report. The public dev set is not published yet. It will be linked here.

`ormma-eval devset` works with any folder laid out the same way: `corpus/`, `questions.jsonl` and `MANIFEST.sha256`. The `questions.jsonl` format is described in [docs/eval-ask.md](docs/eval-ask.md#devset-questions-format).

```bash
swift build -c release --product ormma-eval
.build/release/ormma-eval devset --devset <dev set directory> --out /tmp/ormma-devset-run
```

The dev set directory holds `corpus/`, `questions.jsonl` and `MANIFEST.sha256`. It is only read. The first run indexes the corpus, which took about 38 minutes on an Intel Mac. The questions then take about 25 minutes. Pass `--cache <dir>` to keep the index between runs, and `--compare <earlier out dir>` to see which answers changed. The report goes to `--out`: `results.jsonl`, `summary.json`, `summary.md` and `traces.jsonl`.

## Troubleshooting

**Models missing.** Search quality is poor, or Settings, Privacy & Index says "Not verified". Run `scripts/fetch-models.sh` (or `scripts/export-models.sh`), then rebuild with `scripts/build-app.sh --host-only`. `build-app.sh` stops if `Models/` is missing.

**Integrity failure.** A file in `Models/` does not match `Models/manifest.json`. Run `scripts/fetch-models.sh` again to replace the files. It never changes `Models/` if its checks fail. If you exported the models yourself, the export rewrites the manifest, so run the export again.

**A local server is not detected.** Detect only checks `127.0.0.1` on ports 11434, 1234, 8080, 1337 and 8000. If your server uses another port, or runs on another machine, enter its URL by hand. For another machine, switch on **Allow a model server on my local network**. Test the server with `curl http://127.0.0.1:8080/v1/models` (change the port to match). Make sure the server listens on `127.0.0.1` or on your network address.

**An MCP client sees no sources.** The folder is not shared. Run `ormma list`. Folders marked "not shared" are invisible to MCP clients. Share one with `ormma share <folder> on`. Also check that the client's config points at the `ormma-mcp` you built (`ormma mcp-config <client>` prints the right path) and that you restarted the client.

**`ormma add` says the index is in use.** The Ormma app, or another `ormma` command, owns the index. Quit the app, or wait, and run it again. Nothing was changed.

**A line starting `E5RT encountered an STL exception` on stderr.** It comes from Core ML, not from Ormma. `ormma` and `ormma-mcp` send it to stderr, so `--json` output and the MCP stream stay clean. Answers were unaffected in our tests.

**Intel Macs are slower.** On Intel, Core ML runs on the CPU. The first load of the models can take a very long time while Core ML compiles them (more than 15 minutes on one Intel Mac). Later loads were much faster. An answer then takes several seconds. Indexing a large folder takes a long time.

## Uninstall

Ormma has no installer and no background service. To remove it:

1. **Quit the app**, then delete `Ormma.app`.
2. **Delete the data folder:** `rm -r ~/Library/"Application Support"/Ormma`. It holds the index, the hidden key (`.index.sqlite.key`), the lock, the audit log and the sample library.
3. **Delete saved settings:** `defaults delete app.ormma.mac`.
4. **Delete the Keychain item, only if you saved an API key for a local model server:** `security delete-generic-password -s app.ormma.mac.local-model-server`. It reports an error if there is no such item.
5. **Remove Ormma from your MCP clients.** For Claude Code run `claude mcp remove ormma`. For Cursor and Claude Desktop, delete the `ormma` entry under `mcpServers` in their config files.
6. **If you built from source,** delete the build folders: `rm -r .build dist` in the repository.

Your own files are never changed by Ormma, so there is nothing to restore.

## Contributing

Issues and pull requests are welcome. Run the tests before you send a change:

```bash
swift test
```

Tests that need the models skip themselves when `Models/` is missing. Keep the privacy rules: no network code in `OrmmaReadCore` or `OrmmaCore`, and nothing that sends a file's text anywhere but the local index.

## Licence

MIT. See [LICENSE](LICENSE).

The models are not stored in this repository. Each has its own licence. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## How this was built

I keep years of notes, PDFs and saved articles on my Mac, and I wanted to ask them questions without uploading any of it to a cloud service.

I directed the work and made the product decisions. AI coding agents wrote most of the code. The first version came from Google's Antigravity. Later rounds were Claude subagents, with Claude Code coordinating them.

The interesting part was measuring it. The agents wrote their own test set as they built, and the app scored 91% on it. I also kept a private test set that the agents never saw: 120 questions over a separate set of documents, including questions that have no answer. On that set the same build answered about 20% correctly. The agents had tuned the app to their own test, not to the problem.

Breaking the private results down by stage showed where answers were lost. Search usually found the right passage, but the small extractive reader and a pile of hand-written rules threw many correct answers away. That is why the roadmap replaces them with a local model that must cite the sentences it uses. In an early test, a 4B local model roughly doubled the number of correct answers from the same passages.

The private test set stays private, so it can keep measuring honestly. The dev set described in [Evaluate it yourself](#evaluate-it-yourself) is the public one.
