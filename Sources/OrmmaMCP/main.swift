import Darwin
import Foundation
import OrmmaReadCore

/// `ormma-mcp` — Native read-only stdio Model Context Protocol (MCP) server for Ormma.
/// Enforces a 1 MB per-request line cap and read-only SQLite access.
@main
struct OrmmaMCPMain {
    private static let maxLineBytes = 1_048_576 // 1 MB per JSON-RPC message

    static func main() async {
        // Protocol output goes through a private copy of stdout; anything else a library prints goes to stderr.
        let protocolOut = CleanStdout.handle
        var dbPath: String?
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--db") {
            guard idx + 1 < args.count else {
                FileHandle.standardError.write(Data("ormma-mcp error: --db requires a file path argument.\n".utf8))
                exit(2)
            }
            dbPath = args[idx + 1]
        }

        if args.contains("--version") {
            protocolOut.write(Data("ormma-mcp 1.0.0\n".utf8))
            return
        }

        if args.contains("--help") || args.contains("-h") {
            let help = """
            ormma-mcp — Read-only stdio MCP server for Ormma

            Usage:
              ormma-mcp [--db /path/to/index.sqlite]

            Speaks newline-delimited JSON-RPC 2.0 over stdin/stdout (1 MB max request line).
            Only folders explicitly marked "Share with AI assistants" in Ormma are accessible.
            """
            protocolOut.write(Data((help + "\n").utf8))
            return
        }

        let database: OrmmaDatabase
        do {
            database = try OrmmaDatabase(path: dbPath, readOnly: true, lowMemoryMode: true)
        } catch {
            FileHandle.standardError.write(Data("ormma-mcp error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }

        let handler = OrmmaMCPHandler(database: database, enforceSharingPolicy: true)
        let stdout = protocolOut

        // Prewarm lightweight BiEncoder in the background at startup (while client sends initialize/tools/list)
        // so the first search_passages query avoids cold CoreML initialization latency (< 1 s at 100k passages).
        Task.detached(priority: .utility) {
            CoreMLBiEncoder.shared.prewarm()
        }

        // Bounded byte-by-byte / chunked line reader so a 70 MB single-line message cannot exhaust memory or CPU.
        var buffer = Data()
        buffer.reserveCapacity(4096)
        var discardingOversizedLine = false
        var chunk = [UInt8](repeating: 0, count: 8192)

        while true {
            let bytesRead = Darwin.read(STDIN_FILENO, &chunk, chunk.count)
            if bytesRead <= 0 { break }

            for i in 0..<bytesRead {
                let byte = chunk[i]
                if byte == 0x0A { // '\n'
                    if discardingOversizedLine {
                        discardingOversizedLine = false
                        buffer.removeAll(keepingCapacity: true)
                        let err = Data("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Request exceeds 1 MB limit\"}}\n".utf8)
                        stdout.write(err)
                    } else if !buffer.isEmpty {
                        // Trim optional trailing '\r'
                        if buffer.last == 0x0D { buffer.removeLast() }
                        if !buffer.isEmpty, let reply = await handler.handleMessageData(buffer) {
                            stdout.write(reply)
                            stdout.write(Data("\n".utf8))
                        }
                        buffer.removeAll(keepingCapacity: true)
                    }
                } else if !discardingOversizedLine {
                    if buffer.count >= maxLineBytes {
                        discardingOversizedLine = true
                        buffer.removeAll(keepingCapacity: true)
                    } else {
                        buffer.append(byte)
                    }
                }
            }
        }

        // Handle final line without trailing newline
        if !discardingOversizedLine && !buffer.isEmpty {
            if let reply = await handler.handleMessageData(buffer) {
                stdout.write(reply)
                stdout.write(Data("\n".utf8))
            }
        }
    }
}
