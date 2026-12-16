import AppKit
import OrmmaCore
import SwiftUI

struct AnswerCanvasView: View {
    @Bindable var state: OrmmaAppState
    @FocusState private var isComposerFocused: Bool
    @State private var showWeakMatches = false
    @State private var showProofDrawer = false

    private let contentMaxWidth: CGFloat = 760

    var body: some View {
        ZStack {
            OrmmaTheme.canvasBackground
                .ignoresSafeArea()

            if state.isSearching, let pending = state.pendingQuestion {
                searchingWorkspace(question: pending)
            } else if let answer = state.currentAnswer {
                answerWorkspace(answer)
            } else {
                emptyHeroWorkspace
            }
        }
        .onChange(of: state.focusSearchTrigger) { _, _ in
            isComposerFocused = true
        }
        .onChange(of: state.currentAnswer?.id) { _, _ in
            showWeakMatches = false
            showProofDrawer = false
        }
        .onAppear {
            isComposerFocused = true
        }
    }

    // MARK: - Idle / Welcome Hero

    private var emptyHeroWorkspace: some View {
        ScrollView {
            VStack(spacing: 26) {
                Spacer(minLength: 44)

                VStack(spacing: 10) {
                    OrmmaMarkView(size: 38)
                    Text("Ask anything on your Mac")
                        .font(.system(.largeTitle, design: .serif).weight(.semibold))
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                    Text("Search stays on your device and cites the exact passage from your files.")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                }

                VStack(spacing: 8) {
                    if !state.focusedDocuments.isEmpty {
                        focusedDocumentsBar
                    }
                    composerField(placeholder: "Ask a question across your notes, PDFs, emails, and transcripts…")
                }
                .frame(maxWidth: 660)

                if state.stats.documentCount == 0 {
                    onboardingCard
                        .frame(maxWidth: 660)
                } else {
                    suggestedQuestionsGrid
                        .frame(maxWidth: 660)
                }

                Spacer(minLength: 56)
            }
            .padding(.horizontal, 36)
            .frame(maxWidth: .infinity)
        }
    }

    private var onboardingCard: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "folder.badge.plus")
                    .font(.title3)
                    .foregroundStyle(OrmmaTheme.accent)
                    .frame(width: 34, height: 34)
                    .background(RoundedRectangle(cornerRadius: 8).fill(OrmmaTheme.accentSoft))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Ask questions across your local files with verified citations")
                        .font(.headline)
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                    Text("Ormma indexes folders on your Mac completely offline, cites exact pages and lines for every answer, and tells you honestly when your files don't support an answer. Drop a folder here or try the 6-file sample library.")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack(spacing: 10) {
                Button {
                    state.addFolderViaPanel()
                } label: {
                    Label("Choose Folder…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(OrmmaTheme.accent)

                Button {
                    Task { await state.loadSampleLibrary() }
                } label: {
                    Label("Load Sample Library", systemImage: "sparkles")
                }
                .buttonStyle(.bordered)
                .disabled(state.isIndexing)
            }

            Divider().opacity(0.5)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 10, alignment: .leading)], alignment: .leading, spacing: 8) {
                ForEach(SourceKind.allCases) { kind in
                    Label(kind.displayName, systemImage: kind.symbolName)
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(OrmmaTheme.hairline, lineWidth: 1)
                )
        )
    }

    private var suggestedQuestionsGrid: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(state.hasSampleLibrary ? "Try asking" : "Suggested questions")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(OrmmaTheme.inkTertiary)
                Spacer()
                Text("Searching \(state.activeScopeLabel)")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }

            VStack(spacing: 7) {
                ForEach(state.suggestedPrompts, id: \.self) { prompt in
                    Button {
                        Task { await state.ask(prompt) }
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                                .accessibilityHidden(true)
                            Text(prompt)
                                .font(.callout)
                                .foregroundStyle(OrmmaTheme.inkPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 9)
                                .fill(OrmmaTheme.cardBackground)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9)
                                        .strokeBorder(OrmmaTheme.hairline, lineWidth: 0.75)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Ask: \(prompt)")
                }
            }
        }
    }

    // MARK: - Active Searching / Streaming Workspace

    private func searchingWorkspace(question: String) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(question)
                        .font(OrmmaTheme.questionHeadingFont)
                        .foregroundStyle(OrmmaTheme.inkPrimary)

                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 10) {
                            ProgressView()
                                .controlSize(.small)
                            Text(
                                !state.streamingPreview.isEmpty
                                    ? "Verifying quotes against local passages…"
                                    : (!state.preliminaryHits.isEmpty
                                        ? "Reading \(state.preliminaryHits.count) matching sources…"
                                        : "Searching local files…")
                            )
                                .font(.callout)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                            Spacer()
                            Button("Stop") {
                                state.cancelSearch()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }

                        if !state.preliminaryHits.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(state.preliminaryHits) { hit in
                                    HStack(spacing: 8) {
                                        Image(systemName: hit.documentKind.symbolName)
                                            .font(.caption)
                                            .foregroundStyle(OrmmaTheme.accent)
                                        Text(hit.documentTitle)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(OrmmaTheme.inkPrimary)
                                            .lineLimit(1)
                                        Text(hit.locator)
                                            .font(OrmmaTheme.metaLabelFont)
                                            .foregroundStyle(OrmmaTheme.inkTertiary)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 7).fill(OrmmaTheme.subtleSurface.opacity(0.8)))
                                }
                            }
                        }

                        if !state.streamingPreview.isEmpty {
                            Text(state.streamingPreview)
                                .font(OrmmaTheme.answerProseFont)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .lineSpacing(5)
                            Text("Drafting — checking every citation before showing final answer.")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 12)
                            .fill(OrmmaTheme.cardBackground)
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(OrmmaTheme.hairline, lineWidth: 1))
                    )
                }
                .padding(.horizontal, 36)
                .padding(.top, 26)
                .frame(maxWidth: contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            Divider().opacity(0.6)
            bottomComposerBar
        }
    }

    // MARK: - Answered / Abstention Workspace

    private func answerWorkspace(_ answer: AnswerResult) -> some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if !state.threadHistory.isEmpty {
                        threadTrailCard
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text(answer.question)
                            .font(OrmmaTheme.questionHeadingFont)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .textSelection(.enabled)

                        HStack(spacing: 10) {
                            statusPill(for: answer)

                            Text("Searched \(answer.searchedDocumentCount) \(answer.searchedDocumentCount == 1 ? "file" : "files") in \(answer.elapsedMilliseconds) ms")
                                .font(OrmmaTheme.metaLabelFont)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                                .lineLimit(1)

                            Spacer()

                            if answer.hasGroundedPassages && state.focusedDocuments.isEmpty {
                                let uniqueCount = Set(answer.citations.map(\.chunk.documentId)).count
                                Button {
                                    state.focusOnCurrentAnswerCitations()
                                } label: {
                                    Label(
                                        uniqueCount == 1 ? "Follow up in this file" : "Follow up in \(uniqueCount) files",
                                        systemImage: "arrow.turn.down.right"
                                    )
                                    .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(OrmmaTheme.accent)
                                .help("Scope follow-up questions to the cited source files")
                            }

                            if answer.hasGroundedPassages {
                                Button {
                                    state.copyAnswerWithFootnotes()
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                        .font(.caption.weight(.medium))
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .help("Copy answer with Markdown footnotes (⌘⇧C)")

                                Menu {
                                    Button("Export Evidence as Markdown…") {
                                        state.exportEvidenceBundle(asPDF: false)
                                    }
                                    Button("Export Evidence as PDF…") {
                                        state.exportEvidenceBundle(asPDF: true)
                                    }
                                } label: {
                                    Label("Export", systemImage: "square.and.arrow.up")
                                        .font(.caption.weight(.medium))
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .help("Export verified question, quotes, file paths, and model digest")
                            }

                            if state.history.contains(where: { $0.id == answer.id }) {
                                Button {
                                    Task { await state.deleteCurrentAnswerFromHistory() }
                                } label: {
                                    Image(systemName: "trash")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(OrmmaTheme.inkTertiary)
                                .help("Delete this question from local history")
                                .accessibilityLabel("Delete this question")
                            }
                        }
                    }

                    switch answer.status {
                    case .answered:
                        if case .localLLM = answer.engine {
                            groundedAnswerCard(answer)
                            citedSourcesSection(answer, heading: "Cited passages", citations: answer.citations)
                        } else if case .appleFoundationModels = answer.engine {
                            groundedAnswerCard(answer)
                            citedSourcesSection(answer, heading: "Cited passages", citations: answer.citations)
                        } else {
                            // Default on-device mode: show the best matching passage directly with the
                            // answering span highlighted (avoids repeating the exact same text in a separate card).
                            if let primary = answer.citations.first {
                                bestPassageHeroCard(primary, answer: answer)
                            }
                            let extras = Array(answer.citations.dropFirst())
                            if !extras.isEmpty {
                                citedSourcesSection(answer, heading: "Additional supporting passages", citations: extras)
                            }
                        }
                    case .relevantPassages:
                        citedSourcesSection(answer, heading: "Relevant passages from your library", citations: answer.citations)
                    case .notFound:
                        honestAbstentionCard(answer)
                    case .emptyLibrary:
                        onboardingCard
                    }
                }
                .padding(.horizontal, 36)
                .padding(.top, 26)
                .padding(.bottom, 32)
                .frame(maxWidth: contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }

            Divider().opacity(0.6)
            bottomComposerBar
        }
    }

    private var bottomComposerBar: some View {
        VStack(spacing: 8) {
            if !state.focusedDocuments.isEmpty {
                focusedDocumentsBar
                    .frame(maxWidth: contentMaxWidth - 72, alignment: .leading)
            }
            composerField(placeholder: state.focusedDocuments.isEmpty ? "Ask another question…" : "Ask about \(state.activeScopeLabel)…")
                .frame(maxWidth: contentMaxWidth - 72)
        }
        .padding(.horizontal, 36)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background(OrmmaTheme.canvasBackground)
    }

    private var threadTrailCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.caption2)
                    .foregroundStyle(OrmmaTheme.accent)
                Text("Earlier in this thread (\(state.threadHistory.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(OrmmaTheme.inkSecondary)
                Spacer()
            }
            ForEach(state.threadHistory) { prior in
                Button {
                    state.restoreThreadAnswer(prior)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.caption2)
                            .foregroundStyle(OrmmaTheme.inkTertiary)
                        Text(prior.question)
                            .font(.caption)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .lineLimit(1)
                        Spacer()
                        Text("\(prior.citations.count) cited")
                            .font(.caption2)
                            .foregroundStyle(OrmmaTheme.inkTertiary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RoundedRectangle(cornerRadius: 6).fill(OrmmaTheme.subtleSurface.opacity(0.75)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(OrmmaTheme.cardBackground)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(OrmmaTheme.hairline, lineWidth: 0.8))
        )
    }

    private var focusedDocumentsBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.caption)
                .foregroundStyle(OrmmaTheme.accent)
            Text("Focused on \(state.activeScopeLabel)")
                .font(.caption.weight(.medium))
                .foregroundStyle(OrmmaTheme.inkPrimary)
                .lineLimit(1)
            Button {
                state.clearDocumentFocus()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }
            .buttonStyle(.plain)
            .help("Clear file focus and search all folders")
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(OrmmaTheme.accentSoft.opacity(0.65))
        )
    }

    @ViewBuilder
    private func statusPill(for answer: AnswerResult) -> some View {
        switch answer.status {
        case .answered:
            let countText = "\(answer.citations.count) \(answer.citations.count == 1 ? "passage" : "passages") · \(answer.uniqueSourceFileCount) \(answer.uniqueSourceFileCount == 1 ? "file" : "files")"

            if case .localLLM(let modelName) = answer.engine {
                let warned = state.isModelWarned(modelName)
                HStack(spacing: 5) {
                    Image(systemName: warned ? "exclamationmark.triangle" : "checkmark.seal.fill")
                        .font(.caption2)
                    Text(warned ? "Local model (check citations) · \(countText)" : "✓ Verified quote · \(countText)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(warned ? OrmmaTheme.accent : OrmmaTheme.trustGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(warned ? OrmmaTheme.accentSoft : OrmmaTheme.trustGreenSoft))
                .fixedSize(horizontal: true, vertical: false)
            } else if case .appleFoundationModels = answer.engine {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2)
                    Text("✓ Verified quote · \(countText)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(OrmmaTheme.trustGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(OrmmaTheme.trustGreenSoft))
                .fixedSize(horizontal: true, vertical: false)
            } else {
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.caption2)
                    Text("✓ Verified quote · \(countText)")
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                }
                .foregroundStyle(OrmmaTheme.trustGreen)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(OrmmaTheme.trustGreenSoft))
                .fixedSize(horizontal: true, vertical: false)
            }

        case .relevantPassages:
            let countText = "\(answer.citations.count) \(answer.citations.count == 1 ? "passage" : "passages") · \(answer.uniqueSourceFileCount) \(answer.uniqueSourceFileCount == 1 ? "file" : "files")"
            HStack(spacing: 5) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.caption2)
                Text("Relevant passages · \(countText)")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(OrmmaTheme.accent)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(OrmmaTheme.accentSoft))
            .fixedSize(horizontal: true, vertical: false)

        case .notFound:
            HStack(spacing: 5) {
                Image(systemName: "exclamationmark.circle")
                    .font(.caption2)
                Text("No supporting passage found")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
            }
            .foregroundStyle(OrmmaTheme.inkSecondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(OrmmaTheme.subtleSurface))
            .fixedSize(horizontal: true, vertical: false)

        case .emptyLibrary:
            EmptyView()
        }
    }

    /// Default (no-LLM) primary result card: shows the best matching passage directly with the
    /// answering span highlighted in warm amber, eliminating duplicate pasted-sentence answer cards.
    private func bestPassageHeroCard(_ citation: Citation, answer: AnswerResult) -> some View {
        let isSelected = state.selectedCitation?.chunk.id == citation.chunk.id && state.isInspectorVisible

        return VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: fileIcon(for: citation.chunk.documentPath))
                    .resizable()
                    .frame(width: 20, height: 20)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(citation.chunk.documentTitle)
                        .font(.headline)
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                        .lineLimit(2)

                    Text("\(citation.chunk.documentKind.singularName) · \(citation.chunk.locator)")
                        .font(OrmmaTheme.metaLabelFont)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Button {
                        Task { await state.inspectCitation(citation) }
                    } label: {
                        Label(isSelected ? "Inspecting" : "In Context", systemImage: "sidebar.right")
                            .font(.caption.weight(.medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Inspect passage in context (⌘1)")

                    Button {
                        state.openFile(at: citation.chunk.documentPath)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                            .font(.callout)
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Open file (⌘O)")
                    .accessibilityLabel("Open \(citation.chunk.documentTitle)")

                    Button {
                        state.revealInFinder(path: citation.chunk.documentPath)
                    } label: {
                        Image(systemName: "folder")
                            .font(.callout)
                            .frame(width: 28, height: 24)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Reveal in Finder")
                    .accessibilityLabel("Reveal \(citation.chunk.documentTitle) in Finder")
                }
            }

            Divider().opacity(0.5)

            Text(highlightedPassage(fullText: citation.chunk.text, span: citation.quote))
                .font(OrmmaTheme.answerProseFont)
                .lineSpacing(6)
                .foregroundStyle(OrmmaTheme.inkPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Button {
                    showProofDrawer.toggle()
                } label: {
                    Label(showProofDrawer ? "Hide proof" : "Show proof", systemImage: showProofDrawer ? "chevron.up" : "checkmark.shield")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(OrmmaTheme.trustGreen)

                Text("· Press ⌘1 for context")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
                Spacer()
                Text(answer.engine.displayName)
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }

            if showProofDrawer {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Verbatim quote verified in source file")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.trustGreen)
                    Text("“\(citation.quote)”")
                        .font(OrmmaTheme.quoteProseFont)
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                        .textSelection(.enabled)
                    Text("Source: \((citation.chunk.documentPath as NSString).abbreviatingWithTildeInPath) · \(citation.chunk.locator)")
                        .font(OrmmaTheme.metaLabelFont)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .lineLimit(2)
                    Text("Model manifest digest: \(BundledModelIntegrity.currentDigestShort)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(OrmmaTheme.subtleSurface.opacity(0.85)))
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(isSelected ? OrmmaTheme.accent : OrmmaTheme.hairline, lineWidth: isSelected ? 1.5 : 1)
                )
        )
        .contextMenu {
            Button("Inspect Passage") { Task { await state.inspectCitation(citation) } }
            Button("Open File") { state.openFile(at: citation.chunk.documentPath) }
            Button("Reveal in Finder") { state.revealInFinder(path: citation.chunk.documentPath) }
            Button("Copy Quote") { state.copyQuote(citation) }
        }
    }

    private func highlightedPassage(fullText: String, span: String) -> AttributedString {
        var attr = AttributedString(fullText)
        let cleaned = span
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return attr }

        if let range = attr.range(of: cleaned, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[range].backgroundColor = OrmmaTheme.highlightWash
            return attr
        }

        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.count >= 3 {
            let pattern = words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: #"\s+"#)
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: fullText, range: NSRange(fullText.startIndex..<fullText.endIndex, in: fullText)),
               let swiftRange = Range(match.range, in: fullText),
               let lower = AttributedString.Index(swiftRange.lowerBound, within: attr),
               let upper = AttributedString.Index(swiftRange.upperBound, within: attr) {
                attr[lower..<upper].backgroundColor = OrmmaTheme.highlightWash
                return attr
            }
        }
        return attr
    }

    private func groundedAnswerCard(_ answer: AnswerResult) -> some View {
        let footerText: String = {
            if case .localLLM(let modelName) = answer.engine {
                return state.isModelWarned(modelName)
                    ? "Local Model (\(modelName) — small model, check cited passages)"
                    : "Local Model (\(modelName), quote-checked)"
            }
            return answer.engine.displayName
        }()

        return VStack(alignment: .leading, spacing: 12) {
            Text(buildAttributedAnswer(for: answer))
                .font(OrmmaTheme.answerProseFont)
                .lineSpacing(6)
                .foregroundStyle(OrmmaTheme.inkPrimary)
                .textSelection(.enabled)
                .help("Click any citation number to inspect the exact passage")
                .environment(\.openURL, OpenURLAction { url in
                    if url.scheme == "ormma-cite",
                       let host = url.host,
                       let number = Int(host) {
                        state.inspectCitationByNumber(number)
                        return .handled
                    }
                    return .systemAction
                })

            HStack {
                Spacer()
                Text(footerText)
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(OrmmaTheme.hairline, lineWidth: 1)
                )
        )
    }

    private func buildAttributedAnswer(for answer: AnswerResult) -> AttributedString {
        var result = AttributedString()
        for (idx, segment) in answer.segments.enumerated() {
            if idx > 0 {
                result.append(AttributedString(" "))
            }
            var prose = AttributedString(segment.text)
            prose.foregroundColor = OrmmaTheme.inkPrimary
            result.append(prose)

            for citeNum in segment.citationIndices {
                result.append(AttributedString(" "))
                var chip = AttributedString("[\(citeNum)]")
                chip.font = .caption.monospacedDigit().weight(.semibold)
                chip.foregroundColor = OrmmaTheme.accent
                chip.backgroundColor = OrmmaTheme.accentSoft
                chip.link = URL(string: "ormma-cite://\(citeNum)")
                result.append(chip)
            }
        }
        return result
    }

    private func citedSourcesSection(_ answer: AnswerResult, heading: String, citations: [Citation]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(heading)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(OrmmaTheme.inkTertiary)
                Spacer()
                let maxShortcut = min(5, answer.citations.count)
                Text(maxShortcut <= 1 ? "Press ⌘1 to inspect" : "Press ⌘1–⌘\(maxShortcut) or ⌘↑/⌘↓ to inspect")
                    .font(.caption)
                    .foregroundStyle(OrmmaTheme.inkTertiary)
            }

            VStack(spacing: 10) {
                ForEach(citations) { citation in
                    CitationCardView(
                        citation: citation,
                        isSelected: state.selectedCitation?.chunk.id == citation.chunk.id && state.isInspectorVisible,
                        onInspect: {
                            Task { await state.inspectCitation(citation) }
                        },
                        onOpenFile: {
                            state.openFile(at: citation.chunk.documentPath)
                        },
                        onReveal: {
                            state.revealInFinder(path: citation.chunk.documentPath)
                        }
                    )
                }
            }
        }
    }

    private func honestAbstentionCard(_ answer: AnswerResult) -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    Image(systemName: "text.magnifyingglass")
                        .font(.title3)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .frame(width: 34, height: 34)
                        .background(RoundedRectangle(cornerRadius: 8).fill(OrmmaTheme.subtleSurface))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("I couldn't find that in your library.")
                            .font(.system(.headline, design: .serif))
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                        Text("Ormma won't guess when your files don't support an answer.")
                            .font(.callout)
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                    }
                }

                let folderPhrase = "\(state.stats.folderCount) \(state.stats.folderCount == 1 ? "folder" : "folders")"
                let unreadablePart = state.unreadableCoverageSummary.map { " · \($0)" } ?? ""
                Text("Searched \(answer.searchedDocumentCount) \(answer.searchedDocumentCount == 1 ? "file" : "files") across \(folderPhrase) (\(answer.searchedChunkCount) passages)\(unreadablePart).")
                    .font(.callout)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 10) {
                    Button {
                        state.addFolderViaPanel()
                    } label: {
                        Label("Add Another Folder…", systemImage: "folder.badge.plus")
                    }
                    .buttonStyle(.bordered)

                    if state.unreadableCoverageSummary != nil {
                        Button {
                            state.showLibraryFilesSheet = true
                        } label: {
                            Label("View Index Health…", systemImage: "list.bullet.rectangle")
                        }
                        .buttonStyle(.bordered)
                    }

                    if state.selectedFolderId != nil || state.selectedKind != nil || !state.focusedDocuments.isEmpty {
                        Button("Clear Filters & Retry") {
                            Task { await state.clearFiltersAndRetry(question: answer.question) }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(OrmmaTheme.accent)
                    }
                }
                .padding(.top, 2)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .fill(OrmmaTheme.cardBackground)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(OrmmaTheme.hairline, lineWidth: 1)
                    )
            )

            if !answer.weakMatches.isEmpty {
                DisclosureGroup(isExpanded: $showWeakMatches) {
                    VStack(spacing: 8) {
                        ForEach(answer.weakMatches) { hit in
                            let preview = AnswerEngine.bestPreviewSentence(
                                from: hit.chunk.text,
                                question: answer.question
                            )
                            Button {
                                Task { await state.inspectWeakHit(hit) }
                            } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(alignment: .firstTextBaseline) {
                                        Text(hit.chunk.documentTitle)
                                            .font(.callout.weight(.medium))
                                            .foregroundStyle(OrmmaTheme.inkPrimary)
                                            .lineLimit(1)
                                        Spacer()
                                        Text("Unverified")
                                            .font(.caption)
                                            .foregroundStyle(OrmmaTheme.inkTertiary)
                                    }
                                    Text(hit.chunk.locator)
                                        .font(OrmmaTheme.metaLabelFont)
                                        .foregroundStyle(OrmmaTheme.inkTertiary)
                                        .lineLimit(1)
                                    Text(preview)
                                        .font(OrmmaTheme.quoteProseFont)
                                        .foregroundStyle(OrmmaTheme.inkSecondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(OrmmaTheme.subtleSurface.opacity(0.75))
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 8)
                } label: {
                    Text("Closest partial mentions (unverified · \(answer.weakMatches.count))")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                .padding(.horizontal, 4)
            }
        }
    }

    // MARK: - Search Composer

    private func composerField(placeholder: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.callout.weight(.medium))
                .foregroundStyle(OrmmaTheme.inkTertiary)
                .accessibilityHidden(true)

            TextField(placeholder, text: $state.questionDraft)
                .textFieldStyle(.plain)
                .font(.body)
                .foregroundStyle(OrmmaTheme.inkPrimary)
                .focused($isComposerFocused)
                .accessibilityLabel("Ask a question")
                .onSubmit {
                    Task { await state.ask() }
                }

            if !state.questionDraft.isEmpty {
                Button {
                    state.questionDraft = ""
                    isComposerFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear question")
            }

            if state.selectedFolderId != nil || state.selectedKind != nil {
                HStack(spacing: 4) {
                    Text(state.activeScopeLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(OrmmaTheme.accent)
                        .lineLimit(1)
                    Button {
                        state.selectedFolderId = nil
                        state.selectedKind = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(OrmmaTheme.accent.opacity(0.8))
                    }
                    .buttonStyle(.plain)
                    .help("Clear scope filter and search all files")
                    .accessibilityLabel("Clear scope filter")
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill(OrmmaTheme.accentSoft))
            }

            let isEmpty = state.questionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            Button {
                Task { await state.ask() }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isEmpty ? OrmmaTheme.inkTertiary : OrmmaTheme.accentForeground)
                    .frame(width: 26, height: 26)
                    .background(
                        Circle().fill(isEmpty ? OrmmaTheme.subtleSurface : OrmmaTheme.accent)
                    )
            }
            .buttonStyle(.plain)
            .disabled(isEmpty || state.isSearching)
            .accessibilityLabel("Ask Ormma")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 11)
                        .strokeBorder(
                            isComposerFocused ? OrmmaTheme.accent.opacity(0.75) : OrmmaTheme.hairline,
                            lineWidth: isComposerFocused ? 1.5 : 1
                        )
                )
        )
    }

    private func fileIcon(for path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 20, height: 20)
        return icon
    }
}

private struct CitationCardView: View {
    let citation: Citation
    let isSelected: Bool
    let onInspect: () -> Void
    let onOpenFile: () -> Void
    let onReveal: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Button(action: onInspect) {
                HStack(alignment: .top, spacing: 12) {
                    Text("\(citation.index)")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(isSelected ? OrmmaTheme.accentForeground : OrmmaTheme.accent)
                        .frame(width: 24, height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6)
                                .fill(isSelected ? OrmmaTheme.accent : OrmmaTheme.accentSoft)
                        )
                        .padding(.top, 1)

                    VStack(alignment: .leading, spacing: 5) {
                        // Line 1: icon + full document title (prevents aggressive truncation when inspector is open)
                        HStack(spacing: 6) {
                            Image(nsImage: fileIcon(for: citation.chunk.documentPath))
                                .resizable()
                                .frame(width: 15, height: 15)
                                .accessibilityHidden(true)

                            Text(citation.chunk.documentTitle)
                                .font(.callout.weight(.semibold))
                                .foregroundStyle(OrmmaTheme.inkPrimary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }

                        // Line 2: locator metadata in system font with tabular digits
                        Text(citation.chunk.locator)
                            .font(OrmmaTheme.metaLabelFont)
                            .foregroundStyle(OrmmaTheme.accent)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Text("“\(citation.quote)”")
                            .font(OrmmaTheme.quoteProseFont)
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                            .lineSpacing(3)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Inspect citation \(citation.index): \(citation.chunk.documentTitle), \(citation.chunk.locator)")

            // Comfortable >= 28x28 pt click targets, always visible.
            HStack(spacing: 6) {
                Button(action: onOpenFile) {
                    Image(systemName: "arrow.up.forward.app")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 6).fill(OrmmaTheme.subtleSurface))
                }
                .buttonStyle(.plain)
                .help("Open file")
                .accessibilityLabel("Open \(citation.chunk.documentTitle)")

                Button(action: onReveal) {
                    Image(systemName: "folder")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .frame(width: 28, height: 28)
                        .background(RoundedRectangle(cornerRadius: 6).fill(OrmmaTheme.subtleSurface))
                }
                .buttonStyle(.plain)
                .help("Reveal in Finder")
                .accessibilityLabel("Reveal \(citation.chunk.documentTitle) in Finder")
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(OrmmaTheme.cardBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(
                            isSelected ? OrmmaTheme.accent : (isHovered ? OrmmaTheme.accent.opacity(0.45) : OrmmaTheme.hairline),
                            lineWidth: isSelected ? 1.5 : 0.85
                        )
                )
        )
        .contextMenu {
            Button("Inspect Passage", action: onInspect)
            Button("Open File", action: onOpenFile)
            Button("Reveal in Finder", action: onReveal)
        }
        .onHover { isHovered = $0 }
    }

    private func fileIcon(for path: String) -> NSImage {
        let icon = NSWorkspace.shared.icon(forFile: path)
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}
