import AppKit
import OrmmaCore
import OrmmaLLM
import SwiftUI

struct SettingsView: View {
    @Bindable var state: OrmmaAppState
    @State private var selectedMCPClient = "Claude Desktop"
    @State private var apiKeyDraft = ""
    @State private var apiKeyStored = false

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
                        Text(state.llmConfig.enabled ? (state.llmConfig.allowLocalNetwork ? "Your local network (model server you chose)" : "Loopback only (127.0.0.1)") : "Offline (no background requests)")
                            .foregroundStyle(OrmmaTheme.inkSecondary)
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

    /// Reader name from the bundled `manifest.json` (`qa_reader.source`), so the label follows the shipped model.
    private static var readerModelName: String {
        guard let dir = CoreMLModelLocator.modelsDirectory(),
              let data = try? Data(contentsOf: dir.appendingPathComponent("manifest.json")),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let reader = json["qa_reader"] as? [String: Any],
              let source = reader["source"] as? String, !source.isEmpty
        else { return "built-in reader" }
        return source
    }

    private var localModelTab: some View {
        Form {
            Section("On-Device Answering Engines") {
                LabeledContent("Built-in Extractive QA") {
                    Text("Active (\(Self.readerModelName) · 100% offline)")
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

            Section("Local model (optional)") {
                Toggle("Use a local model for plain-language answers", isOn: Binding(
                    get: { state.llmConfig.enabled },
                    set: { newVal in
                        state.llmConfig.enabled = newVal
                        state.saveLLMConfig()
                        if newVal {
                            Task { await state.detectLocalModels(silent: true) }
                        }
                    }
                ))
                Text(state.llmConfig.enabled ? "On: answers are written by the model you choose below." : "Off: Ormma answers with its built-in on-device engine and contacts no model server.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)

                Text("Ormma sends the model your question and the passages it found, nothing else. Ormma does not download models: run one yourself in Ollama, LM Studio, llama.cpp, Jan, MLX-LM or vLLM.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)

                Text("Each generated claim must quote a verbatim span from its cited passage and pass fact and item-scope checks before it is shown. Unverified claims are dropped.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
            }

            Section("Servers on this Mac") {
                HStack {
                    Button {
                        Task { await state.detectServers() }
                    } label: {
                        if state.isDetectingServers {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Detect")
                        }
                    }
                    .controlSize(.small)
                    Text("Checks 127.0.0.1 on ports 11434, 1234, 8080, 1337 and 8000.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                if state.hasDetectedOnce && state.detectedServers.isEmpty {
                    Text("No local model server answered. Start one, or enter its address below.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                }
                ForEach(state.detectedServers) { server in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(server.label) · port \(server.port)")
                            Text(server.kind == .ollama ? "Ollama API" : "OpenAI-compatible API")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                            Spacer()
                            Button("Use") { state.useDetectedServer(server) }
                                .controlSize(.small)
                        }
                        let names = server.models.filter { !$0.isRemoteCloud }.map(\.name)
                        Text(names.isEmpty ? "No models listed" : names.joined(separator: ", "))
                            .font(.caption.monospaced())
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                            .lineLimit(2)
                    }
                }
            }

            Section("Server") {
                Picker("Kind", selection: Binding(
                    get: { state.llmConfig.serverKind },
                    set: { newVal in
                        state.llmConfig.serverKind = newVal
                        state.saveLLMConfig()
                    }
                )) {
                    Text("Ollama").tag(LocalModelServerKind.ollama)
                    Text("OpenAI-compatible").tag(LocalModelServerKind.openaiCompatible)
                }

                LabeledContent("URL") {
                    HStack(spacing: 8) {
                        TextField("", text: Binding(
                            get: { state.llmConfig.endpointURL },
                            set: { newVal in
                                state.llmConfig.endpointURL = newVal
                                state.saveLLMConfig()
                            }
                        ), prompt: Text(state.llmConfig.serverKind == .ollama ? "http://127.0.0.1:11434" : "http://127.0.0.1:1234/v1"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))

                        Button {
                            Task { await state.detectLocalModels(silent: false) }
                        } label: {
                            if state.isCheckingOllama {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("List models")
                            }
                        }
                        .controlSize(.small)
                    }
                }

                if state.llmConfig.validatedEndpointURL == nil {
                    Label(state.llmConfig.allowLocalNetwork
                          ? "Blocked. Only this Mac and private local-network addresses are allowed."
                          : "Blocked. Only 127.0.0.1, localhost, or ::1 are allowed.", systemImage: "exclamationmark.triangle.fill")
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
                            Text("\(state.llmConfig.modelName) (not listed)")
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
                        ), prompt: Text("qwen3:4b-instruct-2507"))
                        .labelsHidden()
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.callout, design: .monospaced))
                    }
                }

                LabeledContent("API key (optional)") {
                    HStack(spacing: 8) {
                        SecureField("", text: $apiKeyDraft, prompt: Text(apiKeyStored ? "Saved in Keychain" : "None"))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .onSubmit {
                                if !apiKeyDraft.isEmpty {
                                    apiKeyStored = LocalModelKeychain.save(apiKeyDraft)
                                    apiKeyDraft = ""
                                }
                            }
                        if apiKeyStored {
                            Button("Remove") {
                                LocalModelKeychain.save(nil)
                                apiKeyStored = false
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Text("Most local servers need no key. If you enter one, press Return to store it in your Keychain. It is sent only to this server.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)

                if let warning = state.selectedModelWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.errorInk)
                }

                Toggle("Allow a model server on my local network", isOn: Binding(
                    get: { state.llmConfig.allowLocalNetwork },
                    set: { newVal in
                        state.llmConfig.allowLocalNetwork = newVal
                        state.saveLLMConfig()
                    }
                ))
                if state.llmConfig.allowLocalNetwork {
                    Label("Your question and the passages from your files are sent to that machine, over your network. Only private addresses are allowed (10.x, 172.16-31.x, 192.168.x, 100.64-127.x, fe80::, fc00::, .local names). Public addresses are always refused.", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.errorInk)
                }
            }

            Section("Test") {
                HStack {
                    Button {
                        Task { await state.testLocalModel() }
                    } label: {
                        if state.isTestingModel {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("Test")
                        }
                    }
                    .controlSize(.small)
                    .disabled(state.llmConfig.validatedEndpointURL == nil || state.isTestingModel)
                    Text("Sends one short request. No passages from your files.")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                if let r = state.modelTestResult {
                    let ttft = r.timeToFirstTokenSeconds.map { String(format: "%.2f s", $0) } ?? "n/a"
                    Text("First token \(ttft) · total \(String(format: "%.2f s", r.totalSeconds)) · structured JSON \(r.structuredJSONWorked ? "worked" : "did not work")\(r.structuredMode.map { " (\($0.rawValue))" } ?? "")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(r.structuredJSONWorked ? OrmmaTheme.trustGreen : OrmmaTheme.errorInk)
                }
                if let m = state.modelTestMessage {
                    Text(m)
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.errorInk)
                }
            }

            Section("Model suggestions") {
                Text("Guidance, not a promise. Ormma has no accuracy numbers for any model yet.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
                Text("Qwen3-4B-Instruct-2507, Q4_K_M: about 3 GB of RAM. The model Ormma is tested with.")
                    .font(.caption)
                Text("Larger models such as 8B: for Macs with 16 GB or more. Untested.")
                    .font(.caption)
                Text("See docs/local-models.md in the Ormma repository.")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }
        }
        .formStyle(.grouped)
        .onAppear {
            apiKeyStored = LocalModelKeychain.load() != nil
            if state.llmConfig.enabled && state.detectedModels.isEmpty && state.llmConfig.validatedEndpointURL != nil {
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
