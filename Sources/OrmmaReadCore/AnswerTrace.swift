import Foundation

/// Per-answer diagnostic record. Off by default: every entry point is a no-op unless a trace was bound
/// to the current task with `AnswerTrace.$current.withValue(_:operation:)`.
///
/// Rules this file keeps:
/// - Tracing never changes control flow or any value the engine computes. Call sites only *read* values
///   that already exist, and detail closures are not evaluated when no trace is bound.
/// - Nothing is written anywhere. The owner of the trace decides what to do with `jsonObject()`.
public final class AnswerTrace: @unchecked Sendable {
    @TaskLocal public static var current: AnswerTrace?

    private let lock = NSLock()
    private var retrieval: [[String: Any]] = []
    private var readerInput: [[String: Any]] = []
    private var readerOutput: [[String: Any]] = []
    private var gates: [[String: Any]] = []
    private var generatorEvents: [[String: Any]] = []
    private var notes: [String: Any] = [:]
    private var outcomeRule: String?
    private var outcomeStatus: String?
    private var outcomeEngine: String?
    private var timingsMs: [String: Double] = [:]

    public init() {}

    // MARK: Recording (static, no-ops when no trace is bound)

    /// True when a trace is bound to the current task.
    public static var isActive: Bool { current != nil }

    /// A rule rejected, demoted, vetoed or short-circuited something. `outcome` is one of
    /// `reject`, `demote`, `veto`, `exit`, `pass`, `rescue`, `fallback`.
    public static func gate(
        _ rule: String,
        chunk: Int64? = nil,
        outcome: String,
        _ detail: @autoclosure () -> [String: Any] = [:]
    ) {
        guard let t = current else { return }
        var e: [String: Any] = ["rule": rule, "outcome": outcome]
        if let chunk { e["chunk_id"] = chunk }
        let d = detail()
        if !d.isEmpty { e["detail"] = d }
        t.lock.lock(); t.gates.append(e); t.lock.unlock()
    }

    public static func recordRetrieval(_ build: () -> [String: Any]) {
        guard let t = current else { return }
        let e = build()
        t.lock.lock(); t.retrieval.append(e); t.lock.unlock()
    }

    public static func recordReaderInput(_ build: () -> [String: Any]) {
        guard let t = current else { return }
        let e = build()
        t.lock.lock(); t.readerInput.append(e); t.lock.unlock()
    }

    public static func recordReaderOutput(_ build: () -> [String: Any]) {
        guard let t = current else { return }
        let e = build()
        t.lock.lock(); t.readerOutput.append(e); t.lock.unlock()
    }

    public static func recordGenerator(_ build: () -> [String: Any]) {
        guard let t = current else { return }
        let e = build()
        t.lock.lock(); t.generatorEvents.append(e); t.lock.unlock()
    }

    public static func note(_ key: String, _ value: @autoclosure () -> Any) {
        guard let t = current else { return }
        let v = value()
        t.lock.lock(); t.notes[key] = v; t.lock.unlock()
    }

    /// The rule or stage that decided the final result. Last call wins.
    public static func decide(rule: String, status: String, engine: String) {
        guard let t = current else { return }
        t.lock.lock()
        t.outcomeRule = rule
        t.outcomeStatus = status
        t.outcomeEngine = engine
        t.lock.unlock()
    }

    /// Returns a start stamp when tracing, otherwise nil. Pair with `stop(_:since:)`.
    public static func start() -> UInt64? {
        current == nil ? nil : DispatchTime.now().uptimeNanoseconds
    }

    public static func stop(_ stage: String, since: UInt64?) {
        guard let t = current, let since else { return }
        let ms = Double(DispatchTime.now().uptimeNanoseconds &- since) / 1_000_000.0
        t.lock.lock(); t.timingsMs[stage, default: 0] += ms; t.lock.unlock()
    }

    /// For callers that answer without running the engine (for example, no shared folders).
    public func finishNoEngine(rule: String) {
        lock.lock()
        outcomeRule = rule
        outcomeStatus = "notFound"
        outcomeEngine = "none"
        lock.unlock()
    }

    // MARK: Output

    public func jsonObject() -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        var rejectionsByRule: [String: Int] = [:]
        for g in gates {
            if let r = g["rule"] as? String, let o = g["outcome"] as? String, o != "pass" {
                rejectionsByRule["\(r):\(o)", default: 0] += 1
            }
        }
        var out: [String: Any] = [
            "retrieval": retrieval,
            "reader_input": readerInput,
            "reader_output": readerOutput,
            "gates": gates,
            "gate_counts": rejectionsByRule,
            "generator": generatorEvents,
            "timings_ms": timingsMs.mapValues { (($0 * 100).rounded() / 100) }
        ]
        if !notes.isEmpty { out["notes"] = notes }
        out["outcome"] = [
            "rule": outcomeRule ?? NSNull(),
            "status": outcomeStatus ?? NSNull(),
            "engine": outcomeEngine ?? NSNull()
        ] as [String: Any]
        return out
    }

    /// Appends this trace as one JSON line to `path` (used by the app when ORMMA_ANSWER_TRACE is set).
    /// Failures are ignored: tracing must never affect an answer.
    public func appendLine(toFile path: String, question: String, mode: String) {
        var line = jsonObject()
        line["question"] = question
        line["mode"] = mode
        if let o = line["outcome"] as? [String: Any] {
            line["engine"] = o["engine"]
            line["deciding_rule"] = o["rule"]
            line["status"] = o["status"]
        }
        guard JSONSerialization.isValidJSONObject(line),
              var data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys, .withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        if let h = FileHandle(forWritingAtPath: path) {
            _ = try? h.seekToEnd()
            try? h.write(contentsOf: data)
            try? h.close()
        }
    }
}
