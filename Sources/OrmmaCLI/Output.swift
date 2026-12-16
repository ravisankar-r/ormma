import Foundation
import OrmmaReadCore

func printErr(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

/// Real output. Goes through `CleanStdout` so Core ML diagnostics cannot end up inside `--json` output.
func printOut(_ text: String) {
    CleanStdout.handle.write(Data((text + "\n").utf8))
}

/// JSON with stable key order and unescaped slashes, so output is easy to read and to diff.
func jsonString(_ object: Any) -> String {
    let clean = sanitizeForJSON(object)
    guard JSONSerialization.isValidJSONObject(clean),
          let data = try? JSONSerialization.data(withJSONObject: clean, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { return "{}" }
    return text
}

/// JSONSerialization rejects NaN and infinity.
private func sanitizeForJSON(_ value: Any) -> Any {
    switch value {
    case let d as Double: return d.isFinite ? d : 0
    case let a as [Any]: return a.map(sanitizeForJSON)
    case let m as [String: Any]: return m.mapValues(sanitizeForJSON)
    default: return value
    }
}

func isoString(_ date: Date?) -> String? { date.map { ISO8601DateFormatter().string(from: $0) } }

func humanDate(_ date: Date?) -> String {
    guard let date else { return "never" }
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm"
    return f.string(from: date)
}

/// `/Users/me/notes` -> `~/notes`
func tildePath(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

/// One line of text from a passage: whitespace collapsed, cut at `limit` characters.
func snippet(_ text: String, limit: Int = 280) -> String {
    let collapsed = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    guard collapsed.count > limit else { return collapsed }
    return String(collapsed.prefix(limit)).trimmingCharacters(in: .whitespaces) + "..."
}

/// "Notes/projects/a.md" for a file inside a known folder, or the bare file name otherwise.
func displayPath(for fullPath: String, folders: [IndexedFolder]) -> String {
    for folder in folders {
        let prefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
        if fullPath.hasPrefix(prefix) {
            return "\(folder.displayName)/\(fullPath.dropFirst(prefix.count))"
        }
    }
    return URL(fileURLWithPath: fullPath).lastPathComponent
}

/// A passage position a person can look up: "page 3", "lines 12-14", or the stored locator.
func locatorText(_ chunk: ChunkRecord) -> String {
    if let page = chunk.pageNumber { return "page \(page)" }
    if let a = chunk.lineStart, let b = chunk.lineEnd { return a == b ? "line \(a)" : "lines \(a)-\(b)" }
    return chunk.locator
}

/// Prints progress on one line when stderr is a terminal. Prints nothing otherwise.
final class ProgressLine: @unchecked Sendable {
    private let enabled = isatty(STDERR_FILENO) != 0
    private let lock = NSLock()
    private var lastWidth = 0
    private var lastUpdate = Date.distantPast

    func update(_ text: String) {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(lastUpdate) > 0.15 else { return }
        lastUpdate = now
        let line = String(text.prefix(100))
        let pad = String(repeating: " ", count: max(0, lastWidth - line.count))
        lastWidth = line.count
        FileHandle.standardError.write(Data(("\r" + line + pad).utf8))
    }

    func clear() {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        FileHandle.standardError.write(Data(("\r" + String(repeating: " ", count: lastWidth) + "\r").utf8))
        lastWidth = 0
    }
}
