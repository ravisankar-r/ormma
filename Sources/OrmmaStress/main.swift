import Foundation
import CoreML
import OrmmaCore

// ormma-stress: repeatable Core ML stress harness.
//   ormma-stress index   <runs> [--files N]   index a generated mixed folder <runs> times into fresh databases
//   ormma-stress mkdb    <db-path> [--files N] build a shared database for the `ormma-mcp` query stress
//   ormma-stress queries <count>              in-process distinct query embeddings (no MCP)
// Exit code 0 only if every run completes; a Core ML crash kills the process (non-zero / signal).

struct LCG {
    var s: UInt64
    mutating func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s >> 33 }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

let vocabEN = "the monthly membership fee is payable invoice contract warranty delivery schedule refund policy customer account quarterly report revenue growth server latency database backup restore network firewall employee holiday allowance travel expense approval manager budget forecast".split(separator: " ").map(String.init)
let vocabDE = "die monatliche Gebühr beträgt Euro und wird zum Monatsanfang abgebucht Kündigung Frist Vertrag Lieferung Rechnung Kunde Bericht".split(separator: " ").map(String.init)
let vocabFR = "le tarif mensuel est facturé chaque mois résiliation préavis contrat livraison facture client rapport annuel".split(separator: " ").map(String.init)
let vocabCJK = "月額料金 契約 解約 請求書 配送 顧客 報告書 年次 予算 承認".split(separator: " ").map(String.init)

func words(_ rng: inout LCG, _ n: Int) -> String {
    let vocabs = [vocabEN, vocabEN, vocabEN, vocabDE, vocabFR, vocabCJK]
    let v = vocabs[rng.int(vocabs.count)]
    var out: [String] = []
    for i in 0..<n {
        var w = v[rng.int(v.count)]
        if i % 17 == 0 { w += " \(rng.int(100000))" }
        out.append(w)
    }
    return out.joined(separator: " ")
}

func makeCorpus(at dir: URL, files: Int, seed: UInt64) throws {
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    var rng = LCG(s: seed)
    // Paragraph sizes chosen to land in every sequence-length bucket (24/48/96/160/256) and beyond.
    let paraSizes = [4, 10, 25, 45, 70, 110, 200]
    for i in 0..<files {
        let kind = i % 5
        let paras = 2 + rng.int(12)
        var body = ""
        for p in 0..<paras {
            let n = paraSizes[rng.int(paraSizes.count)]
            switch kind {
            case 1: body += (p == 0 ? "# Doc \(i)\n\n" : "") + "## Section \(p)\n\n" + words(&rng, n) + "\n\n"
            case 2: body += "\(p),\"\(words(&rng, min(n, 12)))\",\(rng.int(9999)).\(rng.int(99))\n"
            case 3: body += "<h2>Part \(p)</h2><p>" + words(&rng, n) + "</p>\n"
            case 4: body += "Note \(p): " + words(&rng, n) + "\n\n"
            default: body += words(&rng, n) + "\n\n"
            }
        }
        let ext = ["txt", "md", "csv", "html", "log"][kind]
        if kind == 2 { body = "id,text,amount\n" + body }
        if kind == 3 { body = "<html><body>" + body + "</body></html>" }
        try body.write(to: dir.appendingPathComponent("doc-\(i).\(ext)"), atomically: true, encoding: .utf8)
    }
}

func filesArg(_ args: [String]) -> Int {
    if let i = args.firstIndex(of: "--files"), i + 1 < args.count, let n = Int(args[i + 1]) { return max(1, n) }
    return 60
}

func predictSync(_ m: MLModel, _ p: MLFeatureProvider) throws -> MLFeatureProvider { try m.prediction(from: p) }

@main
struct Stress {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 3 else {
            FileHandle.standardError.write(Data("usage: ormma-stress index <runs>|mkdb <db>|queries <n> [--files N]\n".utf8)); exit(2)
        }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("ormma-stress-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        do {
            switch args[1] {
            case "index":
                let runs = Int(args[2]) ?? 1
                for r in 1...runs {
                    let corpus = work.appendingPathComponent("corpus-\(r)")
                    try makeCorpus(at: corpus, files: filesArg(args), seed: UInt64(r) &* 7919)
                    let db = try OrmmaDatabase(path: work.appendingPathComponent("db-\(r).sqlite").path)
                    let t0 = Date()
                    _ = try await LibraryIndexer(database: db).addAndIndexFolder(at: corpus)
                    let st = try await db.fetchStats()
                    print("run \(r)/\(runs) ok: \(st.documentCount) docs, \(st.chunkCount) chunks, \(String(format: "%.1f", Date().timeIntervalSince(t0)))s")
                    try? fm.removeItem(at: corpus)
                    // Exercise explicit unload between runs like the shipped low-memory path does.
                    CoreMLBiEncoder.shared.unloadNow()
                }
            case "mkdb":
                let dbPath = args[2]
                let corpus = work.appendingPathComponent("corpus")
                try makeCorpus(at: corpus, files: filesArg(args), seed: 42)
                // Keep the corpus out of the temp cleanup so the folder path stays valid for the DB.
                let keep = URL(fileURLWithPath: dbPath).deletingLastPathComponent().appendingPathComponent("stress-corpus")
                try? fm.removeItem(at: keep)
                try fm.moveItem(at: corpus, to: keep)
                let db = try OrmmaDatabase(path: dbPath)
                _ = try await LibraryIndexer(database: db).addAndIndexFolder(at: keep)
                for f in try await db.listFolders() { try await db.setFolderMCPShared(id: f.id, shared: true) }
                try await db.checkpointWAL()
                print("db ready: \(dbPath)")
            case "queries":
                let n = Int(args[2]) ?? 500
                var rng = LCG(s: 99)
                var bad = 0
                for i in 0..<n {
                    let q = "q\(i) " + words(&rng, 1 + rng.int(i % 7 == 0 ? 300 : 30))
                    if CoreMLBiEncoder.shared.embedQuery(q) == nil { bad += 1; if bad == 1 { FileHandle.standardError.write(Data("first nil: available=\(CoreMLBiEncoder.shared.isAvailable) multilingual=\(CoreMLBiEncoder.shared.isMultilingual) dir=\(String(describing: CoreMLModelLocator.modelsDirectory()))\n".utf8)) } }
                }
                print("queries ok: \(n) (nil results: \(bad))")
                if bad > 0 { exit(1) }
            case "shapes":
                // shapes <models-dir> <batch> <len> <iters> [--compute cpu|all]: raw MLModel predictions at one shape.
                let dir = URL(fileURLWithPath: args[2], isDirectory: true)
                let b = Int(args[3])!, l = Int(args[4])!, iters = Int(args[5])!
                let cfg = MLModelConfiguration(); cfg.computeUnits = .cpuOnly
                let m = try MLModel(contentsOf: dir.appendingPathComponent("OrmmaBiEncoder.mlmodelc"), configuration: cfg)
                let hasPos = m.modelDescription.inputDescriptionsByName["position_ids"] != nil
                for it in 0..<iters {
                    let e = try MLMultiArray(shape: [NSNumber(value: b), NSNumber(value: l), 384], dataType: .float32)
                    let ep = e.dataPointer.assumingMemoryBound(to: Float.self)
                    for i in 0..<(b * l * 384) { ep[i] = Float.random(in: -1...1) }
                    let mk = try MLMultiArray(shape: [NSNumber(value: b), NSNumber(value: l)], dataType: .int32)
                    let ps = try MLMultiArray(shape: [NSNumber(value: b), NSNumber(value: l)], dataType: .int32)
                    for i in 0..<(b * l) { mk[i] = 1; ps[i] = NSNumber(value: 2 + i % l) }
                    var d: [String: MLFeatureValue] = ["inputs_embeds": MLFeatureValue(multiArray: e), "attention_mask": MLFeatureValue(multiArray: mk)]
                    if hasPos { d["position_ids"] = MLFeatureValue(multiArray: ps) }
                    let prov = try MLDictionaryFeatureProvider(dictionary: d)
                    _ = try predictSync(m, prov)
                    if it % 50 == 0 { print("b\(b) l\(l) iter \(it)") }
                }
                print("shape b\(b) l\(l) ok")
            default:
                exit(2)
            }
        } catch {
            FileHandle.standardError.write(Data("stress error: \(error)\n".utf8)); exit(1)
        }
    }
}
