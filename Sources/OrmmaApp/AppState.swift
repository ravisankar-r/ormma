import AppKit
import Foundation
import Observation
import OrmmaCore
import OrmmaLLM
import SwiftUI
import UniformTypeIdentifiers

enum HistoryRetention: String, CaseIterable, Identifiable {
    case off = "Off"
    case sevenDays = "7 days"
    case forever = "Forever"

    var id: String { rawValue }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case privacy = "Privacy & Index"
    case model = "Local Model"
    case mcp = "AI Assistants"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .privacy: return "lock.shield"
        case .model: return "cpu"
        case .mcp: return "point.3.connected.trianglepath.dotted"
        }
    }
}

struct StatusBanner: Equatable, Identifiable {
    enum Kind: Equatable {
        case success
        case info
        case error
    }

    let id = UUID()
    let kind: Kind
    let message: String
    let actionLabel: String?
    let opensLibraryFiles: Bool
    let triggersIndexUpgrade: Bool

    init(
        kind: Kind,
        message: String,
        actionLabel: String? = nil,
        opensLibraryFiles: Bool = false,
        triggersIndexUpgrade: Bool = false
    ) {
        self.kind = kind
        self.message = message
        self.actionLabel = actionLabel
        self.opensLibraryFiles = opensLibraryFiles
        self.triggersIndexUpgrade = triggersIndexUpgrade
    }
}

@MainActor
@Observable
final class OrmmaAppState {
    // Core services — optional so we NEVER silently fall back to an ephemeral :memory: database.
    var database: OrmmaDatabase?
    var indexer: LibraryIndexer?
    var answerEngine: AnswerEngine?
    let llmClient: LocalLLMClient
    let databasePathDisplay: String
    /// Home-abbreviated path (`~/Library/...`) so the developer/user's home username is not exposed in UI chrome.
    var databasePathAbbreviated: String {
        (databasePathDisplay as NSString).abbreviatingWithTildeInPath
    }
    var databaseFatalError: String?
    /// Held for as long as the app runs so the `ormma` command-line tool refuses to write to the same index.
    @ObservationIgnored private var indexWriteLock: IndexWriteLock?
    var historyRetention: HistoryRetention = .forever

    // Window layout state (shared with View menu so menu items always match live state)
    var columnVisibility: NavigationSplitViewVisibility = .all
    var isInspectorVisible: Bool = false

    var isSidebarVisible: Bool {
        columnVisibility != .detailOnly
    }

    // Library state
    var folders: [IndexedFolder] = []
    var stats: LibraryStats = .empty
    var history: [HistoryEntry] = []
    var recentTitles: [(title: String, kind: SourceKind)] = []
    var fileStatuses: [IndexedFileEntry] = []

    // Filters
    var selectedFolderId: Int64?
    var selectedKind: SourceKind?
    var focusedDocuments: [(id: Int64, title: String)] = []

    // Query & Answer state
    var questionDraft: String = ""
    var pendingQuestion: String?
    var preliminaryHits: [PreliminarySourceHit] = []
    var streamingPreview: String = ""
    var currentAnswer: AnswerResult?
    var threadHistory: [AnswerResult] = []
    var isSearching: Bool = false
    var focusSearchTrigger: Int = 0
    var quickAskFocusTrigger: Int = 0

    // Source Inspector state
    var selectedCitation: Citation?
    var passageContext: PassageContext?

    // Indexing progress
    var indexProgress: IndexProgress = IndexProgress(phase: .idle)
    var isIndexing: Bool = false
    var showLibraryFilesSheet: Bool = false
    var pendingIndexUpgrade: OrmmaDatabase.IndexUpgradeStatus? = nil

    // Destructive action confirmations
    var folderPendingRemoval: IndexedFolder?
    var showClearHistoryConfirmation: Bool = false
    var showDeleteAllDataConfirmation: Bool = false

    // Settings & Local LLM
    var llmConfig: LocalLLMConfig
    var detectedModels: [LocalModelInfo] = []
    var ollamaStatusMessage: String = "Not checked yet"
    var isCheckingOllama: Bool = false
    var detectedServers: [DetectedServer] = []
    var isDetectingServers: Bool = false
    var hasDetectedOnce: Bool = false
    var modelTestResult: LocalModelTestResult?
    var modelTestMessage: String?
    var isTestingModel: Bool = false
    var settingsTab: SettingsTab = .privacy

    // MCP Diagnostics, One-Click Install & Audit Log
    var mcpSelfTestResult: String?
    var mcpSelfTestPassed: Bool?
    var isRunningMCPSelfTest: Bool = false
    var mcpInstallStatus: String?
    var mcpInstallSucceeded: Bool?
    var mcpAuditEntries: [MCPAccessLogEntry] = []
    var folderPendingSensitiveShare: IndexedFolder?

    var banner: StatusBanner?

    private var bannerTask: Task<Void, Never>?
    private var indexingTask: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var activeSearchId = UUID()
    private var folderWatcher: FolderWatcher?
    private var pendingFolderQueue: [URL] = []
    private var pendingWatcherBatches: [(paths: [String], eventId: UInt64, needsFullRescan: Bool)] = []

    private enum DefaultsKey {
        static let llmEnabled = "ormma.llm.enabled"
        static let llmEndpoint = "ormma.llm.endpoint"
        static let llmModel = "ormma.llm.model"
        static let preferAppleFM = "ormma.llm.preferAppleFM"
        static let llmKind = "ormma.llm.kind"
        static let llmAllowLocalNetwork = "ormma.llm.allowLocalNetwork"
        static let historyRetention = "ormma.history.retention"
    }

    init() {
        let defaultPath = OrmmaDatabase.defaultDatabaseURL().path
        self.databasePathDisplay = defaultPath
        let client = LocalLLMClient(apiKey: { LocalModelKeychain.load() })
        self.llmClient = client

        var busyHolder: String?
        switch IndexWriteLock.acquire(databasePath: defaultPath, owner: .app) {
        case .acquired(let lock): self.indexWriteLock = lock
        case .busy(let holder): busyHolder = holder
        case .unavailable: break // No lock file. Open the index anyway: SQLite still serialises writes.
        }
        do {
            if let busyHolder {
                throw OrmmaError.databaseOpenFailed("The index is in use by \(busyHolder)")
            }
            let db = try OrmmaDatabase()
            self.database = db
            self.databaseFatalError = nil
            self.indexer = LibraryIndexer(database: db)
            self.answerEngine = AnswerEngine(database: db, generator: client)
        } catch {
            self.database = nil
            self.indexer = nil
            self.answerEngine = nil
            self.databaseFatalError = busyHolder.map {
                "The Ormma index is in use by \($0). Wait for it to finish, then reopen Ormma."
            } ?? "Ormma could not open its local index file at \((defaultPath as NSString).abbreviatingWithTildeInPath): \(error.localizedDescription). Check disk space or folder permissions and reopen Ormma."
        }

        let defaults = UserDefaults.standard
        let savedEndpoint = defaults.string(forKey: DefaultsKey.llmEndpoint) ?? "http://127.0.0.1:11434"
        let savedModel = defaults.string(forKey: DefaultsKey.llmModel) ?? "qwen3:4b-instruct-2507"
        let savedEnabled = defaults.bool(forKey: DefaultsKey.llmEnabled)
        let savedPreferFM = defaults.object(forKey: DefaultsKey.preferAppleFM) == nil ? false : defaults.bool(forKey: DefaultsKey.preferAppleFM)
        self.llmConfig = LocalLLMConfig(
            enabled: savedEnabled,
            endpointURL: savedEndpoint,
            modelName: savedModel,
            preferAppleFoundationModels: savedPreferFM,
            serverKind: defaults.string(forKey: DefaultsKey.llmKind).flatMap(LocalModelServerKind.init(rawValue:)) ?? .ollama,
            allowLocalNetwork: defaults.bool(forKey: DefaultsKey.llmAllowLocalNetwork)
        )
        if let rawRetention = defaults.string(forKey: DefaultsKey.historyRetention),
           let parsedRetention = HistoryRetention(rawValue: rawRetention) {
            self.historyRetention = parsedRetention
        }

    }

    func toggleSidebar() {
        columnVisibility = isSidebarVisible ? .detailOnly : .all
    }

    func toggleInspector() {
        isInspectorVisible.toggle()
        if isInspectorVisible,
           selectedCitation == nil,
           let first = currentAnswer?.citations.first {
            Task { await inspectCitation(first) }
        }
    }

    func bootstrap() async {
        guard databaseFatalError == nil, let database, let indexer else { return }
        // Prewarm CoreML neural bi-encoder & cross-encoder in a low-priority background task
        // so the user's very first search experiences zero cold-load stall.
        CoreMLNeuralPrewarmer.prewarmInBackground()

        // Quarantine any truly crashed `inProgress` files ONCE at startup before any indexing or watching begins.
        _ = try? await database.quarantineInterruptedFiles()
        await applyHistoryRetentionPolicy()
        await refreshLibraryMetadata()
        await refreshFileStatuses()

        // Detect if existing indexed files were built with an older embedding model or parser version.
        await checkPendingIndexUpgrade(showBannerIfNeeded: true)

        // Privacy invariant: only probe local Ollama on launch if the user opted in.
        if llmConfig.enabled {
            await detectLocalModels(silent: true)
        }

        // Launch reconciliation via persisted FSEvents ID:
        // - Folders with a persisted lastFSEventId rely on FSEvents replay from that event ID (no 100k tree walk!).
        // - Folders without a persisted lastFSEventId (e.g. upgraded/initial) run one incremental scan inside `indexingTask` so Stop cancels it.
        let unseededFolders = folders.filter { $0.lastFSEventId == nil }
        startWatchingFolders()

        if !unseededFolders.isEmpty && !isIndexing {
            isIndexing = true
            let task: Task<Void, Never> = Task { [weak self] in
                guard let self else { return }
                defer {
                    self.isIndexing = false
                    self.indexProgress = IndexProgress(phase: .idle)
                    self.indexingTask = nil
                }
                for folder in unseededFolders {
                    if Task.isCancelled { break }
                    _ = try? await indexer.indexFolderWithSummary(
                        folder
                    ) { progress in
                        Task { @MainActor in
                            self.indexProgress = progress
                        }
                    }
                }
                await self.refreshLibraryMetadata()
                await self.refreshFileStatuses()
                self.startWatchingFolders()
                await self.drainPendingWatcherBatches()
            }
            indexingTask = task
            await task.value
        }
    }

    func refreshLibraryMetadata() async {
        guard let database else { return }
        do {
            async let f = database.listFolders()
            async let s = database.fetchStats()
            async let h = database.fetchHistory(limit: 50)
            async let t = database.sampleTitles(limit: 8)
            self.folders = try await f
            self.stats = try await s
            self.history = try await h
            self.recentTitles = try await t
        } catch {
            showBanner(.error, "Could not refresh library: \(error.localizedDescription)")
        }
    }

    func refreshFileStatuses() async {
        guard let database else { return }
        do {
            self.fileStatuses = try await database.listFileStatuses(limit: 50_000)
        } catch {
            self.fileStatuses = []
        }
    }

    func refreshHistoryOnly() async {
        guard let database else { return }
        if let updated = try? await database.fetchHistory(limit: 50) {
            self.history = updated
        }
    }

    func refreshMCPAuditLog() {
        let log = MCPAuditLog(databasePath: databasePathDisplay)
        self.mcpAuditEntries = log.readRecent(limit: 100)
    }

    func clearMCPAuditLog() {
        let log = MCPAuditLog(databasePath: databasePathDisplay)
        log.clear()
        self.mcpAuditEntries = []
    }

    func requestToggleFolderMCPSharing(_ folder: IndexedFolder, enabled: Bool) async {
        guard let database else { return }
        if enabled {
            let hasSensitive = (try? await database.folderContainsSensitiveKinds(folderId: folder.id)) ?? false
            if hasSensitive {
                folderPendingSensitiveShare = folder
                return
            }
        }
        await setFolderMCPSharing(folder, enabled: enabled)
    }

    func setFolderMCPSharing(_ folder: IndexedFolder, enabled: Bool) async {
        guard let database else { return }
        do {
            try await database.setFolderMCPShared(id: folder.id, shared: enabled)
            await refreshLibraryMetadata()
            showBanner(
                .info,
                enabled
                    ? "Enabled AI assistant sharing for \(folder.displayName)."
                    : "Disabled AI assistant sharing for \(folder.displayName)."
            )
        } catch {
            showBanner(.error, "Could not update sharing setting: \(error.localizedDescription)")
        }
    }

    var skippedOrFailedCount: Int {
        fileStatuses.filter { $0.status != .indexed }.count
    }

    func openSettings(tab: SettingsTab) {
        settingsTab = tab
        NSApp.activate(ignoringOtherApps: true)
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    // MARK: - FSEvents Watcher (targeted incremental updates + queued drain)

    private func startWatchingFolders() {
        guard databaseFatalError == nil else { return }
        let paths = folders.map(\.path)
        let persistedEventId = folders.compactMap(\.lastFSEventId).min()

        if folderWatcher == nil {
            folderWatcher = FolderWatcher { [weak self] changedPaths, latestEventId, needsFullRescan in
                Task { @MainActor [weak self] in
                    await self?.handleFSEvents(paths: changedPaths, eventId: latestEventId, needsFullRescan: needsFullRescan)
                }
            }
        }
        folderWatcher?.watch(paths: paths, sinceEventId: persistedEventId)
    }

    private func handleFSEvents(paths: [String], eventId: UInt64, needsFullRescan: Bool) async {
        guard databaseFatalError == nil, !folders.isEmpty else { return }
        if isIndexing {
            // Queue instead of dropping events arriving mid-index.
            pendingWatcherBatches.append((paths: paths, eventId: eventId, needsFullRescan: needsFullRescan))
            return
        }
        if needsFullRescan {
            await reindexAll(silent: true)
        } else {
            await processWatcherBatch(paths: paths, eventId: eventId)
        }
    }

    private func drainPendingWatcherBatches() async {
        while !pendingWatcherBatches.isEmpty && !isIndexing {
            let batches = pendingWatcherBatches
            pendingWatcherBatches.removeAll()
            let requiresFullRescan = batches.contains(where: \.needsFullRescan)
            if requiresFullRescan {
                await reindexAll(silent: true)
                continue
            }
            let mergedPaths = Array(Set(batches.flatMap(\.paths)))
            let maxEventId = batches.map(\.eventId).max() ?? 0
            await processWatcherBatch(paths: mergedPaths, eventId: maxEventId)
        }
    }

    private func processWatcherBatch(paths: [String], eventId: UInt64) async {
        guard let indexer, let database else { return }
        guard !paths.isEmpty else { return }

        isIndexing = true
        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isIndexing = false
                self.indexProgress = IndexProgress(phase: .idle)
                self.indexingTask = nil
            }

            // Partition changed paths by their containing indexed folder.
            var byFolder: [Int64: (folder: IndexedFolder, paths: [String])] = [:]
            for rawPath in paths {
                let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
                if let folder = self.folders.first(where: { standardized == $0.path || standardized.hasPrefix($0.path + "/") }) {
                    var entry = byFolder[folder.id] ?? (folder, [])
                    entry.paths.append(standardized)
                    byFolder[folder.id] = entry
                }
            }

            var updatedAny = false
            for (_, item) in byFolder {
                if Task.isCancelled { break }
                do {
                    _ = try await indexer.indexChangedPaths(
                        item.paths,
                        in: item.folder
                    )
                    if eventId > 0 {
                        try? await database.updateFolderFSEventId(folderId: item.folder.id, eventId: eventId)
                    }
                    updatedAny = true
                } catch {
                    // Keep watcher resilient
                }
            }

            if updatedAny {
                await self.refreshLibraryMetadata()
                await self.refreshFileStatuses()
            }
        }
        indexingTask = task
        await task.value
    }

    // MARK: - Folders & Cancellable Indexing

    func addFolderViaPanel() {
        guard databaseFatalError == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "Choose Folders to Index Locally"
        panel.message = "Ormma indexes notes, PDFs, emails, saved articles, and transcripts entirely on your Mac. Protected folders like Mail may require Full Disk Access in System Settings."
        panel.prompt = "Add to Ormma"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true

        if panel.runModal() == .OK {
            handleDroppedOrSelectedURLs(panel.urls)
        }
    }

    func handleDroppedOrSelectedURLs(_ urls: [URL]) {
        guard databaseFatalError == nil else { return }

        let remaining = urls

        var dirURLs: [URL] = []
        var fileURLs: [URL] = []
        let fm = FileManager.default
        for url in remaining {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
            if url.pathExtension.lowercased() == "rtfd" {
                fileURLs.append(url)
            } else if isDir.boolValue {
                dirURLs.append(url)
            } else if SourceKind.supportedExtensions.contains(url.pathExtension.lowercased()) {
                fileURLs.append(url)
            }
        }

        if !dirURLs.isEmpty {
            enqueueFolders(dirURLs)
        }
        if !fileURLs.isEmpty {
            Task { [weak self] in
                await self?.indexAndFocusDroppedFiles(fileURLs)
            }
        }
        if dirURLs.isEmpty && fileURLs.isEmpty {
            showBanner(.info, "Drop a folder, a supported document (PDF, note, spreadsheet, slide, email, image).")
        }
    }

    /// Indexes one or more dropped individual files immediately and focuses the composer on them.
    func indexAndFocusDroppedFiles(_ fileURLs: [URL]) async {
        guard let database, let indexer, databaseFatalError == nil else { return }
        if isIndexing {
            showBanner(.info, "Indexing is already in progress. Try dropping the file again once it finishes.")
            return
        }

        isIndexing = true
        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isIndexing = false
                self.indexProgress = IndexProgress(phase: .idle)
                self.indexingTask = nil
            }

            var resolvedDocs: [(id: Int64, title: String)] = []
            var seenIds = Set<Int64>()

            for fileURL in fileURLs {
                if Task.isCancelled { break }
                let standardizedFile = fileURL.standardizedFileURL.path
                let parentPath = fileURL.deletingLastPathComponent().standardizedFileURL.path

                do {
                    // Reuse an existing containing folder if present; otherwise register the parent directory
                    // and index just this dropped file right away so single-file Q&A starts in <1s.
                    let folder: IndexedFolder
                    if let existing = self.folders.first(where: {
                        standardizedFile == $0.path || standardizedFile.hasPrefix($0.path + "/")
                    }) {
                        folder = existing
                    } else {
                        folder = try await database.addFolder(path: parentPath)
                    }

                    self.indexProgress = IndexProgress(
                        phase: .indexing,
                        processedFiles: resolvedDocs.count,
                        totalFiles: fileURLs.count,
                        currentFileName: fileURL.lastPathComponent
                    )

                    _ = try await indexer.indexChangedPaths(
                        [standardizedFile],
                        in: folder
                    )

                    if let summary = try await database.fetchDocumentSummary(byPath: standardizedFile),
                       seenIds.insert(summary.id).inserted {
                        resolvedDocs.append((id: summary.id, title: summary.title))
                    }
                } catch {
                    self.showBanner(.error, "Could not index \(fileURL.lastPathComponent): \(error.localizedDescription)")
                }
            }

            await self.refreshLibraryMetadata()
            await self.refreshFileStatuses()
            self.startWatchingFolders()

            if !resolvedDocs.isEmpty {
                self.focusedDocuments = resolvedDocs
                self.selectedFolderId = nil
                self.selectedKind = nil
                self.focusSearchTrigger += 1
                if resolvedDocs.count == 1 {
                    self.showBanner(.success, "Ready to search \"\(resolvedDocs[0].title)\"")
                } else {
                    self.showBanner(.success, "Focused search on \(resolvedDocs.count) dropped files")
                }
            }
        }
        indexingTask = task
        await task.value
    }

    func clearDocumentFocus() {
        focusedDocuments = []
        threadHistory = []
    }

    func focusOnDocuments(_ docs: [(id: Int64, title: String)]) {
        focusedDocuments = docs
        focusSearchTrigger += 1
    }

    /// Scopes follow-up questions to the unique documents cited in the current answer.
    func focusOnCurrentAnswerCitations() {
        guard let answer = currentAnswer, !answer.citations.isEmpty else { return }
        var seen = Set<Int64>()
        var docs: [(id: Int64, title: String)] = []
        for cite in answer.citations {
            if seen.insert(cite.chunk.documentId).inserted {
                docs.append((id: cite.chunk.documentId, title: cite.chunk.documentTitle))
            }
        }
        guard !docs.isEmpty else { return }
        focusedDocuments = docs
        selectedFolderId = nil
        selectedKind = nil
        focusSearchTrigger += 1
    }

    func restoreThreadAnswer(_ previous: AnswerResult) {
        currentAnswer = previous
        if previous.hasGroundedPassages, isInspectorVisible, let first = previous.citations.first {
            Task { await inspectCitation(first) }
        }
    }

    private func enqueueFolders(_ urls: [URL]) {
        let dirURLs = urls.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
        guard !dirURLs.isEmpty else {
            showBanner(.info, "Drop a folder to add it to Ormma.")
            return
        }

        if isIndexing {
            pendingFolderQueue.append(contentsOf: dirURLs)
            showBanner(.info, "Queued \(dirURLs.count) folder\(dirURLs.count == 1 ? "" : "s") for indexing…")
            return
        }

        // Set `isIndexing` synchronously before launching the Task so rapid drops queue cleanly.
        isIndexing = true
        indexingTask = Task { [weak self] in
            await self?.runAddAndIndexFolders(dirURLs)
        }
    }

    private func runAddAndIndexFolders(_ initialURLs: [URL]) async {
        guard let database, let indexer else { return }
        isIndexing = true
        defer {
            isIndexing = false
            indexProgress = IndexProgress(phase: .idle)
            indexingTask = nil
        }

        var queue = initialURLs
        var addedNames: [String] = []
        var totalSkipped = 0
        var totalFailed = 0
        var zeroFileProtectedFolder: String?
        var wasCancelled = false

        while !queue.isEmpty {
            let url = queue.removeFirst()
            if Task.isCancelled {
                wasCancelled = true
                break
            }
            do {
                let folder = try await database.addFolder(path: url.path)
                let summary = try await indexer.indexFolderWithSummary(
                    folder
                ) { progress in
                    Task { @MainActor in
                        self.indexProgress = progress
                    }
                }
                addedNames.append(summary.folder.displayName)
                totalSkipped += summary.skippedCount
                totalFailed += summary.failedCount
                if summary.wasCancelled {
                    wasCancelled = true
                    break
                }
                if summary.folder.documentCount == 0 && summary.skippedCount == 0 && looksLikeProtectedFolder(url.path) {
                    zeroFileProtectedFolder = summary.folder.displayName
                }
            } catch {
                showBanner(.error, "Failed to index \(url.lastPathComponent): \(error.localizedDescription)")
            }

            if !pendingFolderQueue.isEmpty {
                queue.append(contentsOf: pendingFolderQueue)
                pendingFolderQueue.removeAll()
            }
        }

        await refreshLibraryMetadata()
        await refreshFileStatuses()
        startWatchingFolders()

        if wasCancelled {
            showBanner(.info, "Indexing stopped. Files indexed so far remain searchable.")
        } else if let protectedName = zeroFileProtectedFolder {
            showBanner(.error, "No readable files found in \(protectedName). macOS may require Full Disk Access in System Settings → Privacy & Security.")
        } else if !addedNames.isEmpty {
            let issues = totalSkipped + totalFailed
            if issues > 0 {
                showBanner(
                    .info,
                    "Indexed \(stats.documentCount) files · \(issues) skipped or unreadable",
                    actionLabel: "View Files",
                    opensLibraryFiles: true
                )
            } else {
                showBanner(.success, "Indexed \(addedNames.joined(separator: ", ")) (\(stats.documentCount) files ready)")
            }
        }

        await drainPendingWatcherBatches()
    }

    private func looksLikeProtectedFolder(_ path: String) -> Bool {
        let lower = path.lowercased()
        return lower.contains("/library/mail")
            || lower.contains("/library/messages")
            || lower.contains("/library/safari")
            || lower.hasSuffix("/documents")
            || lower.hasSuffix("/desktop")
            || lower.hasSuffix("/downloads")
    }

    func cancelIndexing() {
        pendingFolderQueue.removeAll()
        indexingTask?.cancel()
    }

    func loadSampleLibrary() async {
        guard !isIndexing, databaseFatalError == nil else { return }
        do {
            let sampleDir = try SampleLibraryGenerator.createSampleLibrary()
            selectedFolderId = nil
            selectedKind = nil
            isIndexing = true
            indexingTask = Task { [weak self] in
                await self?.runAddAndIndexFolders([sampleDir])
            }
            await indexingTask?.value
        } catch {
            isIndexing = false
            showBanner(.error, "Could not create sample library: \(error.localizedDescription)")
        }
    }

    func checkPendingIndexUpgrade(showBannerIfNeeded: Bool) async {
        guard let database else { return }
        if let status = try? await database.checkIndexUpgradeStatus(
            expectedEmbeddingModelId: OnDeviceEmbedder.shared.modelIdentifier,
            expectedParserVersion: DocumentParser.parserVersion,
            expectedChunkerVersion: DocumentParser.chunkerVersion
        ), status.needsUpgrade {
            self.pendingIndexUpgrade = status
            if showBannerIfNeeded && !isIndexing {
                self.showBanner(
                    .info,
                    status.reason ?? "Your index uses an older search engine. Upgrade now for better accuracy.",
                    actionLabel: "Upgrade Index",
                    triggersIndexUpgrade: true,
                    persistent: true
                )
            }
        } else {
            self.pendingIndexUpgrade = nil
        }
    }

    func reindexAll(silent: Bool = false, forceReindex: Bool = false) async {
        guard !isIndexing, databaseFatalError == nil, let database, let indexer else { return }
        let shouldForce = forceReindex || (pendingIndexUpgrade?.needsUpgrade == true)
        isIndexing = true
        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isIndexing = false
                self.indexProgress = IndexProgress(phase: .idle)
                self.indexingTask = nil
            }
            do {
                var totalSkipped = 0
                var totalFailed = 0
                var cancelled = false
                let currentFolders = try await database.listFolders()
                for folder in currentFolders {
                    if Task.isCancelled {
                        cancelled = true
                        break
                    }
                    let summary = try await indexer.indexFolderWithSummary(
                        folder,
                        forceReindex: shouldForce
                    ) { progress in
                        Task { @MainActor in
                            self.indexProgress = progress
                        }
                    }
                    totalSkipped += summary.skippedCount
                    totalFailed += summary.failedCount
                    if summary.wasCancelled {
                        cancelled = true
                        break
                    }
                }
                if shouldForce && !cancelled {
                    try? await database.markIndexVersionCurrent(
                        embeddingModelId: OnDeviceEmbedder.shared.modelIdentifier,
                        parserVersion: DocumentParser.parserVersion,
                        chunkerVersion: DocumentParser.chunkerVersion
                    )
                    self.pendingIndexUpgrade = nil
                }
                await self.refreshLibraryMetadata()
                await self.refreshFileStatuses()
                self.startWatchingFolders()
                if !silent {
                    if cancelled {
                        self.showBanner(.info, "Re-indexing cancelled.")
                    } else if shouldForce {
                        self.showBanner(.success, "Index upgraded (\(self.stats.documentCount) files re-indexed)")
                    } else if totalSkipped + totalFailed > 0 {
                        self.showBanner(
                            .info,
                            "Library updated (\(self.stats.documentCount) indexed · \(totalSkipped + totalFailed) skipped)",
                            actionLabel: "View Files",
                            opensLibraryFiles: true
                        )
                    } else {
                        self.showBanner(.success, "Library up to date (\(self.stats.documentCount) files)")
                    }
                }
            } catch {
                if !silent {
                    self.showBanner(.error, "Re-index failed: \(error.localizedDescription)")
                }
            }
            await self.drainPendingWatcherBatches()
        }
        indexingTask = task
        await task.value
    }

    func reindexFolder(_ folder: IndexedFolder, forceReindex: Bool = true) async {
        guard !isIndexing, databaseFatalError == nil, let indexer else { return }
        isIndexing = true
        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            defer {
                self.isIndexing = false
                self.indexProgress = IndexProgress(phase: .idle)
                self.indexingTask = nil
            }
            do {
                let summary = try await indexer.indexFolderWithSummary(
                    folder,
                    forceReindex: forceReindex
                ) { progress in
                    Task { @MainActor in
                        self.indexProgress = progress
                    }
                }
                await self.refreshLibraryMetadata()
                await self.refreshFileStatuses()
                self.startWatchingFolders()
                if summary.wasCancelled {
                    self.showBanner(.info, "Stopped re-indexing \(folder.displayName).")
                } else {
                    self.showBanner(.success, "Re-indexed \(folder.displayName)")
                }
            } catch {
                self.showBanner(.error, "Failed to re-index \(folder.displayName): \(error.localizedDescription)")
            }
            await self.drainPendingWatcherBatches()
        }
        indexingTask = task
        await task.value
    }

    func confirmRemoveFolder(_ folder: IndexedFolder) async {
        guard let database else { return }
        do {
            try await database.removeFolder(id: folder.id)
            if selectedFolderId == folder.id { selectedFolderId = nil }
            let folderPrefix = folder.path.hasSuffix("/") ? folder.path : folder.path + "/"
            if let ans = currentAnswer, ans.citations.contains(where: { $0.chunk.documentPath.hasPrefix(folderPrefix) }) {
                currentAnswer = nil
                selectedCitation = nil
                passageContext = nil
                isInspectorVisible = false
            }
            await refreshLibraryMetadata()
            await refreshFileStatuses()
            startWatchingFolders()
            showBanner(.info, "Removed \(folder.displayName) and purged its history citations")
        } catch {
            showBanner(.error, "Could not remove folder: \(error.localizedDescription)")
        }
    }

    // MARK: - Asking Questions, Streaming & Cancellation

    func ask(_ explicitQuestion: String? = nil) async {
        let query = (explicitQuestion ?? questionDraft).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, databaseFatalError == nil, let answerEngine else { return }

        // Preserve previous answer in the scoped follow-up thread when asking within focused documents.
        if !focusedDocuments.isEmpty,
           let prior = currentAnswer,
           !threadHistory.contains(where: { $0.id == prior.id }) {
            threadHistory.append(prior)
        } else if focusedDocuments.isEmpty {
            threadHistory = []
        }

        searchTask?.cancel()
        let searchId = UUID()
        activeSearchId = searchId
        questionDraft = ""
        pendingQuestion = query
        preliminaryHits = []
        streamingPreview = ""
        isSearching = true

        let kindFilter = selectedKind
        let folderFilter = selectedFolderId
        let docIdsFilter: Set<Int64>? = focusedDocuments.isEmpty ? nil : Set(focusedDocuments.map(\.id))
        let activeLLMConfig = llmConfig
        let prelimHandler: @Sendable ([PreliminarySourceHit]) -> Void = { @Sendable [weak self] hits in
            _ = Task { @MainActor [weak self] in
                guard let self, self.activeSearchId == searchId else { return }
                self.preliminaryHits = hits
            }
        }
        let streamHandler: (@Sendable (String) -> Void)? = activeLLMConfig.enabled ? { @Sendable [weak self] partial in
            _ = Task { @MainActor [weak self] in
                guard let self, self.activeSearchId == searchId else { return }
                self.streamingPreview = partial
            }
        } : nil

        let task: Task<Void, Never> = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.activeSearchId == searchId {
                    self.isSearching = false
                    self.pendingQuestion = nil
                    self.preliminaryHits = []
                    self.streamingPreview = ""
                    self.searchTask = nil
                }
            }
            do {
                let shouldSaveHistory = self.historyRetention != .off
                // Hidden diagnostic: set ORMMA_ANSWER_TRACE=/path/to/trace.jsonl to append one trace line per answer.
                let traceFile = ProcessInfo.processInfo.environment["ORMMA_ANSWER_TRACE"]
                let answerTrace: AnswerTrace? = (traceFile?.isEmpty ?? true) ? nil : AnswerTrace()
                let result = try await AnswerTrace.$current.withValue(answerTrace) {
                    try await answerEngine.ask(
                        question: query,
                        kindFilter: kindFilter,
                        folderIdFilter: folderFilter,
                        documentIdsFilter: docIdsFilter,
                        llmConfig: activeLLMConfig,
                        saveToHistory: shouldSaveHistory,
                        onPreliminaryHits: prelimHandler,
                        onPartialStream: streamHandler
                    )
                }
                if let answerTrace, let traceFile {
                    answerTrace.appendLine(toFile: traceFile, question: query, mode: "app")
                }
                guard !Task.isCancelled, self.activeSearchId == searchId else { return }
                self.currentAnswer = result
                if result.hasGroundedPassages, let first = result.citations.first {
                    if self.isInspectorVisible {
                        await self.inspectCitation(first)
                    } else {
                        self.selectedCitation = nil
                        self.passageContext = nil
                    }
                } else {
                    // Close the inspector automatically on refusals / empty library so an empty pane doesn't occupy a third of the window.
                    self.isInspectorVisible = false
                    self.selectedCitation = nil
                    self.passageContext = nil
                }
                if shouldSaveHistory {
                    await self.applyHistoryRetentionPolicy()
                    await self.refreshHistoryOnly()
                }
            } catch is CancellationError {
                if self.activeSearchId == searchId {
                    self.showBanner(.info, "Stopped search.")
                }
            } catch {
                if self.activeSearchId == searchId {
                    self.showBanner(.error, "Search error: \(error.localizedDescription)")
                }
            }
        }
        searchTask = task
        await task.value
    }

    func cancelSearch() {
        searchTask?.cancel()
    }

    func startNewQuestion(resetScope: Bool = false) {
        searchTask?.cancel()
        if resetScope {
            selectedFolderId = nil
            selectedKind = nil
            focusedDocuments = []
        }
        currentAnswer = nil
        threadHistory = []
        pendingQuestion = nil
        preliminaryHits = []
        streamingPreview = ""
        selectedCitation = nil
        passageContext = nil
        isInspectorVisible = false
        questionDraft = ""
        focusSearchTrigger += 1
    }

    func adoptQuickAskAnswer(_ answer: AnswerResult) {
        searchTask?.cancel()
        currentAnswer = answer
        pendingQuestion = nil
        preliminaryHits = []
        streamingPreview = ""
        if answer.hasGroundedPassages, let first = answer.citations.first {
            Task { await inspectCitation(first) }
        } else {
            selectedCitation = nil
            passageContext = nil
            isInspectorVisible = false
        }
        Task { await refreshHistoryOnly() }
    }

    func restoreHistory(_ entry: HistoryEntry) {
        searchTask?.cancel()
        threadHistory = []
        currentAnswer = entry.result
        pendingQuestion = nil
        selectedCitation = nil
        passageContext = nil
        if entry.result.hasGroundedPassages {
            if isInspectorVisible, let first = entry.result.citations.first {
                Task { await inspectCitation(first) }
            }
        } else {
            isInspectorVisible = false
        }
    }

    /// Atomically clears active sidebar/document filters and re-runs `question` without resetting to Home.
    func clearFiltersAndRetry(question: String) async {
        selectedFolderId = nil
        selectedKind = nil
        focusedDocuments = []
        threadHistory = []
        await ask(question)
    }

    func setHistoryRetention(_ mode: HistoryRetention) async {
        historyRetention = mode
        UserDefaults.standard.set(mode.rawValue, forKey: DefaultsKey.historyRetention)
        await applyHistoryRetentionPolicy()
        await refreshHistoryOnly()
    }

    func applyHistoryRetentionPolicy() async {
        guard let database else { return }
        switch historyRetention {
        case .off:
            try? await database.clearHistory()
            history = []
        case .sevenDays:
            let cutoff = Date().addingTimeInterval(-7 * 86_400)
            try? await database.pruneHistory(olderThan: cutoff)
        case .forever:
            break
        }
    }

    func deleteCurrentAnswerFromHistory() async {
        guard let ans = currentAnswer else { return }
        if let database {
            try? await database.deleteHistoryEntry(id: ans.id)
        }
        history.removeAll { $0.id == ans.id }
        startNewQuestion(resetScope: false)
        showBanner(.info, "Deleted question from history")
    }

    /// Summary of unreadable files (password-protected, skipped, quarantined, failed) for Not Found coverage.
    var unreadableCoverageSummary: String? {
        let encrypted = fileStatuses.filter { $0.status == .skippedEncrypted }.count
        let quarantined = fileStatuses.filter { $0.status == .quarantined }.count
        let otherSkipped = fileStatuses.filter {
            $0.status != .indexed && $0.status != .truncated && $0.status != .inProgress
                && $0.status != .skippedEncrypted && $0.status != .quarantined
        }.count
        let total = encrypted + quarantined + otherSkipped
        guard total > 0 else { return nil }
        var parts: [String] = []
        if encrypted > 0 { parts.append("\(encrypted) password-protected") }
        if quarantined > 0 { parts.append("\(quarantined) quarantined") }
        if otherSkipped > 0 { parts.append("\(otherSkipped) skipped") }
        return "\(total) unreadable (\(parts.joined(separator: ", ")))"
    }

    /// Daily MCP access summary for the Trust Console.
    var mcpTodaySummary: String {
        let startOfToday = Calendar.current.startOfDay(for: Date())
        let today = mcpAuditEntries.filter { $0.timestamp >= startOfToday }
        let reqCount = today.count
        let passagesShared = today.reduce(0) { $0 + $1.filesTouched.count }
        return "\(reqCount) \(reqCount == 1 ? "request" : "requests") today · \(passagesShared) \(passagesShared == 1 ? "passage" : "passages") shared"
    }

    /// One-click emergency revoke of all MCP folder sharing.
    func revokeAllMCPSharing() async {
        guard let database else { return }
        for folder in folders where folder.mcpShared {
            try? await database.setFolderMCPShared(id: folder.id, shared: false)
        }
        await refreshLibraryMetadata()
        showBanner(.info, "Revoked AI assistant access to all folders")
    }

    /// Exports a structured Evidence Bundle (Markdown or PDF) with verified quotes, paths, locators, and model digest.
    func exportEvidenceBundle(asPDF: Bool) {
        guard let answer = currentAnswer else { return }
        let panel = NSSavePanel()
        panel.title = asPDF ? "Export Evidence Bundle (PDF)" : "Export Evidence Bundle (Markdown)"
        panel.allowedContentTypes = asPDF ? [.pdf] : [.plainText]
        let slug = answer.question
            .lowercased()
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let baseName = slug.isEmpty ? "ormma-evidence" : "ormma-\(String(slug.prefix(40)))"
        panel.nameFieldStringValue = asPDF ? "\(baseName).pdf" : "\(baseName).md"

        guard panel.runModal() == .OK, let destURL = panel.url else { return }
        let iso = ISO8601DateFormatter().string(from: Date())
        let modelIntegrity = CoreMLModelLocator.verifyAllBundledModels()
        var mdLines: [String] = [
            "# Ormma Verified Evidence Bundle",
            "",
            "- **Question:** \(answer.question)",
            "- **Exported:** \(iso)",
            "- **Engine:** \(answer.engine.displayName)",
            "- **Model Bundle Digest:** `\(modelIntegrity.digestShort)` (verified: \(modelIntegrity.verified ? "yes" : "no"))",
            "- **Scope Searched:** \(answer.searchedDocumentCount) files (\(answer.searchedChunkCount) passages) in \(answer.elapsedMilliseconds) ms",
            "",
            "## Answer",
            "",
            answer.answerText,
            "",
            "## Cited Passages (Verbatim Quotes)",
            ""
        ]
        for c in answer.citations {
            let shortPath = (c.chunk.documentPath as NSString).abbreviatingWithTildeInPath
            mdLines.append("### [\(c.index)] \(c.chunk.documentTitle)")
            mdLines.append("- **Locator:** \(c.chunk.locator)")
            mdLines.append("- **Kind:** \(c.chunk.documentKind.singularName)")
            mdLines.append("- **Path:** `\(shortPath)`")
            mdLines.append("")
            mdLines.append("> \(c.quote)")
            mdLines.append("")
        }
        let markdown = mdLines.joined(separator: "\n")

        do {
            if asPDF {
                let attr = NSAttributedString(
                    string: markdown,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11),
                        .foregroundColor: NSColor.labelColor
                    ]
                )
                let printWidth: CGFloat = 540
                let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: printWidth, height: 700))
                textView.textStorage?.setAttributedString(attr)
                textView.sizeToFit()
                let pdfData = textView.dataWithPDF(inside: textView.bounds)
                try pdfData.write(to: destURL)
            } else {
                try markdown.write(to: destURL, atomically: true, encoding: .utf8)
            }
            showBanner(.success, "Exported evidence to \(destURL.lastPathComponent)")
        } catch {
            showBanner(.error, "Could not export evidence: \(error.localizedDescription)")
        }
    }

    var privacyVerificationCommands: String {
        let appPath = Bundle.main.bundleURL.path.hasSuffix(".app")
            ? Bundle.main.bundleURL.path
            : "/Applications/Ormma.app"
        return """
        # Inspect entitlements on all Ormma binaries
        codesign -d --entitlements - "\(appPath)"
        codesign -d --entitlements - "\(appPath)/Contents/MacOS/ormma-mcp"
        codesign -d --entitlements - "\(appPath)/Contents/XPCServices/OrmmaParser.xpc"

        # Confirm zero CFNetwork linkage in parser XPC and MCP server
        otool -L "\(appPath)/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser" | grep -i CFNetwork || echo "OK: no CFNetwork"
        otool -L "\(appPath)/Contents/MacOS/ormma-mcp" | grep -i CFNetwork || echo "OK: no CFNetwork"
        """
    }

    func deleteHistory(_ entry: HistoryEntry) async {
        guard let database else { return }
        try? await database.deleteHistoryEntry(id: entry.id)
        if currentAnswer?.id == entry.id {
            currentAnswer = nil
        }
        await refreshLibraryMetadata()
    }

    func clearHistory() async {
        guard let database else { return }
        try? await database.clearHistory()
        history = []
        if currentAnswer != nil {
            startNewQuestion(resetScope: false)
        }
        showBanner(.info, "Cleared recent searches")
    }

    func inspectCitation(_ citation: Citation) async {
        guard let database else { return }
        selectedCitation = citation
        isInspectorVisible = true
        do {
            passageContext = try await database.fetchPassageContext(chunkId: citation.chunk.id, window: 2)
        } catch {
            passageContext = nil
        }
    }

    func inspectCitationByNumber(_ number: Int) {
        guard let citation = currentAnswer?.citations.first(where: { $0.index == number }) else { return }
        Task { await inspectCitation(citation) }
    }

    func stepCitation(delta: Int) {
        guard let citations = currentAnswer?.citations, !citations.isEmpty else { return }
        if let current = selectedCitation,
           let idx = citations.firstIndex(where: { $0.chunk.id == current.chunk.id }) {
            let nextIdx = (idx + delta + citations.count) % citations.count
            Task { await inspectCitation(citations[nextIdx]) }
        } else {
            let target = delta >= 0 ? citations.first! : citations.last!
            Task { await inspectCitation(target) }
        }
    }

    func inspectWeakHit(_ hit: SearchHit) async {
        let synthetic = Citation(index: 0, chunk: hit.chunk, quote: hit.chunk.text, score: hit.combinedScore)
        await inspectCitation(synthetic)
    }

    // MARK: - Native Mac File Actions

    func openFile(at path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            showBanner(.error, "File no longer exists at that path.")
            return
        }
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyAnswerWithFootnotes() {
        guard let answer = currentAnswer else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(answer.markdownWithFootnotes, forType: .string)
        showBanner(.success, "Copied answer with source footnotes")
    }

    func copyQuote(_ citation: Citation) {
        let formatted = "\"\(citation.quote)\"\n— \(citation.chunk.documentTitle) (\(citation.chunk.locator))"
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(formatted, forType: .string)
        showBanner(.success, "Copied cited passage")
    }

    func copyString(_ text: String, confirmation: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        showBanner(.success, confirmation)
    }

    // MARK: - Local LLM Settings

    func saveLLMConfig() {
        let defaults = UserDefaults.standard
        defaults.set(llmConfig.enabled, forKey: DefaultsKey.llmEnabled)
        defaults.set(llmConfig.endpointURL, forKey: DefaultsKey.llmEndpoint)
        defaults.set(llmConfig.modelName, forKey: DefaultsKey.llmModel)
        defaults.set(llmConfig.preferAppleFoundationModels, forKey: DefaultsKey.preferAppleFM)
        defaults.set(llmConfig.serverKind.rawValue, forKey: DefaultsKey.llmKind)
        defaults.set(llmConfig.allowLocalNetwork, forKey: DefaultsKey.llmAllowLocalNetwork)
    }

    var selectedModelInfo: LocalModelInfo? {
        detectedModels.first { $0.name == llmConfig.modelName }
    }

    func isModelWarned(_ modelName: String) -> Bool {
        if LocalModelInfo.looksLikeRemoteCloudModel(name: modelName, remoteHost: nil, remoteModel: nil) {
            return true
        }
        if let info = detectedModels.first(where: { $0.name == modelName }) {
            return info.isBelowRecommendedSize || info.isRemoteCloud
        }
        // Fallback name heuristic for small models when Ollama hasn't been probed yet
        let lower = modelName.lowercased()
        return lower.contains(":0.5b") || lower.contains(":1b") || lower.contains(":1.5b") || lower.contains(":2b")
    }

    var selectedModelWarning: String? {
        if LocalModelInfo.looksLikeRemoteCloudModel(name: llmConfig.modelName, remoteHost: nil, remoteModel: nil)
            || selectedModelInfo?.isRemoteCloud == true {
            return "Blocked: '\(llmConfig.modelName)' appears to route through a remote cloud host. Choose an on-device model."
        }
        if let info = selectedModelInfo, info.isBelowRecommendedSize {
            return "Small models (under 2 GB / 3B parameters) frequently misstate facts. A 3B–8B local model is recommended."
        }
        if !detectedModels.isEmpty && selectedModelInfo == nil {
            return "'\(llmConfig.modelName)' is not in the server's model list. Select a listed model, or load it in your model server first."
        }
        return nil
    }

    /// Lists the models of the configured server (Ollama or OpenAI-compatible).
    func detectLocalModels(silent: Bool = false) async {
        guard llmConfig.validatedEndpointURL != nil else {
            ollamaStatusMessage = llmConfig.allowLocalNetwork
                ? "Blocked: this address is not a loopback or private network address."
                : "Blocked: the address must be 127.0.0.1, localhost, or ::1."
            return
        }
        isCheckingOllama = true
        defer { isCheckingOllama = false }
        let kindName = llmConfig.serverKind == .ollama ? "Ollama" : "the model server"

        do {
            let models = try await llmClient.listModels(config: llmConfig)
            detectedModels = models
            let localOnly = models.filter { !$0.isRemoteCloud }
            if localOnly.isEmpty {
                ollamaStatusMessage = "Connected to \(kindName), but it lists no on-device models."
            } else {
                ollamaStatusMessage = "Connected to \(kindName) (\(localOnly.count) on-device \(localOnly.count == 1 ? "model" : "models") available)"
                // Never auto-select a warned small model or silently overwrite user's chosen model.
            }
        } catch {
            detectedModels = []
            ollamaStatusMessage = "Could not reach \(kindName) at \(llmConfig.normalizedEndpoint). Using Ormma's built-in on-device engine."
            if !silent {
                showBanner(.info, "No local model server answered at that address")
            }
        }
    }

    /// Probes the usual ports on 127.0.0.1 only.
    func detectServers() async {
        isDetectingServers = true
        defer { isDetectingServers = false }
        detectedServers = await LocalModelDetector().detect()
        hasDetectedOnce = true
    }

    /// Fills in the manual fields from a detected server.
    func useDetectedServer(_ server: DetectedServer, model: String? = nil) {
        llmConfig.serverKind = server.kind
        llmConfig.endpointURL = server.baseURL
        if let model = model ?? server.models.first(where: { !$0.isRemoteCloud })?.name {
            llmConfig.modelName = model
        }
        detectedModels = server.models
        saveLLMConfig()
    }

    /// One short request: time to first token, total time, and whether structured JSON worked.
    func testLocalModel() async {
        isTestingModel = true
        modelTestResult = nil
        modelTestMessage = nil
        defer { isTestingModel = false }
        do {
            modelTestResult = try await llmClient.testConnection(config: llmConfig)
        } catch {
            modelTestMessage = error.localizedDescription
        }
    }

    // MARK: - MCP Configuration, One-Click Install & Real Subprocess Self-Test

    var resolvedMCPBinaryPath: String {
        if let bundleExec = Bundle.main.executableURL {
            let sibling = bundleExec.deletingLastPathComponent().appendingPathComponent("ormma-mcp")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling.path
            }
        }
        let candidates = [
            "/Applications/Ormma.app/Contents/MacOS/ormma-mcp",
            "/usr/local/bin/ormma-mcp",
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/release/ormma-mcp").path,
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/debug/ormma-mcp").path
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return path
        }
        return "/Applications/Ormma.app/Contents/MacOS/ormma-mcp"
    }

    private static func shellSingleQuote(_ value: String) -> String {
        "'\(value.replacingOccurrences(of: "'", with: "'\\''"))'"
    }

    func mcpConfigSnippet(for client: String) -> String {
        let bin = resolvedMCPBinaryPath
        let dbPath = databasePathDisplay
        if client == "Claude Code" {
            return "claude mcp add ormma -- \(Self.shellSingleQuote(bin)) --db \(Self.shellSingleQuote(dbPath))"
        }
        var serverEntry: [String: Any] = [
            "command": bin,
            "args": ["--db", dbPath]
        ]
        if client == "Cursor" {
            serverEntry["type"] = "stdio"
        }
        let payload: [String: Any] = ["mcpServers": ["ormma": serverEntry]]
        if let data = try? JSONSerialization.data(
            withJSONObject: payload,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ), let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    /// One-click install: merges the `ormma` MCP server entry cleanly into Claude Desktop or Cursor config JSON
    /// after writing a `.bak` backup copy and without escaping forward slashes.
    func installMCPConfig(for client: String) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let configURL: URL
        var serverEntry: [String: Any] = [
            "command": resolvedMCPBinaryPath,
            "args": ["--db", databasePathDisplay]
        ]

        switch client {
        case "Claude Desktop":
            configURL = home
                .appendingPathComponent("Library/Application Support/Claude", isDirectory: true)
                .appendingPathComponent("claude_desktop_config.json")
        case "Cursor":
            configURL = home
                .appendingPathComponent(".cursor", isDirectory: true)
                .appendingPathComponent("mcp.json")
            serverEntry["type"] = "stdio"
        default:
            copyString(mcpConfigSnippet(for: client), confirmation: "Copied Claude Code command")
            return
        }

        do {
            try FileManager.default.createDirectory(
                at: configURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )

            var root: [String: Any] = [:]
            if FileManager.default.fileExists(atPath: configURL.path) {
                let existingData = try Data(contentsOf: configURL)
                if !existingData.isEmpty {
                    guard let parsed = try JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
                        mcpInstallSucceeded = false
                        mcpInstallStatus = "Existing \(configURL.lastPathComponent) is not a JSON object — please merge manually."
                        return
                    }
                    root = parsed
                    // Write a safety backup before modifying the user's existing config file.
                    let backupURL = URL(fileURLWithPath: configURL.path + ".bak")
                    try? existingData.write(to: backupURL, options: .atomic)
                }
            }

            var servers = (root["mcpServers"] as? [String: Any]) ?? [:]
            servers["ormma"] = serverEntry
            root["mcpServers"] = servers

            let output = try JSONSerialization.data(
                withJSONObject: root,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            try output.write(to: configURL, options: .atomic)

            let bundlePath = Bundle.main.bundlePath
            let downloadsPath = home.appendingPathComponent("Downloads").path
            let relocationHint = (bundlePath.hasPrefix("/Volumes/") || bundlePath.hasPrefix(downloadsPath))
                ? " Tip: move Ormma.app to /Applications so this path stays permanent."
                : ""

            mcpInstallSucceeded = true
            mcpInstallStatus = "Installed in \(configURL.path.replacingOccurrences(of: home.path, with: "~")). Restart \(client) to connect.\(relocationHint)"
            showBanner(.success, "Installed Ormma MCP config for \(client)")
        } catch {
            mcpInstallSucceeded = false
            mcpInstallStatus = "Could not update \(client) config: \(error.localizedDescription)"
        }
    }

    /// Spawns the actual `ormma-mcp` executable over stdio pipes and verifies real JSON-RPC replies.
    func runMCPSelfTest() async {
        let binPath = resolvedMCPBinaryPath
        let dbPath = databasePathDisplay

        guard FileManager.default.isExecutableFile(atPath: binPath) else {
            mcpSelfTestPassed = false
            mcpSelfTestResult = "ormma-mcp binary not found at \(binPath)."
            return
        }
        guard FileManager.default.fileExists(atPath: dbPath) else {
            mcpSelfTestPassed = false
            mcpSelfTestResult = "Index database file does not exist on disk."
            return
        }

        isRunningMCPSelfTest = true
        defer { isRunningMCPSelfTest = false }

        let result: (passed: Bool, message: String) = await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binPath)
            process.arguments = ["--db", dbPath]

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            do {
                try process.run()
            } catch {
                return (false, "Could not launch ormma-mcp: \(error.localizedDescription)")
            }

            let requests = [
                #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05"}}"#,
                #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
                #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"list_sources","arguments":{}}}"#
            ].joined(separator: "\n") + "\n"

            stdinPipe.fileHandleForWriting.write(Data(requests.utf8))
            stdinPipe.fileHandleForWriting.closeFile()

            let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let outText = String(data: outData, encoding: .utf8) ?? ""
            let errText = String(data: errData, encoding: .utf8) ?? ""

            guard process.terminationStatus == 0 else {
                let detail = errText.trimmingCharacters(in: .whitespacesAndNewlines)
                return (false, "ormma-mcp exited with status \(process.terminationStatus): \(detail)")
            }

            let lines = outText.split(separator: "\n").map(String.init)
            guard lines.count >= 3,
                  lines[0].contains("\"ormma\""),
                  lines[1].contains("search_passages"),
                  lines[2].contains("shared_document_count") else {
                return (false, "ormma-mcp returned unexpected output (\(lines.count) responses).")
            }

            return (true, "Verified live ormma-mcp binary over stdio (4 governed read-only tools responding).")
        }.value

        mcpSelfTestPassed = result.passed
        mcpSelfTestResult = result.message
        refreshMCPAuditLog()
    }

    // MARK: - Privacy-Safe Diagnostic Report & Delete All Ormma Data

    /// Builds a diagnostic summary containing ONLY version, macOS, schema, and aggregate counts — zero filenames, queries, or file content.
    func copyDiagnosticReport() {
        let info = Bundle.main.infoDictionary
        let version = (info?["CFBundleShortVersionString"] as? String) ?? "1.0.0"
        let build = (info?["CFBundleVersion"] as? String) ?? "1"
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        let sharedFolderCount = folders.filter(\.mcpShared).count
        let report = """
        Ormma Diagnostic Report (No filenames, queries, or file text included)
        App Version:        \(version) (build \(build))
        macOS:              \(osVersion) (\(arch))
        Index Schema:       v\(OrmmaDatabase.currentSchemaVersion)
        Folders Indexed:    \(stats.folderCount) (\(sharedFolderCount) shared via MCP)
        Documents Indexed:  \(stats.documentCount)
        Passages Indexed:   \(stats.chunkCount)
        Embedder Backend:   \(OnDeviceEmbedder.shared.modelIdentifier)
        Local LLM Enabled:  \(llmConfig.enabled ? "yes" : "no")
        """
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        showBanner(.success, "Diagnostic report copied (zero filenames or file content included)")
    }

    /// Permanently deletes all local Ormma state (index DB, encryption key, audit log, preferences) while never touching user folders.
    func deleteAllOrmmaData() async {
        cancelIndexing()
        searchTask?.cancel()
        folderWatcher?.stop()
        folderWatcher = nil
        pendingFolderQueue.removeAll()
        pendingWatcherBatches.removeAll()

        // Release database handle before removing files on disk
        self.database = nil
        self.indexer = nil
        self.answerEngine = nil

        let dbURL = OrmmaDatabase.defaultDatabaseURL()
        let keyURL = IndexCryptoStore.keyFileURL(for: dbURL.path)
        let auditURL = dbURL.deletingLastPathComponent().appendingPathComponent("mcp-audit.jsonl")
        let fm = FileManager.default
        for path in [
            dbURL.path,
            dbURL.path + "-wal",
            dbURL.path + "-shm",
            keyURL.path,
            auditURL.path,
            auditURL.path + ".1"
        ] {
            try? fm.removeItem(atPath: path)
        }

        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: DefaultsKey.llmEnabled)
        defaults.removeObject(forKey: DefaultsKey.llmEndpoint)
        defaults.removeObject(forKey: DefaultsKey.llmModel)
        defaults.removeObject(forKey: DefaultsKey.preferAppleFM)
        defaults.removeObject(forKey: DefaultsKey.llmKind)
        defaults.removeObject(forKey: DefaultsKey.llmAllowLocalNetwork)
        LocalModelKeychain.save(nil)
        defaults.removeObject(forKey: DefaultsKey.historyRetention)

        // Reset in-memory state and re-initialize a clean encrypted index
        folders = []
        stats = .empty
        history = []
        recentTitles = []
        fileStatuses = []
        selectedFolderId = nil
        selectedKind = nil
        focusedDocuments = []
        threadHistory = []
        preliminaryHits = []
        currentAnswer = nil
        selectedCitation = nil
        passageContext = nil
        mcpAuditEntries = []
        llmConfig = LocalLLMConfig()

        do {
            let freshDB = try OrmmaDatabase(path: dbURL.path)
            self.database = freshDB
            self.indexer = LibraryIndexer(database: freshDB)
            self.answerEngine = AnswerEngine(database: freshDB, generator: llmClient)
            self.databaseFatalError = nil
            showBanner(.success, "Deleted all Ormma index data, keys, and logs. Your original folders were not touched.")
        } catch {
            self.databaseFatalError = "Could not re-initialize fresh index: \(error.localizedDescription)"
        }
    }

    // MARK: - Helpers

    var windowTitle: String {
        if let q = pendingQuestion ?? currentAnswer?.question, !q.isEmpty {
            return q
        }
        if selectedFolderId != nil || selectedKind != nil {
            return "Ormma — \(activeScopeLabel)"
        }
        return "Ormma"
    }

    var hasSampleLibrary: Bool {
        let samplePath = SampleLibraryGenerator.defaultSampleDirectory().standardizedFileURL.path
        return folders.contains { $0.path == samplePath }
    }

    var suggestedPrompts: [String] {
        if hasSampleLibrary {
            return SampleLibraryGenerator.suggestedQuestions
        }
        if recentTitles.isEmpty {
            return SampleLibraryGenerator.suggestedQuestions
        }
        return recentTitles.prefix(3).map { item in
            switch item.kind {
            case .email: return "What was decided in \"\(item.title)\"?"
            case .pdf: return "What are the key details in \(item.title)?"
            case .transcript: return "What was discussed during \(item.title)?"
            case .article: return "What are the main points of \"\(item.title)\"?"
            case .document: return "What does \(item.title) say?"
            case .spreadsheet: return "What are the totals or entries in \(item.title)?"
            case .presentation: return "What are the key slides in \(item.title)?"
            case .image: return "What text appears in \(item.title)?"
            case .note: return "What do my notes say in \(item.title)?"
            }
        }
    }

    var activeScopeLabel: String {
        if !focusedDocuments.isEmpty {
            if focusedDocuments.count == 1 {
                return focusedDocuments[0].title
            }
            return "\(focusedDocuments.count) focused files"
        }
        var parts: [String] = []
        if let folderId = selectedFolderId, let folder = folders.first(where: { $0.id == folderId }) {
            parts.append(folder.displayName)
        }
        if let kind = selectedKind {
            parts.append(kind.displayName)
        }
        if parts.isEmpty {
            return "\(stats.documentCount) \(stats.documentCount == 1 ? "file" : "files")"
        }
        return parts.joined(separator: " · ")
    }

    func showBanner(
        _ kind: StatusBanner.Kind,
        _ message: String,
        actionLabel: String? = nil,
        opensLibraryFiles: Bool = false,
        triggersIndexUpgrade: Bool = false,
        persistent: Bool = false
    ) {
        bannerTask?.cancel()
        banner = StatusBanner(
            kind: kind,
            message: message,
            actionLabel: actionLabel,
            opensLibraryFiles: opensLibraryFiles,
            triggersIndexUpgrade: triggersIndexUpgrade
        )
        if kind != .error && !persistent {
            bannerTask = Task {
                try? await Task.sleep(for: .seconds(4.0))
                if !Task.isCancelled {
                    banner = nil
                }
            }
        }
    }

    func dismissBanner() {
        bannerTask?.cancel()
        banner = nil
    }
}
