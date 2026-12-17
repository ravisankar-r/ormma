# Ormma Privacy

Ormma is built so your files stay on your Mac.

## 1. No Telemetry or Accounts

- Ormma requires **no account**, **no sign-in**, and **no internet connection** to install, index, or search.
- Ormma collects **no analytics, telemetry, crash reports, usage metrics, or file metadata**.
- Ormma contains **no third-party analytics SDKs, ad trackers, or remote crash reporters**.

## 2. Where Your Data Lives

- Ormma opens your original files **read-only** and never modifies or moves them.
- Ormma stores its local search index in `~/Library/Application Support/Ormma/`:
  - `index.sqlite`: AES-256-GCM encrypted document text, metadata, history, and HMAC-SHA256 blind-indexed search tokens (file permissions `0600`, excluded from Time Machine backups).
  - `.index.sqlite.key` (a hidden file): 256-bit local encryption key generated on your Mac (`0600`, excluded from Time Machine backups).
  - `mcp-audit.jsonl`: Local append-only log of MCP requests made by AI assistants you explicitly connect (`0600`, excluded from Time Machine backups).
- Removing a folder in Ormma deletes its indexed passages and purges history entries referencing its files, then runs `VACUUM` and SQLite `secure_delete`.

## 3. When Any Network Connection Can Occur

Ormma makes **no** network connections by default, and it has no update check, licence check or telemetry. The only network traffic it can produce is:

1. **Optional local model server (Ollama or any OpenAI-compatible server)**: If you turn on **Settings → Local model**, Ormma connects **only** to loopback (`127.0.0.1`, `localhost`, or `::1`) with HTTP redirects, cookies, caching and system proxies disabled. It sends the server your question and the passages it found, nothing else. If you also switch on **Allow a model server on my local network**, it may connect to a private address you chose (10/8, 172.16/12, 192.168/16, 100.64/10, fe80::/10, fc00::/7, `.local`), and passages are then sent to that machine. Public addresses, and host names that resolve to public addresses, are always refused. For Ollama, Ormma queries `/api/show` first and blocks models that route to remote cloud hosts. An optional API key is kept in your Keychain. Ormma does not download models.
2. **Links you click**: Opening a URL that appears in one of your own documents, or the project page in the Help menu, hands that URL to your default browser. Ormma itself does not fetch it.

## 4. Optional AI Assistant Sharing (MCP)

- Every folder in Ormma has AI assistant sharing **off by default**.
- Only folders you explicitly toggle on in **Settings → AI Assistants** can be queried by `ormma-mcp`.
- If you connect a cloud AI assistant (such as Claude Desktop or Cursor) to `ormma-mcp`, the passages that assistant requests are sent by that assistant to its cloud provider under that provider's privacy policy and terms. Ormma logs every request locally so you can audit or revoke folder access at any time.

## 5. Open Source

Ormma is free, open-source software under the MIT licence. There is no purchase, licence key, account or trial limit. You can read, build and audit the code yourself.

## 6. Questions

Open an issue on the project's GitHub page. For anything security-sensitive, see `SECURITY.md`.
