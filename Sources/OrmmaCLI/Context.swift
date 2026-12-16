import Foundation
import OrmmaCore
import OrmmaLLM

/// The index a command works on, and how to open it.
struct IndexContext {
    let databasePath: String

    init(options: [String: String]) {
        if let db = options["db"], !db.isEmpty {
            let expanded = (db as NSString).expandingTildeInPath
            databasePath = URL(fileURLWithPath: expanded).standardizedFileURL.path
        } else {
            // Same default as the app. ORMMA_DB_PATH overrides it, for the app, ormma-mcp and this tool alike.
            databasePath = OrmmaDatabase.defaultDatabaseURL().path
        }
    }

    var exists: Bool { FileManager.default.fileExists(atPath: databasePath) }

    /// For commands that change an existing folder: stop with a clear message before taking the lock.
    func requireExisting() throws {
        guard exists else {
            throw CLIError("No index at \(tildePath(databasePath)). Add a folder first: ormma add <folder>")
        }
    }

    /// Read-only open, as `ormma-mcp` does it. Safe while the app runs.
    func openReadOnly() throws -> OrmmaDatabase {
        try requireExisting()
        do {
            return try OrmmaDatabase(path: databasePath, readOnly: true)
        } catch {
            throw CLIError("Cannot open the index at \(tildePath(databasePath)): \(error.localizedDescription)")
        }
    }

    /// Takes the write lock, then opens the index for writing. The lock lives as long as the returned value.
    func openForWriting() throws -> (database: OrmmaDatabase, lock: IndexWriteLock) {
        let lock: IndexWriteLock
        switch IndexWriteLock.acquire(databasePath: databasePath, owner: .cli) {
        case .acquired(let l):
            lock = l
        case .busy(let holder):
            throw CLIError(
                """
                The index at \(tildePath(databasePath)) is in use by \(holder).
                ormma does not write to an index while another process owns it. Nothing was changed.
                Quit the app (or wait for the other command to finish), then run this again.
                Searching and listing still work meanwhile.
                """,
                code: ExitCode.busy
            )
        case .unavailable(let reason):
            throw CLIError("Cannot create the lock file next to the index (\(reason)). Nothing was changed.")
        }
        do {
            return (try OrmmaDatabase(path: databasePath), lock)
        } catch {
            throw CLIError("Cannot open the index at \(tildePath(databasePath)): \(error.localizedDescription)")
        }
    }
}

/// Finds a folder given as a path or as its display name.
func findFolder(_ spec: String, in folders: [IndexedFolder]) throws -> IndexedFolder {
    let expanded = (spec as NSString).expandingTildeInPath
    let absolute = URL(fileURLWithPath: expanded).standardizedFileURL.path
    if let hit = folders.first(where: { $0.path == absolute }) { return hit }
    // The index stores the path the folder was added with. Compare resolved paths too (/var vs /private/var).
    let resolved = URL(fileURLWithPath: absolute).resolvingSymlinksInPath().path
    if let hit = folders.first(where: { URL(fileURLWithPath: $0.path).resolvingSymlinksInPath().path == resolved }) { return hit }
    let byName = folders.filter { $0.displayName == spec }
    if byName.count == 1 { return byName[0] }
    if byName.count > 1 {
        throw CLIError("\(byName.count) folders are named \"\(spec)\". Use the full path.")
    }
    throw CLIError("\"\(spec)\" is not an indexed folder. See: ormma list")
}

/// The local model for `ormma ask`. Off unless a flag asks for it.
struct GeneratorSetup {
    var config = LocalLLMConfig(preferAppleFoundationModels: false)
    var generator: LocalLLMClient?

    /// `--generator none|ollama|openai|apple`, `--endpoint`, `--model`, `--allow-local-network`, `--use-app-settings`.
    static func from(_ args: ParsedArguments) throws -> GeneratorSetup {
        var setup = GeneratorSetup()
        if args.switches.contains("use-app-settings") {
            // Read the settings the app saved (its preferences domain). Read-only; the Keychain key is not read.
            guard let defaults = UserDefaults(suiteName: "app.ormma.mac"),
                  defaults.bool(forKey: "ormma.llm.enabled") else {
                printErr("ormma: the app has no local model enabled; answering without one.")
                return setup
            }
            setup.config.enabled = true
            setup.config.endpointURL = defaults.string(forKey: "ormma.llm.endpoint") ?? setup.config.endpointURL
            setup.config.modelName = defaults.string(forKey: "ormma.llm.model") ?? setup.config.modelName
            setup.config.serverKind = defaults.string(forKey: "ormma.llm.kind").flatMap(LocalModelServerKind.init(rawValue:)) ?? .ollama
            setup.config.allowLocalNetwork = defaults.bool(forKey: "ormma.llm.allowLocalNetwork")
            setup.config.preferAppleFoundationModels = defaults.bool(forKey: "ormma.llm.preferAppleFM")
            setup.generator = LocalLLMClient()
            try setup.checkEndpoint()
            return setup
        }
        let kind = args.options["generator"] ?? "none"
        switch kind {
        case "none":
            return setup
        case "apple":
            setup.config.enabled = true
            setup.config.preferAppleFoundationModels = true
        case "ollama", "openai":
            setup.config.enabled = true
            if kind == "openai" {
                guard let endpoint = args.options["endpoint"], !endpoint.isEmpty,
                      let model = args.options["model"], !model.isEmpty else {
                    throw CLIError("--generator openai needs --endpoint <url> and --model <name>", code: ExitCode.usage)
                }
                setup.config.serverKind = .openaiCompatible
                setup.config.endpointURL = endpoint
                setup.config.modelName = model
            } else {
                setup.config.serverKind = .ollama
                if let endpoint = args.options["endpoint"], !endpoint.isEmpty { setup.config.endpointURL = endpoint }
                if let model = args.options["model"], !model.isEmpty { setup.config.modelName = model }
            }
            setup.config.allowLocalNetwork = args.switches.contains("allow-local-network")
            try setup.checkEndpoint()
        default:
            throw CLIError("--generator must be none, ollama, openai or apple", code: ExitCode.usage)
        }
        setup.generator = LocalLLMClient()
        return setup
    }

    private func checkEndpoint() throws {
        guard !config.preferAppleFoundationModels, config.validatedEndpointURL == nil else { return }
        throw CLIError(
            "The model endpoint must be on this Mac (127.0.0.1, localhost or ::1). Use --allow-local-network to allow a private network address.",
            code: ExitCode.usage
        )
    }
}
