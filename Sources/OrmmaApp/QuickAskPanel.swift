import AppKit
import Carbon
import OrmmaCore
import SwiftUI

/// System-wide `⌘⇧Space` hotkey using Carbon's `RegisterEventHotKey` (requires zero Accessibility permissions).
@MainActor
final class GlobalHotKeyManager {
    static let shared = GlobalHotKeyManager()

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    func register(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
        guard hotKeyRef == nil else { return }

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let mgr = Unmanaged<GlobalHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in
                    mgr.onTrigger?()
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )
        guard installStatus == noErr else { return }

        let hotKeyID = EventHotKeyID(signature: OSType(0x4F524D41), id: 1) // 'ORMA'
        RegisterEventHotKey(
            UInt32(kVK_Space),
            UInt32(cmdKey | shiftKey),
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}

/// Spotlight/Raycast-style floating Quick-Ask NSPanel accessible anywhere via `⌘⇧Space` or Menu Bar (P1-7).
@MainActor
final class QuickAskPanelController: NSObject, NSWindowDelegate {
    private final class FloatingPanel: NSPanel {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { false }
    }

    private var panel: FloatingPanel?
    private weak var appState: OrmmaAppState?
    private var onOpenMainWindow: (() -> Void)?

    func configure(state: OrmmaAppState, onOpenMainWindow: @escaping () -> Void) {
        self.appState = state
        self.onOpenMainWindow = onOpenMainWindow
    }

    func toggle() {
        if let panel, panel.isVisible {
            dismiss()
        } else {
            show()
        }
    }

    func show() {
        guard let state = appState else { return }
        if panel == nil {
            let p = FloatingPanel(
                contentRect: NSRect(x: 0, y: 0, width: 640, height: 420),
                styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.isFloatingPanel = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.isMovableByWindowBackground = true
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = true
            p.standardWindowButton(.closeButton)?.isHidden = true
            p.standardWindowButton(.miniaturizeButton)?.isHidden = true
            p.standardWindowButton(.zoomButton)?.isHidden = true
            p.delegate = self

            let root = QuickAskView(
                state: state,
                onDismiss: { [weak self] in self?.dismiss() },
                onOpenMain: { [weak self] answer in
                    guard let self else { return }
                    if let answer {
                        state.adoptQuickAskAnswer(answer)
                    }
                    self.dismiss()
                    self.onOpenMainWindow?()
                }
            )
            p.contentView = NSHostingView(rootView: root)
            self.panel = p
        }

        guard let panel else { return }
        // Position centered in the upper third of the active screen
        let screen = NSScreen.main ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            let w: CGFloat = 640
            let h: CGFloat = 440
            let x = frame.midX - w / 2
            let y = frame.maxY - h - max(70, frame.height * 0.14)
            panel.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
        }

        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        state.quickAskFocusTrigger += 1
    }

    func dismiss() {
        panel?.orderOut(nil)
    }

    func windowDidResignKey(_ notification: Notification) {
        dismiss()
    }
}

private struct QuickAskView: View {
    @Bindable var state: OrmmaAppState
    let onDismiss: () -> Void
    let onOpenMain: (AnswerResult?) -> Void

    @State private var query: String = ""
    @State private var isRunning: Bool = false
    @State private var preliminary: [PreliminarySourceHit] = []
    @State private var answer: AnswerResult?
    @State private var activeTask: Task<Void, Never>?
    @FocusState private var isInputFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.title3.weight(.medium))
                    .foregroundStyle(OrmmaTheme.accent)

                TextField("Ask your local files…", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .regular))
                    .foregroundStyle(OrmmaTheme.inkPrimary)
                    .focused($isInputFocused)
                    .onSubmit { submit() }

                if isRunning {
                    ProgressView()
                        .controlSize(.small)
                } else if !query.isEmpty {
                    Button {
                        query = ""
                        answer = nil
                        preliminary = []
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(OrmmaTheme.inkTertiary)
                    }
                    .buttonStyle(.plain)
                }

                Text("⌘⇧Space")
                    .font(.caption2.monospaced())
                    .foregroundStyle(OrmmaTheme.inkTertiary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(RoundedRectangle(cornerRadius: 5).fill(OrmmaTheme.subtleSurface))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider().opacity(0.6)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(preliminary.isEmpty ? "Searching local files…" : "Verifying \(preliminary.count) matching sources…")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                            if !preliminary.isEmpty {
                                ForEach(preliminary) { hit in
                                    HStack(spacing: 8) {
                                        Image(systemName: hit.documentKind.symbolName)
                                            .font(.caption)
                                            .foregroundStyle(OrmmaTheme.accent)
                                        Text(hit.documentTitle)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(OrmmaTheme.inkPrimary)
                                            .lineLimit(1)
                                        Text(hit.locator)
                                            .font(.caption)
                                            .foregroundStyle(OrmmaTheme.inkTertiary)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                        .padding(16)
                    } else if let answer {
                        quickAnswerBody(answer)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Searching \(state.stats.documentCount) indexed files offline")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                            if !state.history.isEmpty {
                                Text("Recent")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(OrmmaTheme.inkSecondary)
                                    .padding(.top, 4)
                                ForEach(state.history.prefix(4)) { entry in
                                    Button {
                                        query = entry.question
                                        answer = entry.result
                                    } label: {
                                        HStack {
                                            Image(systemName: "clock.arrow.circlepath")
                                                .font(.caption)
                                                .foregroundStyle(OrmmaTheme.inkTertiary)
                                            Text(entry.question)
                                                .font(.callout)
                                                .foregroundStyle(OrmmaTheme.inkPrimary)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                        .padding(.vertical, 4)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider().opacity(0.6)

            HStack(spacing: 12) {
                if let primary = answer?.citations.first {
                    Button {
                        state.openFile(at: primary.chunk.documentPath)
                        onDismiss()
                    } label: {
                        Label("Open File", systemImage: "arrow.up.forward.app")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut("o", modifiers: .command)
                }

                Spacer()

                Button("Open in Ormma") {
                    onOpenMain(answer)
                }
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(OrmmaTheme.accent)

                Button("Esc") {
                    onDismiss()
                }
                .buttonStyle(.plain)
                .font(.caption2.monospaced())
                .foregroundStyle(OrmmaTheme.inkTertiary)
                .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(OrmmaTheme.hairline, lineWidth: 1)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .onChange(of: state.quickAskFocusTrigger) { _, _ in
            isInputFocused = true
        }
        .onAppear {
            isInputFocused = true
        }
    }

    @ViewBuilder
    private func quickAnswerBody(_ answer: AnswerResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if answer.hasGroundedPassages, let primary = answer.citations.first {
                Text(primary.quote)
                    .font(OrmmaTheme.answerProseFont)
                    .foregroundStyle(OrmmaTheme.inkPrimary)
                    .lineSpacing(4)
                    .textSelection(.enabled)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(answer.citations.prefix(3)) { cite in
                        Button {
                            state.openFile(at: cite.chunk.documentPath)
                            onDismiss()
                        } label: {
                            HStack(spacing: 8) {
                                Text("[\(cite.index)]")
                                    .font(.caption.monospacedDigit().weight(.bold))
                                    .foregroundStyle(OrmmaTheme.accent)
                                Image(systemName: cite.chunk.documentKind.symbolName)
                                    .font(.caption)
                                    .foregroundStyle(OrmmaTheme.inkSecondary)
                                Text(cite.chunk.documentTitle)
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(OrmmaTheme.inkPrimary)
                                    .lineLimit(1)
                                Text(cite.chunk.locator)
                                    .font(.caption)
                                    .foregroundStyle(OrmmaTheme.inkTertiary)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "arrow.up.forward")
                                    .font(.caption2)
                                    .foregroundStyle(OrmmaTheme.inkTertiary)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8).fill(OrmmaTheme.subtleSurface))
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                Text(answer.answerText)
                    .font(.callout)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
            }
        }
        .padding(16)
    }

    private func submit() {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let engine = state.answerEngine else { return }
        activeTask?.cancel()
        isRunning = true
        preliminary = []
        answer = nil

        let llmConfig = state.llmConfig
        activeTask = Task {
            do {
                let res = try await engine.ask(
                    question: trimmed,
                    llmConfig: llmConfig,
                    saveToHistory: true,
                    onPreliminaryHits: { hits in
                        Task { @MainActor in
                            self.preliminary = hits
                        }
                    }
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self.answer = res
                    self.isRunning = false
                }
                await state.refreshHistoryOnly()
            } catch {
                await MainActor.run {
                    self.isRunning = false
                }
            }
        }
    }
}
