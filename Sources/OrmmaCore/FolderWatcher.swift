import CoreServices
import Foundation

/// Persisted-event-ID macOS FSEvents watcher (PERF-06, A7, P2-2).
/// Synchronizes all mutable state on its private serial queue and detects FSEvents overflow/rescan flags.
public final class FolderWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "app.ormma.folderwatcher", qos: .utility)
    private var stream: FSEventStreamRef?
    private var debounceWorkItem: DispatchWorkItem?
    private var pendingPaths = Set<String>()
    private var pendingNeedsFullRescan = false
    private var latestEventId: UInt64 = 0
    private let onChanges: @Sendable ([String], UInt64, Bool) -> Void

    public init(onChanges: @escaping @Sendable ([String], UInt64, Bool) -> Void) {
        self.onChanges = onChanges
    }

    public convenience init(onChanges: @escaping @Sendable ([String], UInt64) -> Void) {
        self.init { paths, eventId, _ in
            onChanges(paths, eventId)
        }
    }

    deinit {
        stop()
    }

    /// Starts watching `paths`, optionally replaying events since `sinceEventId` (fast launch reconciliation!).
    public func watch(paths: [String], sinceEventId: UInt64? = nil) {
        let existingPaths = paths.filter { FileManager.default.fileExists(atPath: $0) }
        queue.sync {
            stopLocked()
            guard !existingPaths.isEmpty else { return }

            var context = FSEventStreamContext(
                version: 0,
                info: Unmanaged.passUnretained(self).toOpaque(),
                retain: nil,
                release: nil,
                copyDescription: nil
            )

            let callback: FSEventStreamCallback = { _, info, numEvents, eventPaths, eventFlags, eventIds in
                guard let info, numEvents > 0 else { return }
                let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
                guard let cfArray = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
                let maxId = eventIds[numEvents - 1]
                let rescanMask = FSEventStreamEventFlags(
                    kFSEventStreamEventFlagMustScanSubDirs |
                    kFSEventStreamEventFlagUserDropped |
                    kFSEventStreamEventFlagKernelDropped |
                    kFSEventStreamEventFlagRootChanged |
                    kFSEventStreamEventFlagEventIdsWrapped
                )
                var needsFullRescan = false
                for i in 0..<numEvents {
                    if (eventFlags[i] & rescanMask) != 0 {
                        needsFullRescan = true
                        break
                    }
                }
                watcher.enqueueLocked(paths: cfArray, eventId: maxId, needsFullRescan: needsFullRescan)
            }

            let flags = FSEventStreamCreateFlags(
                kFSEventStreamCreateFlagUseCFTypes |
                kFSEventStreamCreateFlagFileEvents |
                kFSEventStreamCreateFlagNoDefer
            )

            let startId: FSEventStreamEventId = sinceEventId ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)

            guard let created = FSEventStreamCreate(
                kCFAllocatorDefault,
                callback,
                &context,
                existingPaths as CFArray,
                startId,
                0.8,
                flags
            ) else {
                return
            }

            self.stream = created
            FSEventStreamSetDispatchQueue(created, queue)
            FSEventStreamStart(created)
        }
    }

    public func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func stopLocked() {
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        pendingPaths.removeAll()
        pendingNeedsFullRescan = false
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// Invoked directly on `queue` by the FSEvents dispatch queue callback.
    private func enqueueLocked(paths: [String], eventId: UInt64, needsFullRescan: Bool) {
        for p in paths { pendingPaths.insert(p) }
        if needsFullRescan { pendingNeedsFullRescan = true }
        if eventId > latestEventId {
            latestEventId = eventId
        }
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let batch = Array(self.pendingPaths)
            let evId = self.latestEventId
            let fullRescan = self.pendingNeedsFullRescan
            self.pendingPaths.removeAll()
            self.pendingNeedsFullRescan = false
            if !batch.isEmpty || fullRescan {
                self.onChanges(batch, evId, fullRescan)
            }
        }
        debounceWorkItem = item
        queue.asyncAfter(deadline: .now() + 1.0, execute: item)
    }
}
