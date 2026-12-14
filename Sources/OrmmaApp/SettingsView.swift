import AppKit
import OrmmaCore
import OrmmaLLM
import SwiftUI

struct SettingsView: View {
    @Bindable var state: OrmmaAppState
    @State private var selectedMCPClient = "Claude Desktop"

    var body: some View {
        TabView(selection: $state.settingsTab) {
            privacyTab
                .tabItem {
                    Label("Privacy & Index", systemImage: "lock.shield")
                }
                .tag(SettingsTab.privacy)

            localModelTab
                .tabItem {
                    Label("Local Model", systemImage: "cpu")
                }
                .tag(SettingsTab.model)

            mcpTab
                .tabItem {
                    Label("AI Assistants", systemImage: "point.3.connected.trianglepath.dotted")
                }
                .tag(SettingsTab.mcp)

            licenseTab
                .tabItem {
                    Label("License", systemImage: "key")
                }
                .tag(SettingsTab.license)
        }
        .frame(width: 700, height: 540)
        .background(SettingsWindowConfigurator())
        .sheet(isPresented: $state.showLibraryFilesSheet) {
            LibraryFilesView(state: state)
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
            "Delete all Ormma index data, keys, and logs?",
            isPresented: $state.showDeleteAllDataConfirmation
        ) {
            Button("Delete All Ormma Data", role: .destructive) {
                Task { await state.deleteAllOrmmaData() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently removes Ormma's local index, encryption key, encrypted MCP audit log, and saved settings. Your original folders and files are never modified.")
        }
    }

    // MARK: - Privacy & Index

    private var privacyTab: some View {
        Form {
            Section("Local Storage & Privacy") {
                LabeledContent("Network access") {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(state.llmConfig.enabled ? "Loopback only (127.0.0.1)" : "Offline (no background requests)")
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                        Text("Manual \"Check for Updates\" sends IP & macOS User-Agent to ormma.app.")
                            .font(.caption2)
                            .foregroundStyle(OrmmaTheme.inkTertiary)
                    }
                }
                LabeledContent("Index encryption") {
                    Text("AES-256-GCM at rest (content, paths & metadata) · Keychain key")
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                LabeledContent("On-device models") {
                    Text(OnDeviceEmbedder.shared.backendDescription)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                LabeledContent("Indexed library") {
                    Text("\(state.stats.documentCount) files · \(state.stats.chunkCount) passages · \(state.stats.folderCount) folders")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                LabeledContent("Index file") {
                    HStack(spacing: 8) {
                        Text(state.databasePathAbbreviated)
                            .font(OrmmaTheme.metaLabelFont)
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Reveal") {
                            state.revealInFinder(path: state.databasePathDisplay)
                        }
                        .controlSize(.small)
                    }
                }
                Picker("Keep question history", selection: Binding(
                    get: { state.historyRetention },
                    set: { newMode in
                        Task { await state.setHistoryRetention(newMode) }
                    }
                )) {
                    ForEach(HistoryRetention.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            }

            Section("Verifiable Privacy Proof") {
                let integrity = CoreMLModelLocator.verifyAllBundledModels()
                LabeledContent("Model SHA-256 manifest") {
                    Text(integrity.verified ? "Verified (\(integrity.fileCount) files · \(integrity.digestShort))" : "Not verified (\(integrity.digestShort))")
                        .font(OrmmaTheme.metaLabelFont)
                        .foregroundStyle(integrity.verified ? OrmmaTheme.trustGreen : OrmmaTheme.errorInk)
                }
                LabeledContent("Sandboxed parser & MCP") {
                    Text("App Sandbox · Zero CFNetwork linkage in OrmmaParser.xpc & ormma-mcp")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                HStack {
                    Text("Verify entitlements and binary linkage yourself in Terminal:")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                    Spacer()
                    Button("Copy Verification Commands") {
                        state.copyString(state.privacyVerificationCommands, confirmation: "Copied codesign & otool verification commands")
                    }
                    .controlSize(.small)
                }
            }

            Section("Maintenance") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        Button("Re-index All Folders") {
                            Task { await state.reindexAll(forceReindex: true) }
                        }
                        .fixedSize()
                        .disabled(state.isIndexing || state.folders.isEmpty)

                        Button("Load Sample Library") {
                            Task { await state.loadSampleLibrary() }
                        }
                        .fixedSize()
                        .disabled(state.isIndexing)

                        Button("View Files & Skipped…") {
                            state.showLibraryFilesSheet = true
                        }
                        .fixedSize()
                    }

                    HStack(spacing: 10) {
                        Button("Copy Diagnostic Report") {
                            state.copyDiagnosticReport()
                        }
                        .fixedSize()

                        Button("Clear History…", role: .destructive) {
                            state.showClearHistoryConfirmation = true
                        }
                        .fixedSize()
                        .disabled(state.history.isEmpty)

                        Spacer()

                        Button("Delete All Ormma Data…", role: .destructive) {
                            state.showDeleteAllDataConfirmation = true
                        }
                        .fixedSize()
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Local Model

    private var localModelTab: some View {
        Form {
            Section("On-Device Answering Engines") {
                LabeledContent("Built-in Extractive QA") {
                    Text("Active (MiniLM SQuAD 2.0 Int8 · 100% offline)")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.trustGreen)
                }

                Toggle("Use Apple Foundation Models when available", isOn: Binding(
                    get: { state.llmConfig.preferAppleFoundationModels },
                    set: { newVal in
                        state.llmConfig.preferAppleFoundationModels = newVal
                        state.saveLLMConfig()
                    }
                ))
                .disabled(!AppleFoundationModelsSupport.isAvailable)

                LabeledContent("Apple Foundation Models") {
                    Text(AppleFoundationModelsSupport.statusSummary)
                        .font(.caption)
                        .foregroundStyle(AppleFoundationModelsSupport.isAvailable ? OrmmaTheme.trustGreen : OrmmaTheme.inkTertiary)
                }
            }

            Section("Optional Local Ollama (3B+ Recommended)") {
                Toggle("Use local Ollama for plain-language answers", isOn: Binding(
                    get: { state.llmConfig.enabled },
                    set: { newVal in
                        state.llmConfig.enabled = newVal
                        state.saveLLMConfig()
                        if newVal {
                            Task { await state.detectLocalModels(silent: true) }
                        }
                    }
                ))

                Text("Each generated claim must quote a verbatim span from its cited passage and pass localized fact & item-scope checking before being shown. Unverified claims are dropped.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
            }

            Section("Connection (Loopback Only)") {
                LabeledContent("Localhost URL") {
                    HStack(spacing: 8) {
                        TextField("", text: Binding(
                            get: { state.llmConfig.endpointURL },
                            set: { newVal in
                                state.llmConfig.endpointURL = newVal
                                state.saveLLMConfig()
                            }
                        ), prompt: Text("http://127.0.0.1:11434"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))

                        Button {
                            Task { await state.detectLocalModels(silent: false) }
                        } label: {
                            if state.isCheckingOllama {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Detect")
                            }
                        }
                        .controlSize(.small)
                    }
                }

                if state.llmConfig.validatedLoopbackURL == nil {
                    Label("Non-local hosts are blocked. Only 127.0.0.1, localhost, or ::1 are allowed.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.errorInk)
                } else {
                    Text(state.ollamaStatusMessage)
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }

                let localModels = state.detectedModels.filter { !$0.isRemoteCloud }
                if !localModels.isEmpty {
                    Picker("Model", selection: Binding(
                        get: { state.llmConfig.modelName },
                        set: { newVal in
                            state.llmConfig.modelName = newVal
                            state.saveLLMConfig()
                        }
                    )) {
                        if !localModels.contains(where: { $0.name == state.llmConfig.modelName }) {
                            Text("\(state.llmConfig.modelName) (not installed)")
                                .tag(state.llmConfig.modelName)
                        }
                        ForEach(localModels) { model in
                            let suffix = model.formattedSize.map { " (\($0))" } ?? ""
                            let warn = model.isBelowRecommendedSize ? " — small" : ""
                            Text("\(model.name)\(suffix)\(warn)")
                                .tag(model.name)
                        }
                    }
                } else {
                    LabeledContent("Model name") {
                        TextField("", text: Binding(
                            get: { state.llmConfig.modelName },
                            set: { newVal in
                                state.llmConfig.modelName = newVal
                                state.saveLLMConfig()
                            }
                        ), prompt: Text("qwen2.5:3b"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                    }
                }

                if let warning = state.selectedModelWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.errorInk)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            if state.detectedModels.isEmpty && state.llmConfig.validatedLoopbackURL != nil {
                Task { await state.detectLocalModels(silent: true) }
            }
        }
    }

    // MARK: - Share with AI Assistants (MCP)

    private var mcpTab: some View {
        Form {
            Section("Share with AI Assistants (MCP)") {
                Text("Passages these assistants request are sent to them. Cloud assistants such as Claude Desktop and Cursor send them on to their provider under that provider's terms. Ormma itself still makes no network connections. Folder sharing is off by default.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)

                if state.folders.isEmpty {
                    Text("Add a folder to Ormma first, then choose which folders AI assistants may query.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                } else {
                    HStack {
                        Text(state.mcpTodaySummary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                        Spacer()
                        if state.folders.contains(where: \.mcpShared) {
                            Button("Revoke All Sharing", role: .destructive) {
                                Task { await state.revokeAllMCPSharing() }
                            }
                            .controlSize(.small)
                        }
                    }
                    ForEach(state.folders) { folder in
                        Toggle(isOn: Binding(
                            get: { folder.mcpShared },
                            set: { newVal in
                                Task { await state.requestToggleFolderMCPSharing(folder, enabled: newVal) }
                            }
                        )) {
                            HStack {
                                Text(folder.displayName)
                                Spacer()
                                Text("\(folder.documentCount) files")
                                    .font(OrmmaTheme.metaLabelFont)
                                    .foregroundStyle(OrmmaTheme.inkTertiary)
                            }
                        }
                    }
                }
            }

            Section("Client Setup") {
                Picker("Client", selection: $selectedMCPClient) {
                    Text("Claude Desktop").tag("Claude Desktop")
                    Text("Cursor").tag("Cursor")
                    Text("Claude Code").tag("Claude Code")
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                Text(mcpInstallInstruction)
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)

                Text(state.mcpConfigSnippet(for: selectedMCPClient))
                    .font(OrmmaTheme.monoCodeFont)
                    .foregroundStyle(OrmmaTheme.inkPrimary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 7).fill(OrmmaTheme.subtleSurface))

                HStack(spacing: 10) {
                    if selectedMCPClient != "Claude Code" {
                        Button {
                            state.installMCPConfig(for: selectedMCPClient)
                        } label: {
                            Label("Install for \(selectedMCPClient)", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(OrmmaTheme.accent)
                        .controlSize(.small)
                    }

                    Button {
                        state.copyString(
                            state.mcpConfigSnippet(for: selectedMCPClient),
                            confirmation: "Copied \(selectedMCPClient) MCP config"
                        )
                    } label: {
                        Label(selectedMCPClient == "Claude Code" ? "Copy Command" : "Copy JSON", systemImage: "doc.on.doc")
                    }
                    .controlSize(.small)

                    Button {
                        Task { await state.runMCPSelfTest() }
                    } label: {
                        if state.isRunningMCPSelfTest {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Test ormma-mcp", systemImage: "checkmark.circle")
                        }
                    }
                    .controlSize(.small)
                    .disabled(state.isRunningMCPSelfTest)
                }

                if let installMsg = state.mcpInstallStatus {
                    Label(installMsg, systemImage: state.mcpInstallSucceeded == true ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(state.mcpInstallSucceeded == true ? OrmmaTheme.trustGreen : OrmmaTheme.errorInk)
                }

                if let msg = state.mcpSelfTestResult {
                    Label(msg, systemImage: state.mcpSelfTestPassed == true ? "checkmark.circle.fill" : "xmark.octagon.fill")
                        .font(.caption)
                        .foregroundStyle(state.mcpSelfTestPassed == true ? OrmmaTheme.trustGreen : OrmmaTheme.errorInk)
                }
            }

            Section("Recent MCP Access Log") {
                if state.mcpAuditEntries.isEmpty {
                    Text("No assistant requests recorded yet.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                } else {
                    ForEach(state.mcpAuditEntries.prefix(15)) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("\(entry.clientName) · \(entry.toolName)")
                                    .font(.caption.weight(.medium))
                                Spacer()
                                Text(entry.timestamp, style: .time)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(OrmmaTheme.inkTertiary)
                            }
                            Text(entry.querySummary)
                                .font(.caption2)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .lineLimit(1)
                            if !entry.filesTouched.isEmpty {
                                Text("Files: \(entry.filesTouched.joined(separator: ", "))")
                                    .font(.caption2)
                                    .foregroundStyle(OrmmaTheme.inkTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                HStack {
                    Button("Refresh") { state.refreshMCPAuditLog() }
                        .controlSize(.small)
                    Spacer()
                    Button("Clear Log", role: .destructive) { state.clearMCPAuditLog() }
                        .controlSize(.small)
                        .disabled(state.mcpAuditEntries.isEmpty)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            state.refreshMCPAuditLog()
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

    private var mcpInstallInstruction: String {
        switch selectedMCPClient {
        case "Claude Desktop":
            return "Click Install to update ~/Library/Application Support/Claude/claude_desktop_config.json automatically, or copy the JSON below."
        case "Cursor":
            return "Click Install to update ~/.cursor/mcp.json automatically, or copy the JSON below."
        default:
            return "Run this command in Terminal to register Ormma with Claude Code:"
        }
    }

    // MARK: - Offline Ed25519 License

    private var licenseTab: some View {
        Form {
            Section("License Status") {
                switch state.licenseState {
                case .licensed(let payload, let fingerprint):
                    LabeledContent("Licensed to") {
                        Text(payload.displayNameOrFallback)
                            .fontWeight(.medium)
                    }
                    if !payload.displayIdentifier.isEmpty {
                        LabeledContent(payload.buyerId.isEmpty ? "Email" : "License ID") {
                            Text(payload.displayIdentifier)
                                .font(OrmmaTheme.metaLabelFont)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                        }
                    }
                    LabeledContent("Edition") {
                        Text("\(payload.edition) · Offline Perpetual (\(fingerprint))")
                            .font(OrmmaTheme.metaLabelFont)
                            .foregroundStyle(OrmmaTheme.trustGreen)
                    }
                    HStack(spacing: 10) {
                        Button("Restore License…") {
                            state.chooseLicenseFile()
                        }
                        .controlSize(.small)

                        Spacer()

                        Button("Remove License", role: .destructive) {
                            state.clearLicense()
                        }
                        .controlSize(.small)
                    }

                case .trial(let limit):
                    LabeledContent("Mode") {
                        Text("Offline Trial (\(min(state.stats.documentCount, limit)) of \(limit) files)")
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                    }

                    if state.trialLimitSkippedCount > 0 {
                        Label(
                            "\(state.trialLimitSkippedCount) \(state.trialLimitSkippedCount == 1 ? "file was" : "files were") skipped because of the \(limit)-file trial limit. Activate a license and re-index to include them.",
                            systemImage: "exclamationmark.triangle.fill"
                        )
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.accent)
                    }

                    Text("Ormma works offline with no account or subscription. Activate a signed license key (or drop a .ormmalicense file onto the window) for unlimited files.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)

                    LabeledContent("License key") {
                        TextField("", text: $state.licenseKeyInput, prompt: Text("Paste signed license key"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .font(OrmmaTheme.monoCodeFont)
                    }

                    HStack(spacing: 10) {
                        Button("Activate Offline") {
                            state.activateLicense()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(OrmmaTheme.accent)
                        .disabled(state.licenseKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                        Button("Open .ormmalicense…") {
                            state.chooseLicenseFile()
                        }

                        Spacer()

                        Button("Purchase License…") {
                            NSWorkspace.shared.open(LicenseManager.purchaseURL)
                        }
                    }

                    if let msg = state.licenseMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(state.licenseMessageIsError ? OrmmaTheme.errorInk : OrmmaTheme.trustGreen)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

/// Disables the zoom button and resizing on the Settings window to follow macOS Settings conventions.
private struct SettingsWindowConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async { [weak view] in
            Self.configure(view?.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        DispatchQueue.main.async { [weak nsView] in
            Self.configure(nsView?.window)
        }
    }

    @MainActor
    private static func configure(_ window: NSWindow?) {
        guard let window else { return }
        window.styleMask.remove(.resizable)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
    }
}
