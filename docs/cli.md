# Command-line reference

The three command-line tools: `ormma`, `ormma-mcp` and `ormma-eval`. Build steps for them are in [mcp.md](mcp.md#1-build-the-command-line-tools).

## `ormma`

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

### Notes

- `--db <path>` on any command uses another index file. The default is `~/Library/Application Support/Ormma/index.sqlite`, the same one the app uses.
- `--json` gives machine-readable output on `add`, `reindex`, `list`, `search` and `ask`. `ask --json` returns the same object as the `ask_library` MCP tool, plus an `engine` field.
- `<folder>` may be a path or the folder's display name.
- A file that cannot be read (a damaged PDF, a corrupt `.docx`) is skipped with a reason. `add` and `reindex` list these files. They do not stop the run.

### Generator flags for `ask`

`ask` uses no local model unless you choose one.

| Flag | Meaning |
|---|---|
| `--generator ollama\|openai\|apple` | Which kind of generator to use. |
| `--endpoint <url>` | The server URL. |
| `--model <name>` | The model name. `--generator openai` needs both `--endpoint` and `--model`. |
| `--allow-local-network` | Allow a private address. |
| `--use-app-settings` | Use the local model saved in the app's settings. |

```bash
ormma ask "What is the notice period in my lease?" --generator openai --endpoint http://127.0.0.1:8080/v1 --model my-model
```

### One writer at a time

- While the app runs, it owns the index.
- `add`, `remove`, `share` and `reindex` then stop with exit code 3 and change nothing.
- The same happens if another `ormma` command is writing.
- `list`, `search`, `ask` and `mcp-config` still work.
- Quit the app to use the writing commands.
- The lock is the file `index.sqlite.lock` next to the index.

### Exit codes

| Code | Meaning |
|---|---|
| 0 | ok |
| 1 | error |
| 2 | usage error |
| 3 | the index is in use |

## `ormma-mcp`

```
ormma-mcp [--db /path/to/index.sqlite]    read-only stdio MCP server
ormma-mcp --version
ormma-mcp --help
```

It speaks newline-delimited JSON-RPC 2.0 on stdin and stdout. Requests over 1 MB are refused. Tools and setup: [mcp.md](mcp.md).

## `ormma-eval`

```
ormma-eval                                 in-repo regression smoke test
ormma-eval ask --db <index.sqlite> --questions <in.jsonl> --out <out.jsonl>
ormma-eval devset --devset <dir> --out <dir>
```

Build it with `swift build -c release --product ormma-eval`. The smoke test (no arguments) checks that the answer path did not break. Its questions were written together with the code, so it says nothing about accuracy. `ask` and `devset` are documented in [eval-ask.md](eval-ask.md).

## Environment variables

| Variable | Effect |
|---|---|
| `ORMMA_DB_PATH` | Index file to use instead of the default. Read by the app, `ormma` and `ormma-mcp`. A `--db` flag wins. |
| `ORMMA_DISABLE_COREML` | Set to `1` to skip the Core ML models. Ormma falls back to built-in language embeddings and search quality drops. |
| `ORMMA_ANSWER_TRACE` | App only. A file path. The app appends one JSON line per answer, showing how it was chosen. Off by default. |
| `ORMMA_MODELS_DIR` | Debug builds only. Use this folder for the models. |
