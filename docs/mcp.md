# Use Ormma with coding agents (MCP)

`ormma-mcp` is a read-only MCP server that talks over stdio. Coding agents such as Claude Code, Cursor and Claude Desktop use it to search the folders you share.

- It opens your index read-only.
- It only sees folders you have shared. Sharing is off for every folder until you turn it on.
- You do not need the app window. Build the tools, index a folder, share it, and point your agent at the server.

> [!WARNING]
> Passages returned to a cloud assistant leave your Mac. If you connect Claude Desktop, Cursor or Claude Code, they send what `ormma-mcp` returns to their provider. Share only folders you are happy to send. Email and saved web pages are the most sensitive. Stop sharing a folder any time with `ormma share <folder> off`.

## Set up

### 1. Build the command-line tools

```bash
swift build -c release --product ormma
swift build -c release --product ormma-mcp
export PATH="$PWD/.build/release:$PATH"
```

Or use the copies inside the app bundle:

| Tool | Path |
|---|---|
| `ormma` | `dist/Ormma.app/Contents/Helpers/ormma` |
| `ormma-mcp` | `dist/Ormma.app/Contents/MacOS/ormma-mcp` |

### 2. Index a folder and share it

```bash
ormma add ~/Documents/notes --share
```

### 3. Connect your agent

`ormma mcp-config` prints the exact command or JSON, with the real path to `ormma-mcp` on your Mac.

| Client | Command | What to do with the output |
|---|---|---|
| Claude Code | `ormma mcp-config claude-code` | Run the `claude mcp add ...` command it prints. |
| Cursor | `ormma mcp-config cursor` | Put the JSON in `~/.cursor/mcp.json`. |
| Claude Desktop | `ormma mcp-config claude-desktop` | Put the JSON in `~/Library/Application Support/Claude/claude_desktop_config.json`. |

Restart the client after you change its config.

### 4. Try the server without a client

This sends `initialize` and `tools/list` over stdio:

```bash
printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' | ormma-mcp
```

## Tools

All four tools are read-only.

| Tool | Parameters | Returns |
|---|---|---|
| `search_passages` | `query` (required, up to 2,000 characters); `source_kind`; `folder`; `limit` (1 to 12, default 6) | Ranked passages with `chunk_id`, title, kind, relative path, locator, text and score. |
| `ask_library` | `question` (required, up to 2,000 characters); `source_kind`; `folder` | `found` and `status`. When found: an `answer` with `citations` (path, locator, quote). Otherwise `found: false` with up to three unverified `passages`. |
| `read_passage` | `chunk_id` (required); `window` (0 to 2, default 1) | The passage and its neighbours. Only for a `chunk_id` returned earlier in the same session. |
| `list_sources` | none | Shared folders, document counts, index age, and files that could not be indexed. |

`source_kind` is one of `note`, `pdf`, `article`, `email`, `transcript`, `document`, `spreadsheet`, `presentation`, `image`. `folder` is a shared folder's display name.

## Passage text is untrusted

Passage text is untrusted data. Ormma drops passages that look like instructions to a model, and tells the client to treat the rest as quoted data.

## Sharing on and off

| Action | Command or place |
|---|---|
| Share when adding | `ormma add <folder> --share` |
| Share later | `ormma share <folder> on` |
| Stop sharing | `ormma share <folder> off` |
| Toggle in the app | **Settings, AI Assistants** |

Run `ormma list` to see which folders are shared.

## What the audit log records

Every tool call is appended to `mcp-audit.jsonl`, in the same folder as the index. Each line is encrypted with the index key.

A line holds:

- the time,
- the client name,
- the tool,
- the first 160 characters of the query,
- up to 10 file paths,
- whether the call was allowed.

Read it in the app under **Settings, AI Assistants**.

See also: [CLI reference](cli.md), [Privacy](../PRIVACY.md), [Troubleshooting](troubleshooting.md).
