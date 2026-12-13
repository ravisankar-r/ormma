import AppKit
import OrmmaCore
import SwiftUI

@MainActor
final class OrmmaAppDelegate: NSObject, NSApplicationDelegate {
    private var pendingURLs: [URL] = []
    let quickAskController = QuickAskPanelController()

    var onOpenURLs: (([URL]) -> Void)? {
        didSet {
            guard let handler = onOpenURLs, !pendingURLs.isEmpty else { return }
            let queued = pendingURLs
            pendingURLs.removeAll()
            handler(queued)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalHotKeyManager.shared.unregister()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let handler = onOpenURLs {
            handler(urls)
        } else {
            pendingURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@main
struct OrmmaApp: App {
    @NSApplicationDelegateAdaptor(OrmmaAppDelegate.self) var appDelegate
    @State private var state = OrmmaAppState()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Ormma", id: "main") {
            ContentView(state: state)
                .frame(minWidth: 780, minHeight: 540)
                .onAppear {
                    appDelegate.onOpenURLs = { urls in
                        state.handleDroppedOrSelectedURLs(urls)
                    }
                    appDelegate.quickAskController.configure(state: state) {
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    GlobalHotKeyManager.shared.register { [weak appDelegate] in
                        appDelegate?.quickAskController.toggle()
                    }
                }
        }
        .defaultSize(width: 1160, height: 760)
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Question") {
                    state.startNewQuestion()
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(state.databaseFatalError != nil)

                Divider()

                Button("Add Folder to Library…") {
                    state.addFolderViaPanel()
                }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(state.databaseFatalError != nil)

                Button("Open Cited File") {
                    if let path = state.selectedCitation?.chunk.documentPath ?? state.currentAnswer?.citations.first?.chunk.documentPath {
                        state.openFile(at: path)
                    }
                }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(state.currentAnswer?.citations.isEmpty ?? true)

                Button("Open Cited File (⌘↵)") {
                    if let path = state.selectedCitation?.chunk.documentPath ?? state.currentAnswer?.citations.first?.chunk.documentPath {
                        state.openFile(at: path)
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(state.currentAnswer?.citations.isEmpty ?? true)

                Divider()

                Button("Quick Ask Floating Panel") {
                    appDelegate.quickAskController.toggle()
                }
                .disabled(state.databaseFatalError != nil)
            }

            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Copy Answer with Citations") {
                    state.copyAnswerWithFootnotes()
                }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!(state.currentAnswer?.hasGroundedPassages ?? false))
            }

            CommandGroup(after: .textEditing) {
                Divider()
                Button("Focus Search") {
                    state.focusSearchTrigger += 1
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(state.databaseFatalError != nil)
            }

            CommandMenu("Library") {
                Button("Re-index All Folders") {
                    Task { await state.reindexAll() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(state.isIndexing || state.folders.isEmpty || state.databaseFatalError != nil)

                if state.isIndexing {
                    Button("Stop Indexing") {
                        state.cancelIndexing()
                    }
                    .keyboardShortcut(".", modifiers: .command)
                }

                Button("Library Files & Status…") {
                    state.showLibraryFilesSheet = true
                }
                .disabled(state.databaseFatalError != nil)

                Button("Load Sample Library") {
                    Task { await state.loadSampleLibrary() }
                }
                .disabled(state.isIndexing || state.databaseFatalError != nil)
            }

            // Single sidebar command + single inspector command, both bound directly to live state.
            CommandGroup(replacing: .sidebar) {
                Button(state.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                    state.toggleSidebar()
                }
                .keyboardShortcut("s", modifiers: [.command, .control])

                Button(state.isInspectorVisible ? "Hide Source Inspector" : "Show Source Inspector") {
                    state.toggleInspector()
                }
                .keyboardShortcut("i", modifiers: .command)

                Divider()

                ForEach(1...5, id: \.self) { num in
                    Button("Inspect Citation [\(num)]") {
                        state.inspectCitationByNumber(num)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(num)")), modifiers: .command)
                    .disabled((state.currentAnswer?.citations.count ?? 0) < num)
                }

                Divider()

                Button("Previous Citation") {
                    state.stepCitation(delta: -1)
                }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled((state.currentAnswer?.citations.count ?? 0) < 2)

                Button("Next Citation") {
                    state.stepCitation(delta: 1)
                }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled((state.currentAnswer?.citations.count ?? 0) < 2)
            }

            CommandGroup(replacing: .help) {
                Button("Ormma Privacy & Security Overview") {
                    state.openSettings(tab: .privacy)
                }

                Button("AI Assistant Setup (MCP)…") {
                    state.openSettings(tab: .mcp)
                }

                Button("License & Offline Activation…") {
                    state.openSettings(tab: .license)
                }

                Divider()

                Button("Security & Format Documentation (ormma.app)") {
                    if let url = URL(string: "https://ormma.app/security.html") {
                        NSWorkspace.shared.open(url)
                    }
                }

                Button("Privacy Policy (ormma.app)") {
                    if let url = URL(string: "https://ormma.app/privacy.html") {
                        NSWorkspace.shared.open(url)
                    }
                }

                Divider()

                Button("Copy Diagnostic Report") {
                    state.copyDiagnosticReport()
                }

                Button("Check for Updates…") {
                    Task { await state.checkForUpdates() }
                }
                .disabled(state.isCheckingForUpdates)

                Divider()

                Button("Contact Support (support@ormma.app)") {
                    if let url = URL(string: "mailto:support@ormma.app?subject=Ormma%20Support") {
                        NSWorkspace.shared.open(url)
                    }
                }
            }
        }

        Settings {
            if let fatal = state.databaseFatalError {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .font(.system(size: 32))
                        .foregroundStyle(OrmmaTheme.errorInk)
                    Text("Local Index Unavailable")
                        .font(.headline)
                    Text(fatal)
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(28)
                .frame(width: 460, height: 220)
            } else {
                SettingsView(state: state)
            }
        }

        MenuBarExtra("Ormma", systemImage: "magnifyingglass") {
            Button("Quick Ask (⌘⇧Space)") {
                appDelegate.quickAskController.toggle()
            }
            .disabled(state.databaseFatalError != nil)

            Button("Open Ormma") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }

            Divider()

            Button("Add Folder to Library…") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
                state.addFolderViaPanel()
            }
            .disabled(state.databaseFatalError != nil)

            if state.stats.documentCount > 0 {
                Text("\(state.stats.documentCount) indexed files · 100% offline")
            }

            Divider()

            Button("Quit Ormma") {
                NSApp.terminate(nil)
            }
        }
    }
}
