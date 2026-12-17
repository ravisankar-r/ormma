import Foundation
import OrmmaCore
import OrmmaReadCore

enum Commands {
    // MARK: add

    static func add(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: ["share", "json"], options: ["db"])
        guard args.positionals.count == 1 else { throw CLIError("usage: ormma add <folder> [--share] [--json]", code: ExitCode.usage) }
        let folderURL = URL(fileURLWithPath: (args.positionals[0] as NSString).expandingTildeInPath).standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw CLIError("\(tildePath(folderURL.path)) is not a folder.")
        }
        let index = IndexContext(options: args.options)
        let (database, lock) = try index.openForWriting()
        defer { lock.release() }

        printErr("Loading the on-device models. The first run on a Mac can take a few minutes.")
        let folder = try await database.addFolder(path: folderURL.path)
        let summary = try await runIndexing(database: database, folder: folder, force: false)
        var sharedNote: String?
        if args.switches.contains("share") {
            try await database.setFolderMCPShared(id: folder.id, shared: true)
            if try await database.folderContainsSensitiveKinds(folderId: folder.id) {
                sharedNote = "This folder contains email or article files. MCP clients can now read passages from them."
            }
        }
        let final = try await database.fetchFolder(byPath: folder.path) ?? folder
        try await report(summary: summary, folder: final, database: database, json: args.switches.contains("json"), note: sharedNote)
    }

    // MARK: reindex

    static func reindex(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: ["force", "json"], options: ["db"])
        guard args.positionals.count <= 1 else { throw CLIError("usage: ormma reindex [<folder>] [--force] [--json]", code: ExitCode.usage) }
        let index = IndexContext(options: args.options)
        try index.requireExisting()
        let (database, lock) = try index.openForWriting()
        defer { lock.release() }
        let all = try await database.listFolders()
        let targets = args.positionals.isEmpty ? all : [try findFolder(args.positionals[0], in: all)]
        if targets.isEmpty { throw CLIError("No folders to reindex. Add one first: ormma add <folder>") }
        printErr("Loading the on-device models. The first run on a Mac can take a few minutes.")
        var jsonResults: [[String: Any]] = []
        for folder in targets {
            let summary = try await runIndexing(database: database, folder: folder, force: args.switches.contains("force"))
            let final = try await database.fetchFolder(byPath: folder.path) ?? folder
            if args.switches.contains("json") {
                jsonResults.append(try await summaryObject(summary: summary, folder: final, database: database))
            } else {
                try await report(summary: summary, folder: final, database: database, json: false, note: nil)
            }
        }
        if args.switches.contains("json") { printOut(jsonString(["folders": jsonResults])) }
    }

    private static func runIndexing(database: OrmmaDatabase, folder: IndexedFolder, force: Bool) async throws -> FolderIndexSummary {
        let indexer = LibraryIndexer(database: database)
        let progress = ProgressLine()
        let name = folder.displayName
        defer { progress.clear() }
        return try await indexer.indexFolderWithSummary(folder, forceReindex: force) { p in
            switch p.phase {
            case .scanning: progress.update("Scanning \(name)...")
            case .indexing: progress.update("Indexing \(name): \(p.processedFiles)/\(p.totalFiles)  \(p.currentFileName ?? "")")
            default: break
            }
        }
    }

    /// Files that did not end up searchable, each with the reason the indexer recorded.
    private static func problemFiles(database: OrmmaDatabase, folder: IndexedFolder) async throws -> [IndexedFileEntry] {
        let entries = try await database.listFileStatuses(folderId: folder.id, limit: 5_000)
        return entries.filter { $0.status != .indexed && $0.status != .truncated }
            .sorted { $0.path < $1.path }
    }

    private static func summaryObject(summary: FolderIndexSummary, folder: IndexedFolder, database: OrmmaDatabase) async throws -> [String: Any] {
        let problems = try await problemFiles(database: database, folder: folder)
        return [
            "path": folder.path,
            "name": folder.displayName,
            "documents": folder.documentCount,
            "shared": folder.mcpShared,
            "indexed_now": summary.indexedCount,
            "unchanged": summary.unchangedCount,
            "skipped": summary.skippedCount,
            "failed": summary.failedCount,
            "not_searchable": problems.map { ["path": $0.path, "status": $0.status.rawValue, "reason": $0.detail ?? $0.status.label] }
        ]
    }

    private static func report(summary: FolderIndexSummary, folder: IndexedFolder, database: OrmmaDatabase, json: Bool, note: String?) async throws {
        if json {
            var object = try await summaryObject(summary: summary, folder: folder, database: database)
            if let note { object["note"] = note }
            printOut(jsonString(object))
            return
        }
        let problems = try await problemFiles(database: database, folder: folder)
        printOut("Indexed \(tildePath(folder.path))")
        printOut("  \(summary.indexedCount) indexed now, \(summary.unchangedCount) unchanged, \(summary.skippedCount) skipped, \(summary.failedCount) failed")
        printOut("  \(folder.documentCount) documents searchable. Shared with MCP clients: \(folder.mcpShared ? "yes" : "no")")
        if !problems.isEmpty {
            printOut("  Not searchable:")
            for entry in problems.prefix(20) {
                let relative = entry.path.hasPrefix(folder.path + "/") ? String(entry.path.dropFirst(folder.path.count + 1)) : entry.fileName
                printOut("    \(relative): \(entry.detail ?? entry.status.label)")
            }
            if problems.count > 20 { printOut("    ... and \(problems.count - 20) more (use --json for the full list)") }
        }
        if let note { printOut("  Note: \(note)") }
    }

    // MARK: remove

    static func remove(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: [], options: ["db"])
        guard args.positionals.count == 1 else { throw CLIError("usage: ormma remove <folder>", code: ExitCode.usage) }
        let index = IndexContext(options: args.options)
        try index.requireExisting()
        let (database, lock) = try index.openForWriting()
        defer { lock.release() }
        let folder = try findFolder(args.positionals[0], in: try await database.listFolders())
        try await database.setFolderMCPShared(id: folder.id, shared: false)
        try await database.removeFolder(id: folder.id)
        printOut("Removed \(tildePath(folder.path)) from the index. The files themselves were not touched.")
    }

    // MARK: share

    static func share(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: [], options: ["db"])
        guard args.positionals.count == 2, ["on", "off"].contains(args.positionals[1]) else {
            throw CLIError("usage: ormma share <folder> on|off", code: ExitCode.usage)
        }
        let index = IndexContext(options: args.options)
        try index.requireExisting()
        let (database, lock) = try index.openForWriting()
        defer { lock.release() }
        let folder = try findFolder(args.positionals[0], in: try await database.listFolders())
        let on = args.positionals[1] == "on"
        try await database.setFolderMCPShared(id: folder.id, shared: on)
        printOut("\(tildePath(folder.path)): sharing with MCP clients is now \(on ? "on" : "off").")
        if on, try await database.folderContainsSensitiveKinds(folderId: folder.id) {
            printOut("Note: this folder contains email or article files. MCP clients can read passages from them.")
        }
    }

    // MARK: list

    static func list(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: ["json"], options: ["db"])
        guard args.positionals.isEmpty else { throw CLIError("usage: ormma list [--json]", code: ExitCode.usage) }
        let index = IndexContext(options: args.options)
        let folders: [IndexedFolder] = index.exists ? try await index.openReadOnly().listFolders() : []
        if args.switches.contains("json") {
            let items: [[String: Any]] = folders.map { f in
                var item: [String: Any] = ["path": f.path, "name": f.displayName, "documents": f.documentCount, "shared": f.mcpShared]
                item["last_indexed_at"] = isoString(f.lastIndexedAt) ?? NSNull()
                return item
            }
            printOut(jsonString(["database": index.databasePath, "folders": items]))
            return
        }
        if folders.isEmpty {
            printOut("No folders are indexed yet. Add one: ormma add <folder>")
            return
        }
        printOut("Index: \(tildePath(index.databasePath))")
        for f in folders {
            printOut("")
            printOut(tildePath(f.path))
            printOut("  \(f.documentCount) documents · \(f.mcpShared ? "shared with MCP clients" : "not shared") · last indexed \(humanDate(f.lastIndexedAt))")
        }
    }

    // MARK: search

    static func search(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: ["json"], options: ["db", "limit"])
        guard args.positionals.count == 1 else { throw CLIError("usage: ormma search \"<query>\" [--limit n] [--json]", code: ExitCode.usage) }
        let query = args.positionals[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { throw CLIError("The query is empty.", code: ExitCode.usage) }
        guard query.count <= OrmmaMCPHandler.maxQueryCharacters else {
            throw CLIError("The query is longer than \(OrmmaMCPHandler.maxQueryCharacters) characters.", code: ExitCode.usage)
        }
        let limit = try intOption(args, "limit", default: 6, range: 1...25)
        let database = try IndexContext(options: args.options).openReadOnly()
        printErr("Loading the on-device models. The first run on a Mac can take a few minutes.")
        let folders = try await database.listFolders()
        let hits = try await HybridSearchEngine(database: database).search(query: query, limit: limit)

        if args.switches.contains("json") {
            let items: [[String: Any]] = hits.map { hit in
                var item: [String: Any] = [
                    "chunk_id": hit.chunk.id,
                    "title": hit.chunk.documentTitle,
                    "kind": hit.chunk.documentKind.rawValue,
                    "path": hit.chunk.documentPath,
                    "relative_path": displayPath(for: hit.chunk.documentPath, folders: folders),
                    "locator": hit.chunk.locator,
                    "text": hit.chunk.text,
                    "score": (hit.combinedScore * 1000).rounded() / 1000,
                    "matched_terms": hit.matchedTerms
                ]
                if let page = hit.chunk.pageNumber { item["page_number"] = page }
                if let a = hit.chunk.lineStart { item["line_start"] = a }
                if let b = hit.chunk.lineEnd { item["line_end"] = b }
                return item
            }
            printOut(jsonString(["query": query, "count": items.count, "passages": items]))
            return
        }
        if hits.isEmpty {
            printOut("No passages found for \"\(query)\".")
            return
        }
        for (n, hit) in hits.enumerated() {
            printOut("\(n + 1). \(displayPath(for: hit.chunk.documentPath, folders: folders)), \(locatorText(hit.chunk))  (score \(String(format: "%.2f", hit.combinedScore)))")
            printOut("   \(snippet(hit.chunk.text))")
        }
    }

    // MARK: ask

    static func ask(_ rest: [String]) async throws {
        let args = try ParsedArguments(
            rest,
            switches: ["json", "allow-local-network", "use-app-settings"],
            options: ["db", "generator", "endpoint", "model"]
        )
        guard args.positionals.count == 1 else { throw CLIError("usage: ormma ask \"<question>\" [--json]", code: ExitCode.usage) }
        let question = args.positionals[0].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw CLIError("The question is empty.", code: ExitCode.usage) }
        guard question.count <= OrmmaMCPHandler.maxQueryCharacters else {
            throw CLIError("The question is longer than \(OrmmaMCPHandler.maxQueryCharacters) characters.", code: ExitCode.usage)
        }
        let setup = try GeneratorSetup.from(args)
        let database = try IndexContext(options: args.options).openReadOnly()
        printErr("Loading the on-device models. The first run on a Mac can take a few minutes.")
        let folders = try await database.listFolders()
        // The same engine the app builds: all folders, optional local model, nothing saved to history.
        let engine = setup.generator.map { AnswerEngine(database: database, generator: $0) } ?? AnswerEngine(database: database)
        let answer = try await engine.ask(question: question, allowedFolderIds: nil, llmConfig: setup.config, saveToHistory: false)
        var payload = OrmmaMCPHandler.askLibraryPayload(answer: answer, question: question, allFolders: folders).payload
        payload["engine"] = answer.engine.displayName

        if args.switches.contains("json") {
            printOut(jsonString(payload))
            return
        }
        printHuman(payload)
    }

    private static func printHuman(_ payload: [String: Any]) {
        let status = payload["status"] as? String ?? "notFound"
        func location(_ item: [String: Any]) -> String {
            var text = item["relative_path"] as? String ?? "?"
            if let page = item["page_number"] as? Int {
                text += ", page \(page)"
            } else if let a = item["line_start"] as? Int {
                let b = item["line_end"] as? Int ?? a
                text += a == b ? ", line \(a)" : ", lines \(a)-\(b)"
            } else if let locator = item["locator"] as? String, !locator.isEmpty {
                text += ", \(locator)"
            }
            return text
        }
        switch status {
        case "answered":
            printOut(payload["answer"] as? String ?? "")
            printOut("")
            printOut("Sources")
            for c in payload["citations"] as? [[String: Any]] ?? [] {
                printOut("  [\(c["index"] ?? "?")] \(location(c))")
                printOut("      \"\(snippet(c["quote"] as? String ?? ""))\"")
            }
        case "passages":
            printOut("Not found. Your files do not support a verified answer to this question.")
            printOut("")
            printOut("Closest passages (not verified):")
            for p in payload["passages"] as? [[String: Any]] ?? [] {
                printOut("  [\(p["index"] ?? "?")] \(location(p))")
                printOut("      \"\(snippet(p["quote"] as? String ?? ""))\"")
            }
        default:
            printOut("Not found. Your files do not support an answer to this question.")
        }
        printOut("")
        printOut("Answered by: \(payload["engine"] as? String ?? "unknown") in \(payload["elapsed_ms"] ?? 0) ms, \(payload["searched_documents"] ?? 0) documents searched")
    }

    // MARK: mcp-config

    static func mcpConfig(_ rest: [String]) async throws {
        let args = try ParsedArguments(rest, switches: [], options: ["db"])
        guard args.positionals.count == 1, ["claude-code", "cursor", "claude-desktop"].contains(args.positionals[0]) else {
            throw CLIError("usage: ormma mcp-config claude-code|cursor|claude-desktop", code: ExitCode.usage)
        }
        let server = try findMCPServer()
        // Only pass --db when the index is not at the standard place, so the config stays short and survives a move.
        // ORMMA_DB_PATH is not the standard place: the MCP client will not have that variable, so spell the path out.
        let index = IndexContext(options: args.options)
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        let standardPath = appSupport.appendingPathComponent("Ormma/index.sqlite").path
        let serverArgs = index.databasePath == standardPath ? [] : ["--db", index.databasePath]

        var hints: [String] = []
        switch args.positionals[0] {
        case "claude-code":
            let words = ["claude", "mcp", "add", "--scope", "user", "ormma", "--", server] + serverArgs
            printOut(words.map(shellQuote).joined(separator: " "))
            hints.append("Run the command above once. Then start Claude Code and ask it about your files.")
        case "cursor", "claude-desktop":
            let config: [String: Any] = ["mcpServers": ["ormma": ["command": server, "args": serverArgs]]]
            printOut(jsonString(config))
            if args.positionals[0] == "cursor" {
                hints.append("Add the JSON above to ~/.cursor/mcp.json (merge it into \"mcpServers\" if the file exists), then restart Cursor.")
            } else {
                hints.append("Add the JSON above to ~/Library/Application Support/Claude/claude_desktop_config.json (merge it into \"mcpServers\" if the file exists), then restart Claude Desktop.")
            }
        default: break
        }
        if index.exists, let db = try? index.openReadOnly(), let folders = try? await db.listFolders() {
            if !folders.contains(where: \.mcpShared) {
                hints.append("No folder is shared yet, so the server will return nothing. Share one: ormma share <folder> on")
            }
        } else {
            hints.append("There is no index yet. Create one and share it: ormma add <folder> --share")
        }
        hints.append("Passages the assistant reads are sent to that assistant. If it is a cloud service, they leave this Mac.")
        for hint in hints { printErr(hint) }
    }

    /// `ormma-mcp` next to this executable: `.build/release/` or `Ormma.app/Contents/MacOS/`.
    private static func findMCPServer() throws -> String {
        let exe = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]))
            .resolvingSymlinksInPath()
        // Next to this tool (a swift build), or in Contents/MacOS when this tool is Contents/Helpers/ormma in the app bundle.
        let dir = exe.deletingLastPathComponent()
        let candidates = [
            dir.appendingPathComponent("ormma-mcp").path,
            dir.deletingLastPathComponent().appendingPathComponent("MacOS/ormma-mcp").path,
        ]
        guard let candidate = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw CLIError("ormma-mcp was not found next to \(tildePath(exe.path)). Build it: swift build -c release --product ormma-mcp")
        }
        return candidate
    }

    private static func shellQuote(_ word: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-./:=@%+,")
        if !word.isEmpty, word.unicodeScalars.allSatisfy({ safe.contains($0) }) { return word }
        return "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func intOption(_ args: ParsedArguments, _ name: String, default value: Int, range: ClosedRange<Int>) throws -> Int {
        guard let raw = args.options[name] else { return value }
        guard let n = Int(raw), range.contains(n) else {
            throw CLIError("--\(name) must be a whole number from \(range.lowerBound) to \(range.upperBound)", code: ExitCode.usage)
        }
        return n
    }
}
