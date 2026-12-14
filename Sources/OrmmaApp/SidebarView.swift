import OrmmaCore
import SwiftUI

enum SidebarSelection: Hashable {
    case home
    case allFiles
    case folder(Int64)
    case kind(SourceKind)
    case history(String)
}

struct SidebarView: View {
    @Bindable var state: OrmmaAppState
    @State private var selection: SidebarSelection? = .home
    @State private var showAllHistory = false
    @State private var lastSyncedSelection: SidebarSelection?

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    var body: some View {
        List(selection: $selection) {
            Label("Home", systemImage: "house")
                .tag(SidebarSelection.home)
                .simultaneousGesture(TapGesture().onEnded {
                    if state.currentAnswer != nil || state.isSearching || state.selectedFolderId != nil || state.selectedKind != nil {
                        state.startNewQuestion(resetScope: true)
                    }
                })

            Section("Library") {
                Label {
                    HStack {
                        Text("All Files")
                        Spacer()
                        Text("\(state.stats.documentCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(OrmmaTheme.inkTertiary)
                    }
                } icon: {
                    Image(systemName: "tray.full")
                }
                .tag(SidebarSelection.allFiles)

                ForEach(state.folders) { folder in
                    Label {
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(folder.displayName)
                                    .lineLimit(1)
                                if let last = folder.lastIndexedAt {
                                    Text("Updated \(Self.relativeFormatter.localizedString(for: last, relativeTo: Date()))")
                                        .font(.caption2)
                                        .foregroundStyle(OrmmaTheme.inkTertiary)
                                }
                            }
                            Spacer()
                            Text("\(folder.documentCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                        }
                    } icon: {
                        Image(systemName: "folder")
                    }
                    .tag(SidebarSelection.folder(folder.id))
                    .contextMenu {
                        Button("Re-index Folder") {
                            Task { await state.reindexFolder(folder) }
                        }
                        Button(folder.mcpShared ? "Stop Sharing with AI Assistants" : "Share with AI Assistants…") {
                            Task { await state.requestToggleFolderMCPSharing(folder, enabled: !folder.mcpShared) }
                        }
                        Button("View Indexed & Skipped Files…") {
                            state.showLibraryFilesSheet = true
                        }
                        Button("Reveal in Finder") {
                            state.revealInFinder(path: folder.path)
                        }
                        Divider()
                        Button("Remove from Ormma…", role: .destructive) {
                            state.folderPendingRemoval = folder
                        }
                    }
                }

                if state.folders.isEmpty {
                    Button {
                        state.addFolderViaPanel()
                    } label: {
                        Label("Add a folder…", systemImage: "folder.badge.plus")
                            .foregroundStyle(OrmmaTheme.accent)
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        state.showLibraryFilesSheet = true
                    } label: {
                        HStack {
                            Label("Files & Index Status…", systemImage: "list.bullet.rectangle")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                            Spacer()
                            if state.skippedOrFailedCount > 0 {
                                Text("\(state.skippedOrFailedCount) skipped")
                                    .font(.caption2)
                                    .foregroundStyle(OrmmaTheme.accent)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                }
            }

            if state.stats.documentCount > 0 {
                Section("File Types") {
                    ForEach(SourceKind.allCases) { kind in
                        let count = state.stats.countsByKind[kind] ?? 0
                        if count > 0 {
                            Label {
                                HStack {
                                    Text(kind.displayName)
                                    Spacer()
                                    Text("\(count)")
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(OrmmaTheme.inkTertiary)
                                }
                            } icon: {
                                Image(systemName: kind.symbolName)
                            }
                            .tag(SidebarSelection.kind(kind))
                        }
                    }
                }
            }

            if state.historyRetention != .off && !state.history.isEmpty {
                Section {
                    let visible = showAllHistory ? state.history : Array(state.history.prefix(12))
                    ForEach(visible) { entry in
                        HStack(spacing: 7) {
                            Circle()
                                .fill(entry.status == .answered ? OrmmaTheme.trustGreen : (entry.status == .relevantPassages ? OrmmaTheme.accent : OrmmaTheme.inkTertiary))
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                            Text(entry.question)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .tag(SidebarSelection.history(entry.id))
                        .accessibilityLabel("\(entry.question), \(entry.status == .answered ? "answered" : (entry.status == .relevantPassages ? "relevant passages" : "no match found"))")
                        .contextMenu {
                            Button("Ask Again") {
                                Task { await state.ask(entry.question) }
                            }
                            Divider()
                            Button("Remove from Recent", role: .destructive) {
                                Task { await state.deleteHistory(entry) }
                            }
                            Button("Clear All Recent…", role: .destructive) {
                                state.showClearHistoryConfirmation = true
                            }
                        }
                    }

                    if state.history.count > 12 {
                        Button(showAllHistory ? "Show Fewer" : "Show All (\(state.history.count))") {
                            showAllHistory.toggle()
                        }
                        .buttonStyle(.plain)
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.accent)
                    }
                } header: {
                    HStack {
                        Text("Recent")
                        Spacer()
                        Button("Clear") {
                            state.showClearHistoryConfirmation = true
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                        .help("Clear recent searches…")
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onChange(of: selection) { _, newSelection in
            guard let newSelection else { return }
            // SwiftUI fires onChange asynchronously on the next tick after programmatic `selection = target`;
            // compare against `lastSyncedSelection` instead of a synchronous Bool so answer views never disappear (§6.1).
            if let synced = lastSyncedSelection, synced == newSelection {
                lastSyncedSelection = nil
                return
            }
            lastSyncedSelection = nil
            switch newSelection {
            case .home:
                state.startNewQuestion(resetScope: true)
            case .allFiles:
                state.selectedFolderId = nil
                state.selectedKind = nil
                if state.currentAnswer != nil || state.isSearching {
                    state.startNewQuestion(resetScope: false)
                }
            case .folder(let id):
                state.selectedFolderId = id
                state.selectedKind = nil
                if state.currentAnswer != nil || state.isSearching {
                    state.startNewQuestion(resetScope: false)
                }
            case .kind(let kind):
                state.selectedFolderId = nil
                state.selectedKind = kind
                if state.currentAnswer != nil || state.isSearching {
                    state.startNewQuestion(resetScope: false)
                }
            case .history(let id):
                if state.currentAnswer?.id != id,
                   let entry = state.history.first(where: { $0.id == id }) {
                    state.restoreHistory(entry)
                }
            }
        }
        .onChange(of: state.currentAnswer?.id) { _, _ in
            syncSelectionFromState()
        }
        .onChange(of: state.history.first?.id) { _, _ in
            syncSelectionFromState()
        }
        .onChange(of: state.selectedFolderId) { _, _ in
            syncSelectionFromState()
        }
        .onChange(of: state.selectedKind) { _, _ in
            syncSelectionFromState()
        }
    }

    private func syncSelectionFromState() {
        let target: SidebarSelection
        if let ans = state.currentAnswer,
           state.historyRetention != .off,
           state.history.contains(where: { $0.id == ans.id }) {
            target = .history(ans.id)
        } else if let folderId = state.selectedFolderId {
            target = .folder(folderId)
        } else if let kind = state.selectedKind {
            target = .kind(kind)
        } else if state.currentAnswer != nil || state.isSearching {
            // Keep current non-home selection or avoid resetting an active unsaved answer to .home
            target = .allFiles
        } else {
            target = .home
        }
        guard selection != target else { return }
        lastSyncedSelection = target
        selection = target
    }
}
