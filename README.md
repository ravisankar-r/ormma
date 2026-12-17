# Ormma

Ask questions of your own files. Answers quote the file, page and line, or say "not found". Nothing leaves your Mac.

[![CI](https://github.com/ravisankar-r/ormma/actions/workflows/ci.yml/badge.svg)](https://github.com/ravisankar-r/ormma/actions/workflows/ci.yml)
[![MIT licence](https://img.shields.io/badge/licence-MIT-blue)](LICENSE)
![macOS 15+](https://img.shields.io/badge/macOS-15%2B-lightgrey)
![Swift 6.1](https://img.shields.io/badge/Swift-6.1-orange)

![Ormma answering a question with a verified quote from a text file, cited by file and line](docs/images/ormma-answer.png)

> [!NOTE]
> Early, spare-time project. Search finds the passage with the answer for about 6 in 10 questions, but written answers are right only about 21% of the time on the dev set today. See [Status](#status).

## What it does

- **Private:** nothing leaves your Mac. No account. No telemetry.
- **Cited:** every answer shows file, page and line, or says "not found".
- **Many file types:** notes, PDFs, web pages, email, Office files, spreadsheets, images and more. [Full list](docs/file-types.md).
- **Your own model (optional):** Ollama, LM Studio or llama.cpp can write short answers. Ormma checks each claim against a quote from your files.
- **For coding agents:** an MCP server (`ormma-mcp`) for Claude Code, Cursor and Claude Desktop.

## Status

Measured on the dev set (202 questions over 75 public documents) with the built-in reader and no local model.

| Measure | Result |
|---|---|
| Answer passage in the top 5 search results | about 6 in 10 questions |
| Built-in answers right | 33 of 157 answerable questions (21%) |
| Correct "not found" | 42 of 45 unanswerable questions |
| Wrong answer to an unanswerable question | 3 in 202 |

No local model has been measured on the dev set yet, so there are no numbers for them.

Written answers are the weak part. A new answer step that uses a local model and cites sentences is in progress (see [ROADMAP.md](ROADMAP.md)). Details: [docs/devset-baseline-v1.md](docs/devset-baseline-v1.md).

## Get started

| Need | Detail |
|---|---|
| macOS | 15 or later |
| Xcode / Swift | Xcode 16.3 or later, or the matching Command Line Tools. Swift 6.1 (`Package.swift` says `swift-tools-version: 6.1`). Check with `swift --version`. |
| CPU | Apple Silicon or Intel |
| Disk | About 270 MB for the models, plus space for the build |

```bash
git clone https://github.com/ravisankar-r/ormma.git
cd ormma
scripts/fetch-models.sh
scripts/build-app.sh --host-only
open dist/Ormma.app
```

In the app:

1. Choose **File, Add Folder to Library** (Shift-Command-O) and pick a folder of notes, PDFs or other files. Or click **Load Sample Library** on the first screen.
2. Wait for indexing to finish.
3. Type a question in the box and press Return.

Success looks like this: the answer appears with numbered citations such as `[1]`. Click one to see the exact passage, its file and its page or lines.

> [!TIP]
> The first time the models load, Core ML compiles them for your Mac. On an Intel Mac this can take a long time. See [Troubleshooting](docs/troubleshooting.md).

More: [getting the models](docs/models.md) (download, export, offline zip, build notes). `fetch-models.sh` downloads a zip of about 240 MB. `build-app.sh` builds in release mode and signs with an ad-hoc signature, so you need no Apple developer account.

## Two ways to use it

| The app | Coding agents (MCP) |
|---|---|
| Add a folder, type a question, read the cited answer. | Index and share a folder, then connect your agent to `ormma-mcp`. |
| Optional: **Settings, Local Model**, press **Detect**, pick a server. | `ormma add ~/Documents/notes --share` |
| Optional: `ollama serve` then `ollama pull qwen3:4b-instruct-2507` | `ormma mcp-config claude-code` |
| [docs/local-models.md](docs/local-models.md) | [docs/mcp.md](docs/mcp.md) |

## How it works

```mermaid
flowchart LR
    A["Files on your Mac"] --> B["Parse and chunk: sandboxed helper, OCR for scans and images"]
    B --> C["Encrypted SQLite index"]
    C --> D["Keyword + vector search"]
    D --> E["Answer step"]
    E --> F["Cited answer, or not found"]
    M["Optional local model"] -.-> E
```

- Each passage remembers its file, page or line range.
- The index is encrypted. Search tokens are keyed hashes, so the file holds no plain text.
- Search runs keywords and vectors (multilingual-e5-small, Core ML), then fuses and re-ranks.
- Every answer is shown with the verbatim quote it came from.

More: [docs/architecture.md](docs/architecture.md).

## Privacy

```mermaid
flowchart LR
    subgraph mac ["Your Mac"]
        APP["Ormma app"]
        CLI["ormma CLI"]
        IDX["Encrypted index"]
        LLM["Optional local model server"]
        MCP["ormma-mcp"]
        APP --> IDX
        CLI --> IDX
        MCP --> IDX
        APP --> LLM
    end
    AGENT["Cloud coding agent"] -.->|"only passages from folders you share"| MCP
```

- No background connections, no update check, no telemetry.
- The only traffic Ormma can create is a request to the local model server you configure.
- Your files are opened read-only and never changed.

> [!WARNING]
> Passages returned to a cloud assistant leave your Mac. Share only folders you are happy to send.

Read [PRIVACY.md](PRIVACY.md) (where data lives, the key file, commands to check it yourself) and [SECURITY.md](SECURITY.md) (how to report a vulnerability).

## Learn more

| Page | What it covers |
|---|---|
| [docs/models.md](docs/models.md) | Getting the Core ML models, and the integrity check |
| [docs/local-models.md](docs/local-models.md) | Ollama, LM Studio, llama.cpp; network rules |
| [docs/mcp.md](docs/mcp.md) | MCP server setup, tools, audit log |
| [docs/cli.md](docs/cli.md) | `ormma`, `ormma-mcp`, `ormma-eval`, environment variables |
| [docs/file-types.md](docs/file-types.md) | What is indexed, what is skipped, limits |
| [docs/architecture.md](docs/architecture.md) | Pipeline, modules, how each stage works |
| [docs/eval-ask.md](docs/eval-ask.md) | Evaluate it yourself with `ormma-eval` |
| [docs/devset-baseline-v1.md](docs/devset-baseline-v1.md) | Dev-set numbers |
| [docs/troubleshooting.md](docs/troubleshooting.md) | Problems, fixes, uninstall |
| [PRIVACY.md](PRIVACY.md), [SECURITY.md](SECURITY.md) | Privacy and security |
| [ROADMAP.md](ROADMAP.md), [CHANGELOG.md](CHANGELOG.md) | Plans and history |

## Contributing

Issues and pull requests are welcome. Run `swift test` before you send a change. Tests that need the models skip themselves when `Models/` is missing.
Keep the privacy rules: no network code in `OrmmaReadCore` or `OrmmaCore`, and nothing that sends a file's text anywhere but the local index.

## Licence

MIT. See [LICENSE](LICENSE).
The models are not stored in this repository. Each has its own licence. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## How this was built

I keep years of notes, PDFs and saved articles on my Mac, and I wanted to ask them questions without uploading any of it to a cloud service.

I directed the work and made the product decisions. AI coding agents wrote most of the code. The first version came from Google's Antigravity. Later rounds were Claude subagents, with Claude Code coordinating them.

The interesting part was measuring it. The agents wrote their own test set as they built, and the app scored 91% on it. I also kept a private test set that the agents never saw: 120 questions over a separate set of documents, including questions that have no answer. On that set the same build answered about 20% correctly. The agents had tuned the app to their own test, not to the problem.

Breaking the private results down by stage showed where answers were lost. Search usually found the right passage, but the small extractive reader and a pile of hand-written rules threw many correct answers away. That is why the roadmap replaces them with a local model that must cite the sentences it uses. In an early test, a 4B local model roughly doubled the number of correct answers from the same passages.

The private test set stays private, so it can keep measuring honestly. The dev set described in [Evaluate it yourself](docs/eval-ask.md#evaluate-it-yourself-short-version) is the public one.
