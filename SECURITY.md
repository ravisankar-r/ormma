# Ormma Security Architecture & Verification

Ormma treats local files, emails, and saved web pages as untrusted input and makes every security claim independently verifiable on your Mac.

## 1. Security Model

| Layer | Protection |
| --- | --- |
| **Encryption at rest** | All stored document text, titles, authors, locators, and question history are encrypted with AES-256-GCM (`CryptoKit`) using a per-install 256-bit key (`.index.sqlite.key`, a hidden file, created atomically with `O_CREAT \| O_EXCL` at mode `0600`). |
| **Blind FTS5 index** | Full-text search uses SQLite contentless FTS5 (`content=''`, `contentless_delete=1`, `secure-delete=1`) storing only keyed HMAC-SHA256 tokens. Running `strings` on `index.sqlite` reveals no document plaintext. |
| **Sandboxed parsing** | Untrusted files (PDF, HTML, WebArchive, DOCX, RTF, RTFD, EML, EMLX) are parsed inside `OrmmaParser.xpc`, signed with `com.apple.security.app-sandbox = true` and **no** network or filesystem entitlements. It receives only a read-only `FileHandle`. If XPC crashes or times out (30s cap), Ormma fails closed and never falls back to unsandboxed parsing. |
| **Hidden-text & injection defense** | HTML/CSS hidden-text stripping removes `display:none`, `visibility:hidden`, `opacity:0`, `font-size:0`, white/transparent text, `clip`/`clip-path`, off-screen elements, `height:0; overflow:hidden`, and HTML `hidden` attributes (including CSS comment & HTML entity obfuscations). PDF extraction filters invisible render mode `3`, white-on-white, and micro-font text. `PromptInjectionGuard` strips adversarial directives (including zero-width Unicode obfuscations) before grounding or MCP output. |
| **ZIP-bomb & symlink containment** | `.docx` archives are inspected via their ZIP central directory before opening (rejecting missing EOCD, spoofed sizes, ZIP64, >25 MB expansion, >2,000 entries, or >80× ratio). Symlinks escaping the chosen root folder are skipped and logged. |
| **Local-only model server** | Requests to a local model server (Ollama or OpenAI-compatible) allow only `127.0.0.1`, `localhost`, or `::1` by default, plus private addresses if you opt in. Public addresses, and host names resolving to them, are always refused (resolved once per request). Proxies, cookies, caching and HTTP redirects are disabled. For Ollama it fails closed if `/api/show` cannot verify the model is local. |
| **Governed MCP (`ormma-mcp`)** | Opens `index.sqlite` strictly read-only (`SQLITE_OPEN_READONLY` + `PRAGMA query_only = ON`), enforces per-folder opt-in (default OFF), exposes relative paths only, restricts `read_passage` to chunk IDs returned in the same session, and appends every call atomically to `mcp-audit.jsonl`. |

### Threat Model Note: Local Key File
Ormma stores its 256-bit key in `.index.sqlite.key` (a hidden file, mode `0600`, excluded from Time Machine backups) rather than the macOS Keychain, so the separate `ormma-mcp` helper can run headlessly without repeated Keychain prompts.

The key sits **next to** the encrypted index, in the same folder. That protects against partial copies (for example, someone obtaining only `index.sqlite`) and against plaintext leaking into `strings`, Spotlight or backups of the index file alone. It does **not** protect against anyone or any process that can read the whole `~/Library/Application Support/Ormma/` folder: with both files they can decrypt the index. Ormma assumes your macOS user account is trusted, and relies on FileVault and your account permissions for the rest.

## 2. Verify It Yourself

### Verify No Background Network Connections
Launch Ormma, index a folder, ask questions, and run:
```bash
lsof -i -a -p "$(pgrep -x Ormma)"
```
Expected output: **empty** (no sockets unless you enabled a local model server, in which case only that server's address appears (`127.0.0.1` by default)). You can also verify with Little Snitch or Lulu.

### Verify No Plaintext in the Index Database
Index a folder containing a unique marker string like `ORMMA_CANARY_948271`, then check:
```bash
strings ~/Library/Application\ Support/Ormma/index.sqlite | grep -i "ORMMA_CANARY_948271"
```
Expected output: **empty** (exit code 1).

### Verify Code Signatures, Hardened Runtime & XPC Sandbox
```bash
codesign --verify --deep --strict --verbose=2 dist/Ormma.app
codesign -d --entitlements :- dist/Ormma.app/Contents/XPCServices/OrmmaParser.xpc
codesign -d --entitlements :- dist/Ormma.app/Contents/MacOS/ormma-mcp
```
Expected for `OrmmaParser.xpc`: `com.apple.security.app-sandbox = true`, no `network.client`, no `files.user-selected`.

### Verify Universal Architecture (Apple Silicon + Intel)
```bash
lipo -info dist/Ormma.app/Contents/MacOS/Ormma \
           dist/Ormma.app/Contents/MacOS/ormma-mcp \
           dist/Ormma.app/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser
```
Expected: `Architectures in the fat file: ... are: x86_64 arm64`.

## 3. Reporting a Vulnerability

Please report security issues through GitHub private vulnerability reporting: open the repository's **Security** tab and choose **Report a vulnerability**. Include reproduction steps and the commit you tested. Please do not file public issues for undisclosed vulnerabilities.

Ormma is maintained by one person in spare time, so there is no fixed response time. Reports are read and answered as soon as possible.
