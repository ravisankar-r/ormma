import Darwin
import Foundation
import OrmmaCore

/// Per-connection handler that cancels its in-flight parse task if the host invalidates or interrupts the connection.
final class OrmmaParserConnectionHandler: NSObject, OrmmaParserXPCProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var activeTask: Task<Void, Never>?

    private struct SendableReplyBox: @unchecked Sendable {
        let call: (Data?, String?) -> Void
    }

    func cancelActiveTask(terminateIfHung: Bool = false) {
        lock.lock()
        let task = activeTask
        activeTask = nil
        lock.unlock()
        task?.cancel()
        if terminateIfHung && task != nil {
            // S2: If the host invalidated the connection due to timeout while a native C/PDFKit call is stuck,
            // exit cleanly so launchd respawns a fresh worker for the next file rather than leaking CPU/RAM.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.25) {
                Darwin._exit(0)
            }
        }
    }

    func parseFileHandle(
        _ handle: FileHandle,
        fileName: String,
        fileExtension: String,
        fileSize: Int64,
        modifiedAtTimestamp: Double,
        reply: @escaping (Data?, String?) -> Void
    ) {
        let replyBox = SendableReplyBox(call: reply)
        let task = Task {
            let outcome = await DocumentParser.parseFileHandleInSandbox(
                handle: handle,
                fileName: fileName,
                fileExtension: fileExtension,
                fileSize: fileSize,
                modifiedAt: Date(timeIntervalSince1970: modifiedAtTimestamp)
            )
            if Task.isCancelled { return }
            switch outcome {
            case .parsed(let payload):
                if let encoded = try? JSONEncoder().encode(payload) {
                    replyBox.call(encoded, nil)
                } else {
                    replyBox.call(nil, "Failed to encode parsed result")
                }
            case .skipped(let status, let reason):
                let skipObj = XPCParseSkipEnvelope(statusRaw: status.rawValue, reason: reason)
                if let encoded = try? JSONEncoder().encode(skipObj) {
                    replyBox.call(nil, String(data: encoded, encoding: .utf8))
                } else {
                    replyBox.call(nil, reason)
                }
            }
        }
        lock.lock()
        activeTask?.cancel()
        activeTask = task
        lock.unlock()
    }
}

/// Sandboxed XPC parser service (`app.ormma.mac.parser`, bundled in `Ormma.app/Contents/XPCServices/OrmmaParser.xpc`).
/// Runs with App Sandbox enabled, ZERO network entitlements, and ZERO filesystem entitlements.
/// Receives only an already-opened read-only FileHandle from the host and returns JSON-encoded extracted text blocks.
final class OrmmaParserServiceDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        let handler = OrmmaParserConnectionHandler()
        newConnection.exportedInterface = NSXPCInterface(with: OrmmaParserXPCProtocol.self)
        newConnection.exportedObject = handler
        newConnection.invalidationHandler = {
            handler.cancelActiveTask(terminateIfHung: true)
        }
        newConnection.interruptionHandler = {
            handler.cancelActiveTask(terminateIfHung: true)
        }
        newConnection.resume()
        return true
    }
}

@main
struct OrmmaParserMain {
    static func main() {
        // S2: Apply defensive CPU & descriptor caps inside the sandboxed XPC parser process
        // so hostile/zip-bomb/infinite-loop documents cannot hang or exhaust host resources.
        var cpuLimit = rlimit(rlim_cur: 90, rlim_max: 120)
        _ = setrlimit(RLIMIT_CPU, &cpuLimit)
        var fileLimit = rlimit(rlim_cur: 128, rlim_max: 256)
        _ = setrlimit(RLIMIT_NOFILE, &fileLimit)

        let delegate = OrmmaParserServiceDelegate()
        let listener = NSXPCListener.service()
        listener.delegate = delegate
        listener.resume()
        RunLoop.main.run()
    }
}
