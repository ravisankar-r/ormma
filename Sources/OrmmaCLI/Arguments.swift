import Foundation

/// Exit codes. Scripts can rely on these.
enum ExitCode {
    static let ok: Int32 = 0
    static let failure: Int32 = 1
    static let usage: Int32 = 2
    /// The index is held by another process (the Ormma app or another `ormma` command). Nothing was written.
    static let busy: Int32 = 3
}

struct CLIError: Error {
    let message: String
    let code: Int32
    init(_ message: String, code: Int32 = ExitCode.failure) {
        self.message = message
        self.code = code
    }
}

/// Splits `argv` into positional arguments, `--flag` switches and `--option value` pairs.
/// Only the names a command declares are accepted; anything else is a usage error.
struct ParsedArguments {
    var positionals: [String] = []
    var switches: Set<String> = []
    var options: [String: String] = [:]

    init(_ args: [String], switches allowedSwitches: Set<String>, options allowedOptions: Set<String>) throws {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--" {
                positionals.append(contentsOf: args[(i + 1)...])
                break
            } else if arg.hasPrefix("--") {
                let name = String(arg.dropFirst(2))
                if let eq = name.firstIndex(of: "=") {
                    let key = String(name[..<eq])
                    guard allowedOptions.contains(key) else { throw CLIError("unknown option --\(key)", code: ExitCode.usage) }
                    options[key] = String(name[name.index(after: eq)...])
                } else if allowedSwitches.contains(name) {
                    switches.insert(name)
                } else if allowedOptions.contains(name) {
                    i += 1
                    guard i < args.count else { throw CLIError("--\(name) needs a value", code: ExitCode.usage) }
                    options[name] = args[i]
                } else {
                    throw CLIError("unknown option --\(name)", code: ExitCode.usage)
                }
            } else {
                positionals.append(arg)
            }
            i += 1
        }
    }
}
