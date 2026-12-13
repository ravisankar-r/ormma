# Ormma Privacy Policy

*Effective Date: December 2026*

Ormma is built so your files stay on your Mac.

## 1. No Telemetry or Accounts

- Ormma requires **no account**, **no sign-in**, and **no internet connection** to install, activate, index, or search.
- Ormma collects **no analytics, telemetry, crash reports, usage metrics, or file metadata**.
- Ormma contains **no third-party analytics SDKs, ad trackers, or remote crash reporters**.

## 2. Where Your Data Lives

- Ormma opens your original files **read-only** and never modifies or moves them.
- Ormma stores its local search index in `~/Library/Application Support/Ormma/`:
  - `index.sqlite`: AES-256-GCM encrypted document text, metadata, history, and HMAC-SHA256 blind-indexed search tokens (file permissions `0600`, excluded from Time Machine backups).
  - `index.sqlite.key`: 256-bit local encryption key generated on your Mac (`0600`, excluded from Time Machine backups).
  - `mcp-audit.jsonl`: Local append-only log of MCP requests made by AI assistants you explicitly connect (`0600`, excluded from Time Machine backups).
- Removing a folder in Ormma deletes its indexed passages and purges history entries referencing its files, then runs `VACUUM` and SQLite `secure_delete`.

## 3. When Any Network Connection Can Occur

By default, Ormma makes **no** network connections. The only two exceptions are strictly opt-in or user-initiated:

1. **Optional Local LLM (Ollama)**: If you turn on **Settings → Local Model**, Ormma connects **only** to loopback (`127.0.0.1`, `localhost`, or `::1`) with HTTP redirects and system proxies disabled. Before sending any passage, Ormma queries `/api/show` and blocks models that route to remote cloud hosts.
2. **Manual Update Check**: If you explicitly click **Help → Check for Updates…**, Ormma fetches `https://ormma.app/version.json` to compare the latest release version number. No device ID, license key, or library data is sent.

## 4. Optional AI Assistant Sharing (MCP)

- Every folder in Ormma has AI assistant sharing **off by default**.
- Only folders you explicitly toggle on in **Settings → AI Assistants** can be queried by `ormma-mcp`.
- If you connect a cloud AI assistant (such as Claude Desktop or Cursor) to `ormma-mcp`, the passages that assistant requests are sent by that assistant to its cloud provider under that provider's privacy policy and terms. Ormma logs every request locally so you can audit or revoke folder access at any time.

## 5. Purchases & Offline Licensing

- Checkout and tax handling are processed by our payment partner under their privacy policy.
- You receive a cryptographically signed Ed25519 license file (`.ormmalicense`) that Ormma verifies **100% offline** using an embedded public key. Ormma never phones home to validate your license.

## 6. Contact

Questions about privacy? Email **support@ormma.app**.
