import CoreServices
import CryptoKit
import Foundation

public struct FolderIndexSummary: Sendable {
    public let folder: IndexedFolder
    public let indexedCount: Int
    public let unchangedCount: Int
    public let skippedCount: Int
    public let failedCount: Int
    public let wasCancelled: Bool
}

public actor LibraryIndexer {
    private let database: OrmmaDatabase
    private let embedder: OnDeviceEmbedder

    public static let maxFileBytes: Int64 = 30 * 1024 * 1024 // 30 MB per file guard
    private static let ignoredDirectoryNames: Set<String> = [
        ".git", ".svn", ".hg", ".Trash", "node_modules", ".build",
        "DerivedData", "Pods", "__pycache__", ".venv", "venv",
        "Caches", "Cache", ".Spotlight-V100", ".fseventsd"
    ]

    public init(database: OrmmaDatabase, embedder: OnDeviceEmbedder = .shared) {
        self.database = database
        self.embedder = embedder
    }

    @discardableResult
    public func addAndIndexFolder(
        at url: URL,
        displayName: String? = nil,
        maxDocumentsLimit: Int? = nil,
        onProgress: (@Sendable (IndexProgress) -> Void)? = nil
    ) async throws -> IndexedFolder {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else {
            throw OrmmaError.invalidPath(url.path)
        }
        let folder = try await database.addFolder(path: url.path, displayName: displayName)
        _ = try await indexFolderWithSummary(folder, maxDocumentsLimit: maxDocumentsLimit, onProgress: onProgress)
        return try await database.fetchFolder(byPath: folder.path) ?? folder
    }

    public func indexAllFolders(
        maxDocumentsLimit: Int? = nil,
        forceReindex: Bool = false,
        onProgress: (@Sendable (IndexProgress) -> Void)? = nil
    ) async throws {
        _ = try await database.quarantineInterruptedFiles()
        let folders = try await database.listFolders()
        var cancelled = false
        for folder in folders {
            if Task.isCancelled {
                cancelled = true
                break
            }
            let summary = try await indexFolderWithSummary(
                folder,
                maxDocumentsLimit: maxDocumentsLimit,
                forceReindex: forceReindex,
                onProgress: onProgress
            )
            if summary.wasCancelled {
                cancelled = true
                break
            }
        }
        if forceReindex && !cancelled {
            try? await database.markIndexVersionCurrent(
                embeddingModelId: embedder.modelIdentifier,
                parserVersion: DocumentParser.parserVersion,
                chunkerVersion: DocumentParser.chunkerVersion
            )
        }
    }

    public func indexFolder(
        _ folder: IndexedFolder,
        maxDocumentsLimit: Int? = nil,
        forceReindex: Bool = false,
        onProgress: (@Sendable (IndexProgress) -> Void)? = nil
    ) async throws {
        _ = try await indexFolderWithSummary(
            folder,
            maxDocumentsLimit: maxDocumentsLimit,
            forceReindex: forceReindex,
            onProgress: onProgress
        )
    }

    /// Incrementally reconciles ONLY specific paths reported by FSEvents (PERF-06, A7, P2-1) — never scans unchanged folders!
    public func indexChangedPaths(
        _ changedPaths: [String],
        in folder: IndexedFolder,
        maxDocumentsLimit: Int? = nil,
        latestEventId: UInt64? = nil
    ) async throws {
        guard !changedPaths.isEmpty else { return }
        let quarantined = try await database.quarantinedPaths(folderId: folder.id)
        let folderExisting = try await database.existingDocumentFingerprints(folderId: folder.id)
        let globalExisting = try await database.existingDocumentFingerprintsGlobal()
        var currentTotalDocs = try await database.fetchStats().documentCount
        let resolvedRoot = URL(fileURLWithPath: folder.path).resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"

        var touchedDirs: [URL] = []
        var candidateFileSet = Set<String>()
        var candidateFiles: [URL] = []
        var vanishedPaths: [String] = []
        let fm = FileManager.default

        func addCandidate(_ url: URL) {
            let p = url.standardizedFileURL.path
            if candidateFileSet.insert(p).inserted {
                candidateFiles.append(url)
            }
        }

        // Normalize inner `.rtfd/...` events to their enclosing `.rtfd` package.
        func enclosingRTFDPackage(for path: String) -> String? {
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            for idx in components.indices {
                if components[idx].lowercased().hasSuffix(".rtfd") {
                    return components[0...idx].joined(separator: "/")
                }
            }
            return nil
        }

        for rawPath in Set(changedPaths) {
            let mappedPath = enclosingRTFDPackage(for: rawPath) ?? rawPath
            let stdPath = URL(fileURLWithPath: mappedPath).standardizedFileURL.path
            var isDir: ObjCBool = false
            if !fm.fileExists(atPath: stdPath, isDirectory: &isDir) {
                // Defer deletion until AFTER rename relinking runs so live renames reuse docId/chunks (P2-1)!
                vanishedPaths.append(stdPath)
                continue
            }

            let url = URL(fileURLWithPath: stdPath)
            if url.pathExtension.lowercased() == "rtfd" {
                addCandidate(url)
            } else if isDir.boolValue {
                touchedDirs.append(URL(fileURLWithPath: stdPath, isDirectory: true))
            } else {
                addCandidate(url)
            }
        }

        // Recursively enumerate newly appeared or modified directories safely (skipping hidden/ignored dirs & checking symlinks).
        for dirURL in touchedDirs {
            let discovered = discoverAllFilesSafely(in: dirURL)
            for f in discovered.supported { addCandidate(f.url) }
            for f in discovered.unsupported { addCandidate(f) }
            for esc in discovered.escapedSymlinks {
                let p = esc.standardizedFileURL.path
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: p, fileName: esc.lastPathComponent,
                    kind: SourceKind.from(fileExtension: esc.pathExtension.lowercased()),
                    status: .skippedSymlinkEscape, detail: "Symlink points outside chosen folder root"
                ))
            }
        }

        // Map missing paths by content_hash for instant in-place renames BEFORE any deletions!
        var missingByHash: [String: String] = [:]
        var relinkedOldPaths = Set<String>()
        for (oldPath, info) in folderExisting where !fm.fileExists(atPath: oldPath) {
            missingByHash[info.hash] = oldPath
        }

        for fileURL in candidateFiles {
            if Task.isCancelled { break }
            let stdPath = fileURL.standardizedFileURL.path
            let fileName = fileURL.lastPathComponent
            let ext = fileURL.pathExtension.lowercased()
            let kind = SourceKind.from(fileExtension: ext)

            // Symlink check
            let resolvedTarget = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
            if resolvedTarget != resolvedRoot && !resolvedTarget.hasPrefix(rootPrefix) {
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .skippedSymlinkEscape, detail: "Symlink points outside chosen folder root"
                ))
                continue
            }

            guard !quarantined.contains(stdPath) else { continue }
            guard SourceKind.supportedExtensions.contains(ext) else {
                let reason = SourceKind.isAudioExtension(ext)
                    ? "Audio transcription is not enabled in this build"
                    : "Unsupported file format (.\(ext.isEmpty ? "unknown" : ext))"
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: nil, status: .skippedUnsupported, detail: reason
                ))
                continue
            }

            guard let attrs = try? fm.attributesOfItem(atPath: stdPath) else { continue }
            let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let modDate = (attrs[.modificationDate] as? Date) ?? Date()

            if fileSize > Self.maxFileBytes {
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .skippedTooLarge, detail: "Exceeds 30 MB limit"
                ))
                continue
            }

            if let prev = folderExisting[stdPath],
               prev.fileSize == fileSize,
               abs(prev.modifiedAt - modDate.timeIntervalSince1970) < 1.0 {
                continue
            }

            // Content-hash fast path for renames & duplicates (ARCH-09)!
            if let hash = Self.streamingSHA256(at: fileURL, ext: ext) {
                let keyedHash = await database.keyedContentHash(hash)
                let renameSource = missingByHash[keyedHash] ?? missingByHash[hash]
                let isNewDoc = (renameSource == nil && folderExisting[stdPath] == nil && globalExisting[stdPath] == nil)
                if let limit = maxDocumentsLimit, isNewDoc, currentTotalDocs >= limit {
                    try? await database.upsertFileStatus(IndexedFileEntry(
                        folderId: folder.id, path: stdPath, fileName: fileName,
                        kind: kind, status: .skippedTrialLimit,
                        detail: "Trial limit (\(limit) files) reached — activate a license for unlimited files"
                    ))
                    continue
                }
                if (try? await database.cloneOrRelinkByContentHash(
                    contentHash: hash,
                    targetFolderId: folder.id,
                    newPath: stdPath,
                    newModifiedAt: modDate,
                    newFileSize: fileSize,
                    isRenameFromPath: renameSource
                )) == true {
                    if let old = renameSource {
                        missingByHash.removeValue(forKey: keyedHash)
                        missingByHash.removeValue(forKey: hash)
                        relinkedOldPaths.insert(old)
                        try? await database.deleteFileStatus(path: old)
                    } else if isNewDoc {
                        currentTotalDocs += 1
                    }
                    try? await database.upsertFileStatus(IndexedFileEntry(
                        folderId: folder.id, path: stdPath, fileName: fileName,
                        kind: kind, status: .indexed, detail: nil
                    ))
                    continue
                }
            }

            // Enforce trial document limit for new files before parsing
            if let limit = maxDocumentsLimit,
               folderExisting[stdPath] == nil,
               globalExisting[stdPath] == nil,
               currentTotalDocs >= limit {
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .skippedTrialLimit,
                    detail: "Trial limit (\(limit) files) reached — activate a license for unlimited files"
                ))
                continue
            }

            try? await database.markFileInProgress(folderId: folder.id, path: stdPath, fileName: fileName, kind: kind)
            let outcome = await DocumentParser.parseWithOutcome(url: fileURL, embedder: embedder, computeEmbeddings: true)
            if Task.isCancelled {
                try? await database.clearInProgressStatuses(paths: [stdPath])
                break
            }
            switch outcome {
            case .parsed(let parsed):
                try await database.upsertDocument(folderId: folder.id, document: parsed.document, chunks: parsed.chunks)
                if folderExisting[stdPath] == nil && globalExisting[stdPath] == nil {
                    currentTotalDocs += 1
                }
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName, kind: kind,
                    status: parsed.wasTruncated ? .truncated : .indexed,
                    detail: parsed.wasTruncated ? "Truncated at per-file limit" : nil
                ))
            case .skipped(let statusKind, let reason):
                try? await database.upsertFileStatus(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: statusKind, detail: reason
                ))
            }
        }

        // Now prune vanished file_statuses (including deleted subdirectories) and vanished DB documents.
        for vanished in vanishedPaths where !relinkedOldPaths.contains(vanished) {
            try? await database.deleteFileStatuses(underPrefix: vanished)
        }
        let refreshedExisting = try await database.existingDocumentFingerprints(folderId: folder.id)
        let deletedIds = refreshedExisting.compactMap { (path, info) -> Int64? in
            fm.fileExists(atPath: path) ? nil : info.id
        }
        if !deletedIds.isEmpty {
            try await database.deleteDocuments(ids: deletedIds)
        }

        let evId = latestEventId ?? FSEventsGetCurrentEventId()
        try await database.markFolderIndexed(folderId: folder.id, date: Date(), fsEventId: evId)
    }

    public func indexFolderWithSummary(
        _ folder: IndexedFolder,
        maxDocumentsLimit: Int? = nil,
        forceReindex: Bool = false,
        onProgress: (@Sendable (IndexProgress) -> Void)? = nil
    ) async throws -> FolderIndexSummary {
        _ = try await database.quarantineInterruptedFiles()
        let quarantinedHashes = try await database.quarantinedPathHashes(folderId: folder.id)

        let rootURL = URL(fileURLWithPath: folder.path)
        let startEventId = FSEventsGetCurrentEventId()
        onProgress?(IndexProgress(phase: .scanning))

        let discovery = discoverAllFilesSafely(in: rootURL)
        let folderExisting = try await database.existingDocumentFingerprintsHashed(folderId: folder.id)
        let discoveredPathHashes = await database.keyedPathHashes(discovery.supported.map(\.path))
        var globalExistingCache: [String: (id: Int64, folderId: Int64, hash: String, modifiedAt: Double, fileSize: Int64)]?
        var currentTotalDocs = try await database.fetchStats().documentCount

        var seenPathHashes = Set<String>()
        seenPathHashes.reserveCapacity(discovery.supported.count)
        var fileStatuses: [IndexedFileEntry] = []
        fileStatuses.reserveCapacity(discovery.unsupported.count + discovery.escapedSymlinks.count + 64)

        var indexedCount = 0
        var unchangedCount = 0
        var skippedCount = 0
        var failedCount = 0
        var processed = 0
        var wasCancelled = false
        let total = discovery.supported.count + discovery.unsupported.count + discovery.escapedSymlinks.count

        // 1. Record escaped symlinks (S-5)
        for escapedURL in discovery.escapedSymlinks {
            let stdPath = escapedURL.standardizedFileURL.path
            let kind = SourceKind.from(fileExtension: escapedURL.pathExtension.lowercased())
            skippedCount += 1
            processed += 1
            fileStatuses.append(IndexedFileEntry(
                folderId: folder.id, path: stdPath, fileName: escapedURL.lastPathComponent,
                kind: kind, status: .skippedSymlinkEscape, detail: "Symlink points outside chosen folder root"
            ))
        }

        // 2. Record ALL unsupported / audio files so EVERY file has a visible status (SPEC-02, SPEC-03)!
        for unsupportedURL in discovery.unsupported {
            let stdPath = unsupportedURL.standardizedFileURL.path
            let ext = unsupportedURL.pathExtension.lowercased()
            let reason = SourceKind.isAudioExtension(ext)
                ? "Audio transcription is not enabled in this build"
                : "Unsupported file format (.\(ext.isEmpty ? "unknown" : ext))"
            skippedCount += 1
            processed += 1
            fileStatuses.append(IndexedFileEntry(
                folderId: folder.id, path: stdPath, fileName: unsupportedURL.lastPathComponent,
                kind: nil, status: .skippedUnsupported, detail: reason
            ))
        }

        // Build lookup of files missing from disk in this folder (only decrypting path_enc for actually missing docs!).
        let discoveredHashSet = Set(discoveredPathHashes)
        var missingByHash: [String: (docId: Int64, pathHash: String)] = [:]
        var relinkedOldPathHashes = Set<String>()
        for (oldPathHash, info) in folderExisting where !discoveredHashSet.contains(oldPathHash) {
            missingByHash[info.hash] = (info.id, oldPathHash)
        }

        var toParse: [(url: URL, path: String, pathHash: String)] = []
        var anyFileStatusChanged = !discovery.unsupported.isEmpty || !discovery.escapedSymlinks.isEmpty || !missingByHash.isEmpty

        for (itemIdx, item) in discovery.supported.enumerated() {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            let fileURL = item.url
            let stdPath = item.path
            let pathHash = discoveredPathHashes[itemIdx]
            let fileName = fileURL.lastPathComponent
            let ext = fileURL.pathExtension.lowercased()
            let kind = SourceKind.from(fileExtension: ext)
            seenPathHashes.insert(pathHash)

            if quarantinedHashes.contains(pathHash) {
                failedCount += 1
                processed += 1
                anyFileStatusChanged = true
                fileStatuses.append(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .quarantined,
                    detail: "Quarantined after previous crash while parsing this file"
                ))
                continue
            }

            let fileSize: Int64
            let modDate: Date
            if let sz = item.fileSize, let md = item.modifiedAt {
                fileSize = sz
                modDate = md
            } else if let attrs = try? FileManager.default.attributesOfItem(atPath: stdPath) {
                fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                modDate = (attrs[.modificationDate] as? Date) ?? Date()
            } else {
                failedCount += 1
                processed += 1
                anyFileStatusChanged = true
                fileStatuses.append(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .failed, detail: "Cannot read file permissions"
                ))
                continue
            }

            if fileSize > Self.maxFileBytes {
                skippedCount += 1
                processed += 1
                anyFileStatusChanged = true
                fileStatuses.append(IndexedFileEntry(
                    folderId: folder.id, path: stdPath, fileName: fileName,
                    kind: kind, status: .skippedTooLarge,
                    detail: "File exceeds 30 MB limit (\(ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)))"
                ))
                continue
            }

            if !forceReindex,
               let prev = folderExisting[pathHash],
               prev.fileSize == fileSize,
               abs(prev.modifiedAt - modDate.timeIntervalSince1970) < 1.0 {
                unchangedCount += 1
                processed += 1
                continue
            }

            if !forceReindex {
                if globalExistingCache == nil {
                    globalExistingCache = try await database.existingDocumentFingerprintsGlobalHashed()
                }
                if let globalPrev = globalExistingCache?[pathHash],
                   globalPrev.folderId != folder.id,
                   globalPrev.fileSize == fileSize,
                   abs(globalPrev.modifiedAt - modDate.timeIntervalSince1970) < 1.0 {
                    unchangedCount += 1
                    processed += 1
                    anyFileStatusChanged = true
                    fileStatuses.append(IndexedFileEntry(
                        folderId: folder.id, path: stdPath, fileName: fileName,
                        kind: kind, status: .indexed, detail: "Already indexed via another folder"
                    ))
                    continue
                }
            }

            anyFileStatusChanged = true

            // Content-hash fast path (ARCH-09): renames & duplicates reuse existing chunks + int8 embeddings in < 5 ms!
            if !forceReindex, (!missingByHash.isEmpty || (globalExistingCache?.isEmpty == false)),
               let hash = Self.streamingSHA256(at: fileURL, ext: ext) {
                let keyedHash = await database.keyedContentHash(hash)
                let renameEntry = missingByHash[keyedHash] ?? missingByHash[hash]
                let renameOldPath: String?
                if let re = renameEntry {
                    renameOldPath = try? await database.decryptDocumentPath(id: re.docId)
                } else {
                    renameOldPath = nil
                }
                if (try? await database.cloneOrRelinkByContentHash(
                    contentHash: hash,
                    targetFolderId: folder.id,
                    newPath: stdPath,
                    newModifiedAt: modDate,
                    newFileSize: fileSize,
                    isRenameFromPath: renameOldPath
                )) == true {
                    if let re = renameEntry {
                        missingByHash.removeValue(forKey: keyedHash)
                        missingByHash.removeValue(forKey: hash)
                        relinkedOldPathHashes.insert(re.pathHash)
                    }
                    unchangedCount += 1
                    processed += 1
                    fileStatuses.append(IndexedFileEntry(
                        folderId: folder.id, path: stdPath, fileName: fileName,
                        kind: kind, status: .indexed, detail: nil
                    ))
                    continue
                }
            }

            toParse.append((fileURL, stdPath, pathHash))
        }

        // Parse & store text in bounded concurrent batches with ONE SQLite transaction per batch (3-4x faster bulk indexing!).
        let batchSize = 16
        var idx = 0
        let computeInline = toParse.count <= 25
        while idx < toParse.count && !wasCancelled {
            if Task.isCancelled {
                wasCancelled = true
                break
            }

            let end = min(toParse.count, idx + batchSize)
            let batch = Array(toParse[idx..<end])
            idx = end

            onProgress?(IndexProgress(
                phase: .indexing,
                processedFiles: processed,
                totalFiles: total,
                currentFileName: batch.first?.url.lastPathComponent,
                indexedDocuments: indexedCount + unchangedCount,
                skippedDocuments: skippedCount,
                failedDocuments: failedCount
            ))

            var batchInProgress = Set<String>()
            var inProgressMeta: [(path: String, fileName: String, kind: SourceKind?)] = []
            inProgressMeta.reserveCapacity(batch.count)
            for item in batch {
                let kind = SourceKind.from(fileExtension: item.url.pathExtension.lowercased())
                batchInProgress.insert(item.path)
                inProgressMeta.append((item.path, item.url.lastPathComponent, kind))
            }
            try? await database.markFilesInProgressBatch(folderId: folder.id, files: inProgressMeta)

            let localEmbedder = self.embedder
            let batchOutcomes: [(url: URL, path: String, pathHash: String, outcome: ParseOutcome)] = await withTaskGroup(of: (URL, String, String, ParseOutcome).self) { group in
                for item in batch {
                    group.addTask {
                        let outcome = await DocumentParser.parseWithOutcome(
                            url: item.url,
                            embedder: localEmbedder,
                            computeEmbeddings: computeInline
                        )
                        return (item.url, item.path, item.pathHash, outcome)
                    }
                }
                var results: [(URL, String, String, ParseOutcome)] = []
                results.reserveCapacity(batch.count)
                for await tuple in group {
                    results.append(tuple)
                }
                return results
            }

            var docsToUpsert: [(document: ParsedDocumentInput, chunks: [ParsedChunkInput])] = []
            var batchStatuses: [IndexedFileEntry] = []
            docsToUpsert.reserveCapacity(batchOutcomes.count)
            batchStatuses.reserveCapacity(batchOutcomes.count)

            for (fileURL, stdPath, pathHash, outcome) in batchOutcomes {
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                let fileName = fileURL.lastPathComponent
                let kind = SourceKind.from(fileExtension: fileURL.pathExtension.lowercased())
                processed += 1

                let statusEntry: IndexedFileEntry
                switch outcome {
                case .parsed(let parsed):
                    let keyedHash = await database.keyedContentHash(parsed.document.contentHash)
                    if !forceReindex, let prev = folderExisting[pathHash], prev.hash == keyedHash || prev.hash == parsed.document.contentHash {
                        unchangedCount += 1
                        statusEntry = IndexedFileEntry(
                            folderId: folder.id, path: stdPath, fileName: fileName,
                            kind: kind, status: .indexed, detail: nil
                        )
                    } else if let limit = maxDocumentsLimit,
                              folderExisting[pathHash] == nil,
                              globalExistingCache?[pathHash] == nil,
                              currentTotalDocs >= limit {
                        skippedCount += 1
                        statusEntry = IndexedFileEntry(
                            folderId: folder.id, path: stdPath, fileName: fileName,
                            kind: kind, status: .skippedTrialLimit,
                            detail: "Trial limit (\(limit) files) reached — activate a license for unlimited files"
                        )
                    } else {
                        docsToUpsert.append((parsed.document, parsed.chunks))
                        if folderExisting[pathHash] == nil && globalExistingCache?[pathHash] == nil {
                            currentTotalDocs += 1
                        }
                        indexedCount += 1
                        statusEntry = IndexedFileEntry(
                            folderId: folder.id, path: stdPath, fileName: fileName,
                            kind: kind,
                            status: parsed.wasTruncated ? .truncated : .indexed,
                            detail: parsed.wasTruncated ? "Truncated at per-file limit (1.5 MB / 1,200 passages / 18 s)" : nil
                        )
                    }

                case .skipped(let statusKind, let reason):
                    if statusKind == .failed {
                        failedCount += 1
                    } else {
                        skippedCount += 1
                    }
                    statusEntry = IndexedFileEntry(
                        folderId: folder.id, path: stdPath, fileName: fileName,
                        kind: kind, status: statusKind, detail: reason
                    )
                }

                fileStatuses.append(statusEntry)
                batchStatuses.append(statusEntry)
                batchInProgress.remove(stdPath)
            }

            if !docsToUpsert.isEmpty || !batchStatuses.isEmpty {
                try await database.upsertDocumentsBatch(
                    folderId: folder.id,
                    documents: docsToUpsert,
                    statuses: batchStatuses
                )
            }

            // User-initiated Stop must NEVER leave any file stuck as `inProgress` (which the next run
            // would otherwise treat as a parser crash and permanently quarantine).
            if !batchInProgress.isEmpty {
                try? await database.clearInProgressStatuses(paths: Array(batchInProgress))
                batchInProgress.removeAll()
            }
        }

        // Phase 2: populate any deferred semantic embeddings in cancellable, memory-bounded batches (F1, F5).
        // Uses 64-chunk batches to saturate batched `[8, L]` CoreML workers cleanly (3-4x Intel throughput).
        if !wasCancelled {
            while !Task.isCancelled {
                let pending = try await database.chunksMissingEmbeddings(limit: 64)
                if pending.isEmpty { break }
                if Task.isCancelled {
                    wasCancelled = true
                    break
                }
                let thermal = ProcessInfo.processInfo.thermalState
                if ProcessInfo.processInfo.isLowPowerModeEnabled || thermal == .serious || thermal == .critical {
                    try? await Task.sleep(for: .milliseconds(thermal == .critical ? 400 : 120))
                    if Task.isCancelled {
                        wasCancelled = true
                        break
                    }
                }
                let vectors: [[Float]] = autoreleasepool {
                    embedder.embedBatch(pending.map(\.embedInput))
                }
                var updates: [(Int64, Int32, Int64, [Float])] = []
                updates.reserveCapacity(pending.count)
                for (idx, item) in pending.enumerated() {
                    let vec = idx < vectors.count ? vectors[idx] : []
                    if !vec.isEmpty {
                        updates.append((item.chunkId, item.kindId, item.folderId, vec))
                    }
                }
                if !updates.isEmpty {
                    try await database.updateChunkEmbeddings(updates)
                }
                if wasCancelled { break }
            }
        }

        if !wasCancelled {
            onProgress?(IndexProgress(
                phase: .pruning,
                processedFiles: total,
                totalFiles: total,
                indexedDocuments: indexedCount + unchangedCount,
                skippedDocuments: skippedCount,
                failedDocuments: failedCount
            ))
            let deletedIds = folderExisting.compactMap { (pathHash, info) -> Int64? in
                (seenPathHashes.contains(pathHash) || relinkedOldPathHashes.contains(pathHash)) ? nil : info.id
            }
            if !deletedIds.isEmpty {
                try await database.deleteDocuments(ids: deletedIds)
                anyFileStatusChanged = true
            }
            // Fast path on unchanged re-scan: skip status table rewrite completely when nothing changed!
            if anyFileStatusChanged || !toParse.isEmpty {
                var seenStatusPaths = Set(fileStatuses.map(\.path))
                for (itemIdx, item) in discovery.supported.enumerated() where folderExisting[discoveredPathHashes[itemIdx]] != nil {
                    let stdPath = item.path
                    if seenStatusPaths.insert(stdPath).inserted {
                        fileStatuses.append(IndexedFileEntry(
                            folderId: folder.id, path: stdPath, fileName: item.url.lastPathComponent,
                            kind: SourceKind.from(fileExtension: item.url.pathExtension.lowercased()),
                            status: .indexed, detail: nil
                        ))
                    }
                }
                try await database.replaceFileStatuses(folderId: folder.id, entries: fileStatuses)
            }
            try await database.markFolderIndexed(folderId: folder.id, date: Date(), fsEventId: startEventId)
        }

        onProgress?(IndexProgress(
            phase: wasCancelled ? .cancelled : .complete,
            processedFiles: processed,
            totalFiles: total,
            indexedDocuments: indexedCount + unchangedCount,
            skippedDocuments: skippedCount,
            failedDocuments: failedCount
        ))

        let refreshed = try await database.fetchFolder(byPath: folder.path) ?? folder
        return FolderIndexSummary(
            folder: refreshed,
            indexedCount: indexedCount,
            unchangedCount: unchangedCount,
            skippedCount: skippedCount,
            failedCount: failedCount,
            wasCancelled: wasCancelled
        )
    }

    private static func streamingSHA256(at url: URL, ext: String) -> String? {
        let targetURL = ext == "rtfd" ? url.appendingPathComponent("TXT.rtf") : url
        guard let fh = FileHandle(forReadingAtPath: targetURL.path) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = fh.readData(ofLength: 65_536)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct DiscoveredSupportedFile {
        let url: URL
        let path: String
        let fileSize: Int64?
        let modifiedAt: Date?
    }

    /// Discovers ALL non-hidden regular files strictly inside `root` (SPEC-02/SPEC-03 + S-5 symlink containment).
    /// Prefetches fileSize & contentModificationDate in a single enumerator pass for fast 100k unchanged re-scans.
    private func discoverAllFilesSafely(in root: URL) -> (supported: [DiscoveredSupportedFile], unsupported: [URL], escapedSymlinks: [URL]) {
        let fm = FileManager.default
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL.path
        let rootPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"

        let prefetchKeys: [URLResourceKey] = [
            .isDirectoryKey, .isPackageKey, .isHiddenKey, .isSymbolicLinkKey,
            .fileSizeKey, .contentModificationDateKey
        ]
        let prefetchKeySet = Set(prefetchKeys)
        let stdRoot = root.standardizedFileURL
        let stdRootPath = stdRoot.path
        let stripPrivatePrefix = !stdRootPath.hasPrefix("/private")
        guard let enumerator = fm.enumerator(
            at: stdRoot,
            includingPropertiesForKeys: prefetchKeys,
            options: [.skipsHiddenFiles]
        ) else {
            return ([], [], [])
        }

        var supported: [DiscoveredSupportedFile] = []
        var unsupported: [URL] = []
        var escapedSymlinks: [URL] = []

        while let next = enumerator.nextObject() as? URL {
            let ext = next.pathExtension.lowercased()
            let values = try? next.resourceValues(forKeys: prefetchKeySet)
            let isDir = values?.isDirectory ?? false
            let isPackage = values?.isPackage ?? false
            let isSymlink = values?.isSymbolicLink ?? false

            if isSymlink {
                let targetPath = next.resolvingSymlinksInPath().standardizedFileURL.path
                let staysInside = targetPath == resolvedRoot || targetPath.hasPrefix(rootPrefix)
                if !staysInside {
                    if isDir { enumerator.skipDescendants() }
                    escapedSymlinks.append(next)
                    continue
                }
            }

            let rawPath = next.path
            let normalizedPath = (stripPrivatePrefix && rawPath.hasPrefix("/private/"))
                ? String(rawPath.dropFirst(8))
                : rawPath

            if ext == "rtfd" {
                let sz = values?.fileSize.map(Int64.init)
                supported.append(DiscoveredSupportedFile(url: next, path: normalizedPath, fileSize: sz, modifiedAt: values?.contentModificationDate))
                enumerator.skipDescendants()
                continue
            }

            if isDir {
                if Self.ignoredDirectoryNames.contains(next.lastPathComponent) || isPackage {
                    enumerator.skipDescendants()
                }
                continue
            }

            if SourceKind.supportedExtensions.contains(ext) {
                let sz = values?.fileSize.map(Int64.init)
                supported.append(DiscoveredSupportedFile(url: next, path: normalizedPath, fileSize: sz, modifiedAt: values?.contentModificationDate))
            } else {
                unsupported.append(next)
            }
        }
        return (
            supported.sorted { $0.path < $1.path },
            unsupported.sorted { $0.path < $1.path },
            escapedSymlinks.sorted { $0.path < $1.path }
        )
    }
}
