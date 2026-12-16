import Darwin
import Foundation

/// Keeps stray library output out of a tool's real output.
///
/// Core ML's runtime can print diagnostics (for example "E5RT encountered an STL exception ...") to file
/// descriptor 1. In `ormma-mcp` that would corrupt the JSON-RPC stream, and in `ormma --json` it would
/// corrupt the JSON. `CleanStdout.handle` is a private copy of the original standard output. The first
/// access also points descriptor 1 at standard error, so anything a library prints lands on stderr.
/// Write your own output through `handle`.
public enum CleanStdout {
    public static let handle: FileHandle = {
        let saved = dup(STDOUT_FILENO)
        guard saved >= 0 else { return FileHandle.standardOutput }
        _ = dup2(STDERR_FILENO, STDOUT_FILENO)
        return FileHandle(fileDescriptor: saved, closeOnDealloc: false)
    }()
}
