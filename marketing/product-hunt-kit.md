# Ormma: Product Hunt & Launch Kit

Ready-to-paste copy, gallery blueprint, demo script, skeptical FAQ responses, and distribution posts for launching **Ormma 1.0** on Product Hunt, Hacker News, Reddit, and X/Mastodon.

---

## 1. Product Hunt Listing Copy

### Product Name
**Ormma**

### Tagline Options (verified ≤ 60 chars)
1. **Recommended (52 chars):** `Local Mac search with exact page citations, no cloud`
2. **Benefit-led (53 chars):** `Search your Mac's files offline, with exact citations`
3. **Anti-hallucination (58 chars):** `Local Mac search with exact page citations, or "not found"`

### Short Description (245 / 260 chars)
> Ormma indexes your Mac's local PDFs, notes, saved web pages, exported emails, and subtitle transcripts 100% on-device. Ask plain-language questions, click inline citations straight to the page or line, or opt in folders for Claude & Cursor via MCP.

### Topics (pick 3)
- `Mac`
- `Productivity`
- `Privacy` *(or `Artificial Intelligence`)*

### Pricing Badge
`Free options` (Free offline trial up to 250 files · $39 one-time perpetual Personal license · No subscription)

### Thumbnail Asset
- Ready at `marketing/assets/ph-icon-600.png` (600×600 PNG, Apple squircle icon).

---

## 2. Maker First Comment (Post immediately at 12:01 AM PT)

> Hi everyone. I'm Ravi, the developer behind Ormma.
>
> I wanted a way to search across thousands of local PDFs, Markdown notes, saved web articles, exported emails, and meeting transcripts on my Mac without uploading private folders to a cloud service or paying a monthly subscription. I also got tired of "chat with your docs" tools making up answers when the files didn't actually say what I asked.
>
> Ormma is a native Swift macOS app built around four choices:
>
> 1. **Offline by default.** No account, no telemetry, and no background network calls. You can check with Little Snitch or `lsof -i -a -p "$(pgrep -x Ormma)"`.
> 2. **Verifiable citations, or "not found."** Every answer includes inline citations (`[1]`, `[2]`) that open the exact PDF page in PDFKit, line range, email header, or transcript timestamp. When your files don't cover the specific item you asked about, Ormma declines to answer instead of pulling facts from a different item in the same document.
> 3. **Sandboxed parsing and encrypted index.** PDFs, exported emails, and web archives are parsed inside a zero-privilege App Sandbox XPC service (`OrmmaParser.xpc`). Extracted text and history are encrypted on disk with AES-256-GCM and excluded from Time Machine backups.
> 4. **Opt-in MCP for Claude Desktop, Cursor, and Claude Code.** Folder sharing starts off by default. Turn on only the folders you want an assistant to search. Access is read-only, paths are relative, prompt-injection text is stripped, and every request is written to a local audit log.
>
> Out of the box, Ormma answers in tens of milliseconds with no LLM download required, and optionally connects to local Ollama on `127.0.0.1`. The free trial covers your first 250 files (plus a 6-file sample library), and a perpetual offline license is $39 once, verified locally with Ed25519.
>
> One v1.0 scope note: Ormma indexes local folders (including `.eml`/`.emlx` email exports and `.vtt`/`.srt` transcripts), not live Mail.app databases or raw audio files. I kept v1.0 strictly read-only on user-selected folders so it never asks for Full Disk Access or bundles large speech models.
>
> Happy to answer technical questions about the blind FTS5 index, XPC sandboxing, scoping/abstention logic, or MCP setup.

---

## 3. 65-Second Demo Video Script & Storyboard

*(Record clean 1920×1080 or 2560×1600 macOS Sequoia screen capture with warm desktop wallpaper, Light Mode, crisp voiceover or subtle captions.)*

| Time | Visual | Voiceover / Caption |
| --- | --- | --- |
| **0:00–0:08** | Open Ormma fresh. Drag a mixed folder (PDFs, Markdown, emails, transcripts) onto the window. Indexing finishes fast. | *"Drop any folder on your Mac into Ormma: PDFs, Markdown, emails, web archives, transcripts. Everything stays on your machine."* |
| **0:08–0:22** | Ask a real question in the composer. Answer appears in <100 ms with highlighted passage + `[1]`. Press `⌘1`. Source Inspector opens straight to the exact PDF page in PDFKit. | *"Ask in plain language. Click `[1]` or press `⌘1` to jump straight to the exact page or line."* |
| **0:22–0:36** | Ask a near-miss / unanswerable question (property of Item A that only Item B has). Ormma displays honest abstention ("I couldn't find anything in your indexed files…") with collapsible partial mentions. | *"When your files don't actually support the answer, Ormma refuses to guess instead of hallucinating."* |
| **0:36–0:50** | Open Settings (`⌘,`) → AI Assistants. Toggle ONE folder ON, click **Install for Claude Desktop**, show the live **Recent MCP Access Log**. | *"Want Claude Desktop or Cursor to search one folder? Sharing starts off by default. Turn it on per folder, and watch every call in the local audit log."* |
| **0:50–1:05** | Quick split: Terminal showing `lsof -i -a -p $(pgrep -x Ormma)` (empty) and `strings index.sqlite` (encrypted). End card: Ormma icon + *"Free offline trial · $39 once · ormma.app"*. | *"Encrypted on disk, sandboxed parsing, no cloud. Try Ormma free at ormma.app."* |

---

## 4. 5-Slide Product Hunt Gallery Blueprint (`1270×760` PNGs)

Use warm paper `#FAF7F2` canvas, `#191613` serif headline at top, crisp macOS window shadow:

1. **Slide 1 (Hero):** *"Search your Mac's files. Exact citations, no cloud."* Visual: Main Ormma window showing an answered question with highlighted span and PDFKit Source Inspector open on the right.
2. **Slide 2 (Honest Abstention):** *"Says 'not found' instead of guessing."* Visual: Side-by-side showing a near-miss question declined with collapsible Weak Matches (closed by default).
3. **Slide 3 (Governed MCP):** *"Opt-in search for Claude Desktop, Cursor & Claude Code."* Visual: Settings → AI Assistants showing per-folder toggles (off by default), one-click Install button, and live MCP Access Log.
4. **Slide 4 (Verifiable Security):** *"Encrypted index. Sandboxed parsing. No network."* Visual: Settings → Privacy & Index paired with a Terminal snippet (`lsof` empty, `codesign` showing `OrmmaParser.xpc` App Sandbox).
5. **Slide 5 (Native Mac App, Sold Once):** *"Native Swift for macOS 15+. $39 once, no subscription."* Visual: Format badges (`.pdf`, `.md`, `.eml`, `.html`, `.docx`, `.vtt`, `.srt`, `.rtf`), keyboard shortcuts (`⌘K`, `⌘1–⌘4`, `⌘O`), and offline Ed25519 `.ormmalicense` drag-and-drop.

---

## 5. Skeptical Commenter FAQ Cheat-Sheet

- **"How is this different from Spotlight or Raycast?"**
  Spotlight matches filenames and keywords and hands you a list of files to open and scrub through. Ormma retrieves the exact answering passage across PDFs, exported emails, transcripts, and notes, checks that the passage actually answers the item and property you asked about, cites the exact page/line/timestamp inline, and exposes opt-in governed MCP tools to Claude and Cursor.
- **"How do I know it really doesn't phone home?"**
  Run `lsof -i -a -p "$(pgrep -x Ormma)"` or watch it in Little Snitch. You'll see no outbound sockets by default. Even license activation is verified offline using an embedded Ed25519 public key. The only optional network features are loopback-only Ollama (`127.0.0.1`) and a manual `Help → Check for Updates…` menu item that never runs on its own.
- **"Wait, if I use MCP with Claude Desktop, doesn't data go to Anthropic?"**
  Yes, and Ormma says so right in Settings before you toggle a folder on. Every folder starts **off**. When you opt in a folder, `ormma-mcp` returns only passages Claude requests from that folder, with relative paths, prompt-injection stripping, and a local audit log. Ormma itself still makes no background network calls.
- **"Why macOS 15+ only?"**
  Ormma uses modern SwiftUI inspector/navigation APIs, Apple's on-device `NaturalLanguage` multilingual embeddings, `Vision` OCR, and `CryptoKit` native to macOS Sequoia, keeping the universal DMG at **6.2 MB** with no Electron or bundled Python runtime.
- **"Why not a subscription?"**
  Your files are already on your disk and search runs on your Mac, so there are no cloud API bills to pass on as a subscription.

---

## 6. Distribution Posts (Launch Day & Launch Week)

### Show HN (Hacker News)
**Title:** `Show HN: Ormma, a local encrypted macOS answer engine with citations and MCP`

**Body:**
> I built Ormma, a native Swift macOS (15+) answer engine that indexes local folders (Markdown, PDFs with Vision OCR, HTML/WebArchive, EML/EMLX, VTT/SRT, RTF/DOCX) entirely on-device.
>
> A few technical details that might interest HN:
> - **Encrypted SQLite + blind FTS5**: Document text, titles, and history are AES-256-GCM encrypted (local `0600` key with atomic `O_CREAT|O_EXCL` creation and key-canary verification). Full-text search runs on contentless SQLite FTS5 (`content=''`, `contentless_delete=1`, `secure-delete=1`) storing only keyed HMAC-SHA256 Porter-stemmed tokens plus blind scope tokens so folder/kind/MCP filtering runs natively inside FTS5.
> - **Sandboxed XPC parsing**: Untrusted formats are handed as already-opened read-only `FileHandle`s to `OrmmaParser.xpc` (App Sandbox enabled, no network or filesystem entitlements, fail-closed on crash/timeout). HTML stripping removes CSS-hidden text (including CSS comments, entity-encoded styles, off-screen/white text) and PDF parsing strips render-mode-3/white-on-white hidden text.
> - **Structural item scoping & honest abstention**: Uses hybrid blind FTS5 + Apple's on-device `NaturalLanguage` embeddings with token-level MaxSim reranking and pure structural block/card scoping so questions about Item A don't get answered with a date or price from Item B in the same document.
> - **Governed MCP (`ormma-mcp`)**: Separate thin read-only binary linking only the read-side library, opt-in per folder (off by default), session-scoped `read_passage`, prompt-injection guard, and POSIX `O_APPEND` audit log.
>
> Free offline trial up to 250 files (plus a built-in sample library), $39 one-time offline Ed25519 license. Would love critical feedback on the architecture or retrieval edge cases: https://ormma.app

### Reddit (`r/macapps`, `r/ObsidianMD`, `r/ClaudeAI`, `r/LocalLLaMA`)
- **`r/macapps` angle:** Native SwiftUI/AppKit (not Electron), Universal arm64+x86_64, one-time $39 license, no subscription, offline trial up to 250 files, PDFKit jump-to-page Source Inspector.
- **`r/ClaudeAI` angle:** Local MCP bridge (`ormma-mcp`) for Claude Desktop & Claude Code: per-folder opt-in (off by default), prompt-injection defense on emails and saved web pages, live local audit log, one-click config install with `.bak` backup.
- **`r/ObsidianMD` angle:** Point Ormma at your Obsidian vault along with PDFs and exported emails. Strictly read-only (never touches your vault), instant citations with line numbers, and Markdown footnote copy (`⌘⇧C`).
- **`r/LocalLLaMA` angle:** Works fast without an LLM, and optionally connects to local Ollama on `127.0.0.1`. Fails closed on `/api/show` if a model routes to a remote host, and verifies every generated claim against a verbatim quote from the cited passage.

### X / Mastodon Launch Thread (4 posts)
1. **Hook:** I wanted to search across my Mac's PDFs, notes, emails, and transcripts without uploading private folders to the cloud or paying $20/mo. I built Ormma, a native macOS app that answers locally with exact page citations, or says "not found."
2. **Trust:** Ask a question across your PDFs, Markdown notes, emails, saved articles, and transcripts. Press `⌘1` to jump straight to the exact PDF page or line. If your files don't answer what you asked, Ormma says so instead of guessing.
3. **Security + MCP:** Under the hood: AES-256-GCM encrypted SQLite with HMAC blind FTS5, an App-Sandboxed XPC parser (`OrmmaParser.xpc`) with no network or filesystem entitlements, and an opt-in read-only MCP server for Claude Desktop, Cursor, and Claude Code (off by default, with a local audit log).
4. **CTA:** Free offline trial for up to 250 files (plus a built-in sample library), or $39 once for a perpetual offline license. No account or subscription: https://ormma.app
