import AppKit
import OrmmaCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var state: OrmmaAppState
    @State private var isWindowDropTargeted = false

    var body: some View {
        Group {
            if let fatal = state.databaseFatalError {
                fatalDatabaseErrorView(fatal)
            } else {
                mainWorkspace
            }
        }
        .background(MainWindowMenuRegistrar(title: state.windowTitle))
        .navigationTitle(state.windowTitle)
        .task {
            await state.bootstrap()
        }
    }

    private func fatalDatabaseErrorView(_ message: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 40))
                .foregroundStyle(OrmmaTheme.errorInk)
            Text("Unable to Open Local Index")
                .font(.title2.weight(.semibold))
                .foregroundStyle(OrmmaTheme.inkPrimary)
            Text(message)
                .font(.callout)
                .foregroundStyle(OrmmaTheme.inkSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 460)
            HStack(spacing: 12) {
                Button("Reveal Support Folder") {
                    let dir = OrmmaDatabase.defaultDatabaseURL().deletingLastPathComponent().path
                    state.revealInFinder(path: dir)
                }
                .buttonStyle(.bordered)
                Button("Quit Ormma", role: .destructive) {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(OrmmaTheme.canvasBackground)
    }

    private var mainWorkspace: some View {
        NavigationSplitView(columnVisibility: $state.columnVisibility) {
            SidebarView(state: state)
                .navigationSplitViewColumnWidth(min: 210, ideal: 245, max: 300)
        } detail: {
            VStack(spacing: 0) {
                if state.isIndexing {
                    indexingStatusBar
                    Divider().opacity(0.5)
                }

                AnswerCanvasView(state: state)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .inspector(isPresented: $state.isInspectorVisible) {
            SourceInspectorView(state: state)
                .inspectorColumnWidth(min: 310, ideal: 380, max: 520)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if !state.isSidebarVisible && (state.currentAnswer != nil || state.isSearching) {
                    Button {
                        state.startNewQuestion(resetScope: false)
                    } label: {
                        Label("Home", systemImage: "house")
                    }
                    .help("Return to Home (⌘N)")
                }

                Button {
                    state.addFolderViaPanel()
                } label: {
                    Label("Add Folder", systemImage: "folder.badge.plus")
                }
                .help("Add a folder to Ormma (⌘⇧O)")

                Button {
                    Task { await state.reindexAll() }
                } label: {
                    Label("Re-index", systemImage: "arrow.clockwise")
                }
                .disabled(state.isIndexing || state.folders.isEmpty)
                .help("Re-index all folders (⌘R)")

                Button {
                    state.toggleInspector()
                } label: {
                    Label(state.isInspectorVisible ? "Hide Inspector" : "Show Inspector", systemImage: "sidebar.right")
                }
                .help("Show or Hide Source Inspector (⌘I)")
            }
        }
        .overlay(alignment: .bottom) {
            if let banner = state.banner {
                bannerView(banner)
                    .padding(.bottom, 18)
                    .padding(.horizontal, 24)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            if isWindowDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .stroke(OrmmaTheme.accent, lineWidth: 2.5)
                    .background(OrmmaTheme.accentSoft.opacity(0.4))
                    .padding(6)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isWindowDropTargeted) { providers in
            handleFileDrop(providers)
        }
        .sheet(isPresented: $state.showLibraryFilesSheet) {
            LibraryFilesView(state: state)
        }
        .confirmationDialog(
            "Remove folder from Ormma?",
            isPresented: Binding(
                get: { state.folderPendingRemoval != nil },
                set: { if !$0 { state.folderPendingRemoval = nil } }
            ),
            presenting: state.folderPendingRemoval
        ) { folder in
            Button("Remove \"\(folder.displayName)\"", role: .destructive) {
                state.folderPendingRemoval = nil
                Task { await state.confirmRemoveFolder(folder) }
            }
            Button("Cancel", role: .cancel) {
                state.folderPendingRemoval = nil
            }
        } message: { folder in
            Text("This removes \(folder.displayName) from Ormma's local index and clears any saved history citations from its files. Your files on disk are never modified.")
        }
        .confirmationDialog(
            "Clear local question history?",
            isPresented: $state.showClearHistoryConfirmation
        ) {
            Button("Clear History", role: .destructive) {
                Task { await state.clearHistory() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes all saved questions and cached answers from Ormma's local history.")
        }
        .confirmationDialog(
            "Share emails or saved web pages with AI assistants?",
            isPresented: Binding(
                get: { state.folderPendingSensitiveShare != nil },
                set: { if !$0 { state.folderPendingSensitiveShare = nil } }
            ),
            presenting: state.folderPendingSensitiveShare
        ) { folder in
            Button("Share \"\(folder.displayName)\"") {
                state.folderPendingSensitiveShare = nil
                Task { await state.setFolderMCPSharing(folder, enabled: true) }
            }
            Button("Cancel", role: .cancel) {
                state.folderPendingSensitiveShare = nil
            }
        } message: { folder in
            Text("\(folder.displayName) contains emails or saved web pages. Passages requested by cloud assistants (such as Claude Desktop or Cursor) are sent to their provider, and external content can contain prompt-injection attempts.")
        }
    }

    private var indexingStatusBar: some View {
        HStack(spacing: 12) {
            ProgressView(value: state.indexProgress.fractionCompleted)
                .progressViewStyle(.linear)
                .tint(OrmmaTheme.accent)
                .frame(width: 120)

            Text(state.indexProgress.currentFileName ?? "Indexing locally…")
                .font(.caption)
                .foregroundStyle(OrmmaTheme.inkSecondary)
                .lineLimit(1)
                .truncationMode(.middle)

            Text("\(state.indexProgress.processedFiles)/\(max(1, state.indexProgress.totalFiles))")
                .font(OrmmaTheme.metaLabelFont)
                .foregroundStyle(OrmmaTheme.inkTertiary)

            Spacer()

            Button("Stop") {
                state.cancelIndexing()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("Stop indexing")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(OrmmaTheme.subtleSurface)
    }

    private func bannerView(_ banner: StatusBanner) -> some View {
        let iconName: String
        let iconColor: Color
        let bgColor: Color
        let borderColor: Color

        switch banner.kind {
        case .success:
            iconName = "checkmark.circle.fill"
            iconColor = OrmmaTheme.trustGreen
            bgColor = OrmmaTheme.cardBackground
            borderColor = OrmmaTheme.hairline
        case .info:
            iconName = "info.circle.fill"
            iconColor = OrmmaTheme.accent
            bgColor = OrmmaTheme.cardBackground
            borderColor = OrmmaTheme.hairline
        case .error:
            iconName = "exclamationmark.triangle.fill"
            iconColor = OrmmaTheme.errorInk
            bgColor = OrmmaTheme.cardBackground
            borderColor = OrmmaTheme.errorInk.opacity(0.45)
        }

        return HStack(spacing: 10) {
            Image(systemName: iconName)
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(banner.message)
                .font(.callout)
                .foregroundStyle(OrmmaTheme.inkPrimary)
                .lineLimit(2)

            if let actionLabel = banner.actionLabel, banner.opensLibraryFiles {
                Button(actionLabel) {
                    state.dismissBanner()
                    state.showLibraryFilesSheet = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if let actionLabel = banner.actionLabel, banner.opensLicenseSettings {
                Button(actionLabel) {
                    state.dismissBanner()
                    state.openSettings(tab: .license)
                }
                .buttonStyle(.borderedProminent)
                .tint(OrmmaTheme.accent)
                .controlSize(.small)
            } else if let actionLabel = banner.actionLabel, banner.triggersIndexUpgrade {
                Button(actionLabel) {
                    state.dismissBanner()
                    Task { await state.reindexAll(forceReindex: true) }
                }
                .buttonStyle(.borderedProminent)
                .tint(OrmmaTheme.accent)
                .controlSize(.small)
                .disabled(state.isIndexing)
            }

            Button {
                state.dismissBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(OrmmaTheme.inkSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss message")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(bgColor)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(borderColor, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.14), radius: 12, y: 4)
        )
    }

    private func handleFileDrop(_ providers: [NSItemProvider]) -> Bool {
        let appState = state
        let urlProviders = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !urlProviders.isEmpty else { return false }

        Task { @MainActor in
            var loaded: [URL] = []
            for provider in urlProviders {
                let url: URL? = await withCheckedContinuation { continuation in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in
                        continuation.resume(returning: url)
                    }
                }
                if let url { loaded.append(url) }
            }
            if !loaded.isEmpty {
                appState.handleDroppedOrSelectedURLs(loaded)
            }
        }
        return true
    }
}

/// Ensures the main Ormma window is always registered in macOS's Window menu with its current title.
private struct MainWindowMenuRegistrar: NSViewRepresentable {
    let title: String

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            if let window = view?.window {
                Self.register(window, title: title)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            if let window = nsView?.window {
                Self.register(window, title: title)
            }
        }
    }

    @MainActor
    private static func register(_ window: NSWindow, title: String) {
        window.isExcludedFromWindowsMenu = false
        window.title = title
        NSApp.addWindowsItem(window, title: title, filename: false)
        NSApp.changeWindowsItem(window, title: title, filename: false)
    }
}
