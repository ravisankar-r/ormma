import CryptoKit
import Darwin
import Foundation
import OrmmaCore
import OrmmaEvalKit
import OrmmaLLM

/// `ormma-eval devset`: index an external dev set, ask every question, score and split failures by stage.
/// See docs/eval-ask.md. The dev set directory is only ever read.
enum DevsetCommand {
    private struct Options {
        var devset = ""
        var out = ""
        var cache = ""
        var mode = "app"
        var generator = "none"
        var endpoint: String?
        var model: String?
        var compare: String?
    }

    static func usage() -> String {
        """
        Usage: ormma-eval devset --devset <dir> --out <dir> [--mode app|mcp] [--generator none|ollama|openai|apple]
                              [--endpoint <url> --model <name>]
                                 [--compare <earlier out dir>] [--cache <dir>]
        <dir> holds corpus/, questions.jsonl and MANIFEST.sha256 (read-only). --cache defaults to $TMPDIR/ormma-devset-cache.
        Writes results.jsonl, summary.json, summary.md and traces.jsonl into --out.
        """
    }

    private struct ChunkInfo { let rel: String; let text: String }

    static func run(_ args: [String]) async -> Int32 {
        var o = Options()
        var i = 0
        func value() -> String? { i += 1; return i < args.count ? args[i] : nil }
        while i < args.count {
            switch args[i] {
            case "--devset": o.devset = value() ?? ""
            case "--out": o.out = value() ?? ""
            case "--cache": o.cache = value() ?? ""
            case "--mode": o.mode = value() ?? ""
            case "--generator": o.generator = value() ?? ""
            case "--endpoint": o.endpoint = value()
            case "--model": o.model = value()
            case "--compare": o.compare = value()
            case "-h", "--help": print(usage()); return 0
            default: fputs("ormma-eval devset: unknown argument \(args[i])\n\(usage())\n", stderr); return 2
            }
            i += 1
        }
        guard !o.devset.isEmpty, !o.out.isEmpty, ["app", "mcp"].contains(o.mode),
              ["none", "ollama", "openai", "apple"].contains(o.generator) else { fputs(usage() + "\n", stderr); return 2 }
        if o.mode == "mcp" && o.generator != "none" {
            fputs("ormma-eval devset: --mode mcp never uses a generator\n", stderr); return 2
        }
        if o.cache.isEmpty {
            o.cache = (ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()) + "/ormma-devset-cache"
        }
        let fm = FileManager.default
        let devURL = URL(fileURLWithPath: o.devset, isDirectory: true)
        let corpusURL = devURL.appendingPathComponent("corpus", isDirectory: true)

        // Questions.
        var questions: [DevQuestion] = []
        do {
            let text = try String(contentsOf: devURL.appendingPathComponent("questions.jsonl"), encoding: .utf8)
            for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                questions.append(try DevQuestion.parse(line: String(line)))
            }
        } catch { fputs("ormma-eval devset: cannot read questions: \(error.localizedDescription)\n", stderr); return 2 }

        // Cache key: corpus manifest hash + parser/chunker/embedding-model versions.
        guard let manifestData = fm.contents(atPath: devURL.appendingPathComponent("MANIFEST.sha256").path) else {
            fputs("ormma-eval devset: MANIFEST.sha256 missing\n", stderr); return 2
        }
        let manifestHash = SHA256.hash(data: manifestData).map { String(format: "%02x", $0) }.joined()
        let modelId = OnDeviceEmbedder.shared.modelIdentifier
        let stamp = "manifest=\(manifestHash)\nparser=\(DocumentParser.parserVersion)\nchunker=\(DocumentParser.chunkerVersion)\nmodel=\(modelId)\n"
        let stampHash = SHA256.hash(data: Data(stamp.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        let indexDir = URL(fileURLWithPath: o.cache, isDirectory: true).appendingPathComponent("index-\(stampHash)", isDirectory: true)
        let dbPath = indexDir.appendingPathComponent("index.sqlite").path
        let stampPath = indexDir.appendingPathComponent("STAMP").path

        var indexSeconds: Double?
        let cached = (try? String(contentsOfFile: stampPath, encoding: .utf8)) == stamp && fm.fileExists(atPath: dbPath)
        if !cached {
            try? fm.removeItem(at: indexDir)
            do {
                try fm.createDirectory(at: indexDir, withIntermediateDirectories: true)
                let t0 = DispatchTime.now()
                let db = try OrmmaDatabase(path: dbPath)
                let indexer = LibraryIndexer(database: db)
                _ = try await indexer.addAndIndexFolder(at: corpusURL)
                for folder in try await db.listFolders() { try await db.setFolderMCPShared(id: folder.id, shared: true) }
                try await db.checkpointWAL()
                try stamp.write(toFile: stampPath, atomically: true, encoding: .utf8)
                indexSeconds = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
            } catch {
                fputs("ormma-eval devset: indexing failed: \(error.localizedDescription)\n", stderr); return 1
            }
            fputs("ormma-eval devset: indexed in \(String(format: "%.1f", indexSeconds ?? 0)) s\n", stderr)
        } else {
            fputs("ormma-eval devset: reusing cached index \(indexDir.lastPathComponent)\n", stderr)
        }

        // Open read-only, like `ask`.
        let isMCP = o.mode == "mcp"
        let database: OrmmaDatabase
        do { database = try OrmmaDatabase(path: dbPath, readOnly: true, lowMemoryMode: isMCP) }
        catch { fputs("ormma-eval devset: cannot open index: \(error.localizedDescription)\n", stderr); return 1 }

        var llmConfig = LocalLLMConfig(preferAppleFoundationModels: false)
        let engine: AnswerEngine
        if isMCP {
            engine = AnswerEngine(database: database, embedder: .lowMemoryShared)
        } else {
            switch o.generator {
            case "ollama", "openai":
                guard configureLocalModel(&llmConfig, generator: o.generator, endpoint: o.endpoint, model: o.model, tool: "devset") else { return 2 }
                engine = AnswerEngine(database: database, generator: LocalLLMClient())
            case "apple": llmConfig.preferAppleFoundationModels = true; engine = AnswerEngine(database: database, generator: LocalLLMClient())
            default: engine = AnswerEngine(database: database)
            }
        }
        let allFolders: [IndexedFolder]
        let chunkMap: [Int64: ChunkInfo]
        var docTexts: [String] = []   // per-document concatenation, to find facts that span chunk boundaries
        do {
            allFolders = try await database.listFolders()
            var map: [Int64: ChunkInfo] = [:]
            let root = (allFolders.first?.path ?? corpusURL.path)
            let prefix = root.hasSuffix("/") ? root : root + "/"
            for doc in try await database.listDocuments(limit: 1_000_000) {
                let rel = doc.path.hasPrefix(prefix) ? String(doc.path.dropFirst(prefix.count)) : doc.path
                let chunks = try await database.fetchChunksForDocuments(ids: [doc.id], limit: 1_000_000)
                for c in chunks { map[c.id] = ChunkInfo(rel: rel, text: c.text) }
                docTexts.append(chunks.map(\.text).joined(separator: " "))
            }
            chunkMap = map
        } catch { fputs("ormma-eval devset: cannot read index: \(error.localizedDescription)\n", stderr); return 1 }
        let sharedFolders = allFolders.filter(\.mcpShared)
        let allowedFolderIds: Set<Int64>? = isMCP ? Set(sharedFolders.map(\.id)) : nil
        if isMCP { CoreMLBiEncoder.shared.prewarm() }

        // Normalised index text, for stage 1.
        let normalizedIndexTexts: [String] = (chunkMap.values.map(\.text) + docTexts).map(FactNormalizer.normalize)
        func factInIndex(_ alts: [String]) -> Bool {
            alts.contains { f in
                let n = FactNormalizer.normalize(f)
                return !n.isEmpty && normalizedIndexTexts.contains { $0.contains(n) }
            }
        }

        try? fm.createDirectory(atPath: o.out, withIntermediateDirectories: true)
        let ks = [1, 3, 5, 10, 18]
        var rows: [[String: Any]] = []
        var traceLines = ""
        var latencies: [Double] = []

        for q in questions {
            let t0 = DispatchTime.now()
            let trace = AnswerTrace()
            var status = "error"
            var answerText = ""
            var citations: [(relPath: String, quote: String)] = []
            var errorText: String?
            do {
                let cleaned = q.question.trimmingCharacters(in: .whitespacesAndNewlines)
                if isMCP && sharedFolders.isEmpty {
                    status = "no_shared_folders"; trace.finishNoEngine(rule: "no_shared_folders")
                } else {
                    let answer: AnswerResult = try await AnswerTrace.$current.withValue(trace) {
                        try await engine.ask(question: cleaned, allowedFolderIds: allowedFolderIds, llmConfig: llmConfig, saveToHistory: false)
                    }
                    let payload = OrmmaMCPHandler.askLibraryPayload(answer: answer, question: cleaned, allFolders: allFolders).payload
                    status = (payload["status"] as? String) ?? "unknown"
                    answerText = (payload["answer"] as? String) ?? ""
                    for c in (payload["citations"] as? [[String: Any]]) ?? [] {
                        let cid = (c["chunk_id"] as? Int64) ?? Int64((c["chunk_id"] as? Int) ?? -1)
                        citations.append((chunkMap[cid]?.rel ?? (c["relative_path"] as? String ?? ""), (c["quote"] as? String) ?? ""))
                    }
                }
            } catch { errorText = error.localizedDescription }
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1e9
            latencies.append(elapsed)
            if rows.count % 10 == 9 { fputs("ormma-eval devset: \(rows.count + 1)/\(questions.count) questions, last \(String(format: "%.1f", elapsed)) s\n", stderr) }

            let tr = trace.jsonObject()
            let outcome = tr["outcome"] as? [String: Any]
            let rule = (outcome?["rule"] as? String) ?? "unknown"
            let traceStatus = (outcome?["status"] as? String) ?? ""
            let score = DevsetScorer.score(q, AskedOutcome(status: status, answerText: answerText, citations: citations))

            // Retrieval ranking (first search = the question itself), reader input and spans.
            var ranked: [(isGold: Bool, text: String)] = []
            let retrievals = (tr["retrieval"] as? [[String: Any]]) ?? []
            func chunkId(_ v: Any?) -> Int64? { (v as? Int64) ?? (v as? Int).map(Int64.init) }
            if let first = retrievals.first, let hits = first["hits"] as? [[String: Any]] {
                for h in hits.sorted(by: { (($0["rank"] as? Int) ?? 0) < (($1["rank"] as? Int) ?? 0) }) {
                    guard let id = chunkId(h["chunk_id"]), let info = chunkMap[id] else { continue }
                    ranked.append((q.goldFiles.contains(info.rel), info.text))
                }
            }
            var handedTexts: [String] = []
            for r in (tr["reader_input"] as? [[String: Any]]) ?? [] {
                if let id = chunkId(r["chunk_id"]), let info = chunkMap[id], q.goldFiles.isEmpty || q.goldFiles.contains(info.rel) { handedTexts.append(info.text) }
                for p in (r["passages"] as? [[String: Any]]) ?? [] {
                    if let id = chunkId(p["chunk_id"]), let info = chunkMap[id], q.goldFiles.isEmpty || q.goldFiles.contains(info.rel) { handedTexts.append(info.text) }
                }
            }
            if handedTexts.isEmpty {
                handedTexts = retrievals.flatMap { ($0["hits"] as? [[String: Any]]) ?? [] }.compactMap { h -> String? in
                    guard let id = chunkId(h["chunk_id"]), let info = chunkMap[id], q.goldFiles.isEmpty || q.goldFiles.contains(info.rel) else { return nil }
                    return info.text
                }
            }
            var spanTexts: [String] = []
            for r in (tr["reader_output"] as? [[String: Any]]) ?? [] {
                if let s = r["span"] as? String { spanTexts.append(s) }
                for ru in (r["runner_up_spans"] as? [[String: Any]]) ?? [] { if let s = ru["span"] as? String { spanTexts.append(s) } }
            }

            var row: [String: Any] = [
                "id": q.id, "category": q.category, "expect": q.expectsAnswer ? "answer" : "abstain",
                "status": status, "correct": score.correct, "false_answer": score.falseAnswer,
                "wrong_answer": score.wrongAnswer, "false_refusal": score.falseRefusal,
                "deciding_rule": rule, "latency_s": (elapsed * 1000).rounded() / 1000
            ]
            if let errorText { row["error"] = errorText }
            if q.expectsAnswer {
                let rank = DevsetScorer.coverageRank(q, ranked: ranked)
                row["coverage_rank"] = rank.map { $0 as Any } ?? NSNull()
                if !score.correct {
                    let inIndex = !q.requiredFacts.isEmpty && q.requiredFacts.allSatisfy(factInIndex)
                    let stage = DevsetScorer.stage(
                        factsShownInAnswer: score.answered && score.factsPresent,
                        factsInIndex: inIndex,
                        factsInHandedPassages: DevsetScorer.covers(q, texts: handedTexts),
                        factsInReaderSpans: DevsetScorer.covers(q, texts: spanTexts))
                    row["stage"] = stage.rawValue
                }
            }
            rows.append(row)

            var tline = tr
            tline["id"] = q.id; tline["question"] = q.question; tline["status"] = traceStatus
            if let d = try? JSONSerialization.data(withJSONObject: sanitize(tline), options: [.sortedKeys, .withoutEscapingSlashes]),
               let s = String(data: d, encoding: .utf8) { traceLines += s + "\n" }
        }

        // Aggregate.
        let answerRows = rows.filter { ($0["expect"] as? String) == "answer" }
        let abstainRows = rows.filter { ($0["expect"] as? String) == "abstain" }
        func b(_ r: [String: Any], _ k: String) -> Bool { (r[k] as? Bool) ?? false }
        let answerCorrect = answerRows.filter { b($0, "correct") }.count
        let falseAnswers = rows.filter { b($0, "false_answer") }.count
        let wrongAnswers = rows.filter { b($0, "wrong_answer") }.count
        let falseRefusals = rows.filter { b($0, "false_refusal") }.count
        let abstainCorrect = abstainRows.filter { b($0, "correct") }.count
        var perCategory: [String: [String: Int]] = [:]
        for r in rows {
            let c = r["category"] as? String ?? ""
            perCategory[c, default: ["n": 0, "correct": 0]]["n", default: 0] += 1
            if b(r, "correct") { perCategory[c, default: [:]]["correct", default: 0] += 1 }
        }
        var coverage: [String: Double] = [:]
        for k in ks {
            let n = answerRows.filter { (($0["coverage_rank"] as? Int) ?? Int.max) <= k }.count
            coverage["@\(k)"] = answerRows.isEmpty ? 0 : (Double(n) / Double(answerRows.count) * 1000).rounded() / 10
        }
        var stages: [String: Int] = [:]
        for r in answerRows { if let s = r["stage"] as? String { stages[s, default: 0] += 1 } }
        var rules: [String: Int] = [:]
        for r in rows { rules[r["deciding_rule"] as? String ?? "unknown", default: 0] += 1 }
        let sortedLat = latencies.sorted()
        func pct(_ n: Int, _ d: Int) -> Double { d == 0 ? 0 : (Double(n) / Double(d) * 1000).rounded() / 10 }

        var summary: [String: Any] = [
            "mode": o.mode, "generator": o.generator,
            "questions": rows.count, "answer_questions": answerRows.count, "abstain_questions": abstainRows.count,
            "answer_correct": answerCorrect, "answer_accuracy_pct": pct(answerCorrect, answerRows.count),
            "false_answers": falseAnswers, "false_answer_rate_pct": pct(falseAnswers, rows.count),
            "wrong_answers_on_answer_questions": wrongAnswers,
            "false_refusals": falseRefusals,
            "abstain_correct": abstainCorrect, "abstain_correct_pct": pct(abstainCorrect, abstainRows.count),
            "per_category": perCategory, "coverage_at_k_pct": coverage, "stage_split": stages,
            "deciding_rules": rules,
            "latency_s": ["p50": (DevsetScorer.percentile(sortedLat, 0.5) * 1000).rounded() / 1000,
                          "p95": (DevsetScorer.percentile(sortedLat, 0.95) * 1000).rounded() / 1000],
            "index": ["cache_key": String(stampHash), "reused": cached, "chunks": chunkMap.count,
                      "model": modelId, "parser": DocumentParser.parserVersion, "chunker": DocumentParser.chunkerVersion]
        ]
        if let s = indexSeconds { (summary["index"] as? [String: Any]).map { var m = $0; m["index_seconds"] = (s * 10).rounded() / 10; summary["index"] = m } }

        var compareText = ""
        if let cmp = o.compare {
            if let prev = loadResults(dir: cmp) {
                let cur = Dictionary(uniqueKeysWithValues: rows.map { ($0["id"] as! String, $0) })
                var gained: [String] = [], lost: [String] = [], newFalse: [String] = []
                for (id, p) in prev {
                    guard let c = cur[id] else { continue }
                    if !b(p, "correct") && b(c, "correct") { gained.append(id) }
                    if b(p, "correct") && !b(c, "correct") { lost.append(id) }
                    if !b(p, "false_answer") && b(c, "false_answer") { newFalse.append(id) }
                }
                gained.sort(); lost.sort(); newFalse.sort()
                summary["compare"] = ["against": cmp, "gained": gained.count, "lost": lost.count, "new_false_answers": newFalse.count,
                                      "gained_ids": gained, "lost_ids": lost, "new_false_answer_ids": newFalse]
                compareText = "\n## Compared with \(cmp)\n\n- gained: \(gained.count)\n- lost: \(lost.count)\n- new false answers: \(newFalse.count)\n"
            } else { fputs("ormma-eval devset: cannot read results.jsonl in \(cmp)\n", stderr) }
        }

        // Write.
        func jsonLine(_ obj: [String: Any]) -> String {
            let d = try? JSONSerialization.data(withJSONObject: sanitize(obj), options: [.sortedKeys, .withoutEscapingSlashes])
            return d.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        }
        let outURL = URL(fileURLWithPath: o.out, isDirectory: true)
        do {
            try (rows.map(jsonLine).joined(separator: "\n") + "\n").write(to: outURL.appendingPathComponent("results.jsonl"), atomically: true, encoding: .utf8)
            try traceLines.write(to: outURL.appendingPathComponent("traces.jsonl"), atomically: true, encoding: .utf8)
            let sd = try JSONSerialization.data(withJSONObject: sanitize(summary), options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
            try sd.write(to: outURL.appendingPathComponent("summary.json"))
            try (markdown(summary: summary, ks: ks) + compareText).write(to: outURL.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
        } catch { fputs("ormma-eval devset: cannot write output: \(error.localizedDescription)\n", stderr); return 1 }
        fputs("ormma-eval devset: \(answerCorrect)/\(answerRows.count) answer correct, \(falseAnswers) false answers, \(abstainCorrect)/\(abstainRows.count) abstain correct\n", stderr)
        return 0
    }

    private static func loadResults(dir: String) -> [String: [String: Any]]? {
        guard let text = try? String(contentsOfFile: dir + "/results.jsonl", encoding: .utf8) else { return nil }
        var out: [String: [String: Any]] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = obj["id"] as? String { out[id] = obj }
        }
        return out
    }

    private static func markdown(summary s: [String: Any], ks: [Int]) -> String {
        func n(_ k: String) -> Int { (s[k] as? Int) ?? 0 }
        func d(_ k: String) -> Double { (s[k] as? Double) ?? Double(n(k)) }
        var m = "# Dev-set summary\n\n"
        m += "- mode: \(s["mode"] ?? ""), generator: \(s["generator"] ?? "")\n"
        m += "- answer questions: \(n("answer_correct")) / \(n("answer_questions")) correct (\(d("answer_accuracy_pct"))%)\n"
        m += "- false answers (abstain questions answered): \(n("false_answers")) of \(n("questions")) questions (\(d("false_answer_rate_pct"))%)\n"
        m += "- wrong answers on answer questions (answered but incorrect): \(n("wrong_answers_on_answer_questions"))\n"
        m += "- false refusals (answer questions not answered): \(n("false_refusals"))\n"
        m += "- abstain correct: \(n("abstain_correct")) / \(n("abstain_questions")) (\(d("abstain_correct_pct"))%)\n"
        if let lat = s["latency_s"] as? [String: Double] { m += "- latency: p50 \(lat["p50"] ?? 0) s, p95 \(lat["p95"] ?? 0) s\n" }
        if let idx = s["index"] as? [String: Any] {
            m += "- index: \(idx["chunks"] ?? 0) chunks, key \(idx["cache_key"] ?? ""), reused: \(idx["reused"] ?? false)"
            if let t = idx["index_seconds"] { m += ", indexed in \(t) s" }
            m += "\n"
        }
        m += "\n## Per category (correct / n)\n\n| category | correct | n |\n|---|---|---|\n"
        if let pc = s["per_category"] as? [String: [String: Int]] {
            for k in pc.keys.sorted() { m += "| \(k) | \(pc[k]?["correct"] ?? 0) | \(pc[k]?["n"] ?? 0) |\n" }
        }
        m += "\n## Coverage@k (answer questions; all facts in top-k passages from gold files)\n\n"
        if let c = s["coverage_at_k_pct"] as? [String: Double] { for k in ks { m += "- @\(k): \(c["@\(k)"] ?? 0)%\n" } }
        m += "\n## Stage split (wrong answer questions)\n\n"
        if let st = s["stage_split"] as? [String: Int] { for k in st.keys.sorted() { m += "- \(k): \(st[k] ?? 0)\n" } }
        m += "\n## Deciding rules\n\n"
        if let r = s["deciding_rules"] as? [String: Int] { for k in r.keys.sorted() { m += "- \(k): \(r[k] ?? 0)\n" } }
        return m
    }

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
