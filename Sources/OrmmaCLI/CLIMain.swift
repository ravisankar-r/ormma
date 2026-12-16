import Darwin
import Foundation
import OrmmaReadCore

let usageText = """
ormma: index folders on this Mac and ask questions about them.

Usage:
  ormma add <folder> [--share]       index a folder; --share makes it visible to MCP clients
  ormma remove <folder>              remove a folder from the index (the files are not touched)
  ormma share <folder> on|off        allow or stop MCP clients reading a folder
  ormma list                         folders, document counts, shared or not, last indexed
  ormma reindex [<folder>]           look for changed files again (--force re-reads every file)
  ormma search "<query>" [--limit n] [--json]
  ormma ask "<question>" [--json]    same answer path as the app
  ormma mcp-config claude-code|cursor|claude-desktop
                                     print the config or command for that client

Options for every command:
  --db <path>     use this index file instead of ~/Library/Application Support/Ormma/index.sqlite
                  (the ORMMA_DB_PATH environment variable does the same)
  --json          machine-readable output (add, reindex, list, search, ask)

Options for ask (a local model is off unless you choose one):
  --generator none|ollama|openai|apple   --endpoint <url>   --model <name>
  --allow-local-network                  allow a private network address, not only this Mac
  --use-app-settings                     use the local model saved in the Ormma app's settings

Exit codes: 0 ok, 1 error, 2 usage error, 3 the index is in use by the app or another ormma command.
"""

@main
struct OrmmaCLI {
    static func main() async {
        _ = CleanStdout.handle // from here on, stray library output goes to stderr
        var args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else {
            printErr(usageText)
            exit(ExitCode.usage)
        }
        args.removeFirst()
        if args.contains("--help") || args.contains("-h") || ["help", "--help", "-h"].contains(command) {
            printOut(usageText)
            exit(ExitCode.ok)
        }
        do {
            switch command {
            case "add": try await Commands.add(args)
            case "remove": try await Commands.remove(args)
            case "share": try await Commands.share(args)
            case "list": try await Commands.list(args)
            case "reindex": try await Commands.reindex(args)
            case "search": try await Commands.search(args)
            case "ask": try await Commands.ask(args)
            case "mcp-config": try await Commands.mcpConfig(args)
            case "--version", "version":
                printOut("ormma 1.0.0")
            default:
                printErr("ormma: unknown command \"\(command)\"\n")
                printErr(usageText)
                exit(ExitCode.usage)
            }
        } catch let error as CLIError {
            printErr("ormma: \(error.message)")
            exit(error.code)
        } catch {
            printErr("ormma: \(error.localizedDescription)")
            exit(ExitCode.failure)
        }
        exit(ExitCode.ok)
    }
}
