import Darwin
import Foundation
import OrmmaCore
import OrmmaLLM

/// `ormma-eval ask`: headless, read-only question runner over an existing index.
/// See docs/eval-ask.md.
enum AskCommand {
    private struct Options {
        var dbPath = ""
        var questionsPath = ""
        var outPath = ""
        var tracePath: String?
        var mode = "app"
        var generator = "none"
        var endpoint: String?
        var model: String?
    }

    static func usage() -> String {
        """
        Usage: ormma-eval ask --db <index.sqlite> --questions <in.jsonl> --out <out.jsonl>
                              [--trace <trace.jsonl>] [--mode app|mcp] [--generator none|ollama|openai|apple]
                              [--endpoint <url> --model <name>]
        Questions: one JSON object per line: {"id": "...", "question": "..."}
        Output:    one line per question: {"id", "elapsed_s", "payload"} or {"id", "error"}
        """
    }

    static func run(_ args: [String]) async -> Int32 {
        var o = Options()
        var i = 0
        func value() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--db": o.dbPath = value() ?? ""
            case "--questions": o.questionsPath = value() ?? ""
            case "--out": o.outPath = value() ?? ""
            case "--trace": o.tracePath = value()
            case "--mode": o.mode = value() ?? ""
            case "--generator": o.generator = value() ?? ""
            case "--endpoint": o.endpoint = value()
            case "--model": o.model = value()
            case "-h", "--help":
                print(usage()); return 0
            default:
                fputs("ormma-eval ask: unknown argument \(args[i])\n\(usage())\n", stderr); return 2
            }
            i += 1
        }
        guard !o.dbPath.isEmpty, !o.questionsPath.isEmpty, !o.outPath.isEmpty,
              ["app", "mcp"].contains(o.mode), ["none", "ollama", "openai", "apple"].contains(o.generator) else {
            fputs(usage() + "\n", stderr); return 2
        }
        if o.mode == "mcp" && o.generator != "none" {
            fputs("ormma-eval ask: --mode mcp never uses a generator (ormma-mcp builds AnswerEngine without one)\n", stderr)
            return 2
        }

        let questions: [(id: Any, question: String)]
        do {
            let text = try String(contentsOfFile: o.questionsPath, encoding: .utf8)
            var parsed: [(Any, String)] = []
            for (n, line) in text.split(whereSeparator: \.isNewline).enumerated() {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty { continue }
                guard let obj = try JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
                      let id = obj["id"], let q = obj["question"] as? String else {
                    fputs("ormma-eval ask: bad question line \(n + 1)\n", stderr); return 2
                }
                parsed.append((id, q))
            }
            questions = parsed
        } catch {
            fputs("ormma-eval ask: cannot read questions: \(error.localizedDescription)\n", stderr); return 2
        }

        // Exactly as ormma-mcp opens the index (read-only, low memory) or as the app opens it (full).
        let isMCP = o.mode == "mcp"
        let database: OrmmaDatabase
        do {
            database = try OrmmaDatabase(path: o.dbPath, readOnly: true, lowMemoryMode: isMCP)
        } catch {
            fputs("ormma-eval ask: cannot open index: \(error.localizedDescription)\n", stderr); return 1
        }

        let engine: AnswerEngine
        var llmConfig = LocalLLMConfig(preferAppleFoundationModels: false)
        if isMCP {
            // MCPServer.init: lowMemoryShared embedder, no generator.
            engine = AnswerEngine(database: database, embedder: .lowMemoryShared)
        } else {
            switch o.generator {
            case "ollama", "openai":
                guard configureLocalModel(&llmConfig, generator: o.generator, endpoint: o.endpoint, model: o.model, tool: "ask") else { return 2 }
                engine = AnswerEngine(database: database, generator: LocalLLMClient())
            case "apple":
                llmConfig.preferAppleFoundationModels = true
                engine = AnswerEngine(database: database, generator: LocalLLMClient())
            default:
                // AppState passes a client; with neither switch on it is never used. Pass none so nothing can call it.
                engine = AnswerEngine(database: database)
            }
        }

        let allFolders: [IndexedFolder]
        do { allFolders = try await database.listFolders() } catch {
            fputs("ormma-eval ask: cannot list folders: \(error.localizedDescription)\n", stderr); return 1
        }
        // ormma-mcp only sees folders marked shared; the app sees everything.
        let sharedFolders = allFolders.filter(\.mcpShared)
        let allowedFolderIds: Set<Int64>? = isMCP ? Set(sharedFolders.map(\.id)) : nil

        guard FileManager.default.createFile(atPath: o.outPath, contents: nil),
              let outHandle = FileHandle(forWritingAtPath: o.outPath) else {
            fputs("ormma-eval ask: cannot write \(o.outPath)\n", stderr); return 1
        }
        var traceHandle: FileHandle?
        if let tp = o.tracePath {
            guard FileManager.default.createFile(atPath: tp, contents: nil),
                  let h = FileHandle(forWritingAtPath: tp) else {
                fputs("ormma-eval ask: cannot write \(tp)\n", stderr); return 1
            }
            traceHandle = h
        }

        if isMCP {
            CoreMLBiEncoder.shared.prewarm()
        }

        func emit(_ obj: [String: Any], to h: FileHandle) {
            let clean = sanitize(obj)
            if let data = try? JSONSerialization.data(withJSONObject: clean, options: [.sortedKeys, .withoutEscapingSlashes]) {
                h.write(data); h.write(Data("\n".utf8))
            }
        }

        var failures = 0
        for (id, rawQuestion) in questions {
            let t0 = DispatchTime.now()
            let trace: AnswerTrace? = traceHandle == nil ? nil : AnswerTrace()
            do {
                let cleaned = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { throw NSError(domain: "ask", code: 1, userInfo: [NSLocalizedDescriptionKey: "question is empty"]) }
                guard cleaned.count <= OrmmaMCPHandler.maxQueryCharacters else {
                    throw NSError(domain: "ask", code: 2, userInfo: [NSLocalizedDescriptionKey: "question exceeds \(OrmmaMCPHandler.maxQueryCharacters) characters"])
                }
                let payload: [String: Any]
                if isMCP && sharedFolders.isEmpty {
                    payload = OrmmaMCPHandler.noSharedFoldersPayload(question: cleaned)
                    trace?.finishNoEngine(rule: "no_shared_folders")
                } else {
                    let answer: AnswerResult = try await AnswerTrace.$current.withValue(trace) {
                        try await engine.ask(
                            question: cleaned,
                            allowedFolderIds: allowedFolderIds,
                            llmConfig: llmConfig,
                            saveToHistory: false
                        )
                    }
                    payload = OrmmaMCPHandler.askLibraryPayload(answer: answer, question: cleaned, allFolders: allFolders).payload
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000_000.0
                emit(["id": id, "elapsed_s": elapsed, "payload": payload], to: outHandle)
                if let trace, let traceHandle {
                    var line = trace.jsonObject()
                    line["id"] = id
                    line["question"] = cleaned
                    line["mode"] = o.mode
                    line["generator_setting"] = o.generator
                    line["elapsed_s"] = elapsed
                    if let outcome = line["outcome"] as? [String: Any] {
                        line["engine"] = outcome["engine"]
                        line["deciding_rule"] = outcome["rule"]
                        line["status"] = outcome["status"]
                    }
                    line["payload_status"] = payload["status"]
                    emit(line, to: traceHandle)
                }
            } catch {
                failures += 1
                emit(["id": id, "error": error.localizedDescription], to: outHandle)
                if let trace, let traceHandle {
                    emit(["id": id, "mode": o.mode, "error": error.localizedDescription, "partial": trace.jsonObject()], to: traceHandle)
                }
            }
        }
        try? outHandle.close()
        try? traceHandle?.close()
        fputs("ormma-eval ask: \(questions.count) questions, \(failures) failed\n", stderr)
        return 0
    }

    /// JSONSerialization rejects NaN/inf; trace values are diagnostic so stringify them rather than drop a line.
    private static func sanitize(_ value: Any) -> Any {
        switch value {
        case let d as Double: return d.isFinite ? d : "\(d)"
        case let f as Float: return f.isFinite ? Double(f) : "\(f)"
        case let a as [Any]: return a.map(sanitize)
        case let m as [String: Any]: return m.mapValues(sanitize)
        case let s as Set<String>: return Array(s).sorted()
        default: return value
        }
    }
}
