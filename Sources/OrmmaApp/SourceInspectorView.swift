import AppKit
import OrmmaCore
import PDFKit
import SwiftUI

struct SourceInspectorView: View {
    @Bindable var state: OrmmaAppState

    var body: some View {
        VStack(spacing: 0) {
            if let citation = state.selectedCitation {
                inspectorHeader(for: citation)
                Divider().opacity(0.6)
                inspectorBody(for: citation)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.title)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                        .accessibilityHidden(true)
                    Text("Source Inspector")
                        .font(.headline)
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                    Text("Select a citation to inspect its exact passage in context.")
                        .font(.callout)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(OrmmaTheme.cardBackground)
            }
        }
        .background(OrmmaTheme.cardBackground)
    }

    private func inspectorHeader(for citation: Citation) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: citation.chunk.documentPath))
                    .resizable()
                    .frame(width: 24, height: 24)
                    .padding(.top, 2)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        if citation.index > 0 {
                            Text("[\(citation.index)]")
                                .font(.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(OrmmaTheme.accent)
                        }
                        Text(citation.chunk.documentTitle)
                            .font(.headline)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .lineLimit(2)
                    }

                    HStack(spacing: 6) {
                        Text(citation.chunk.documentKind.singularName)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(OrmmaTheme.inkSecondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(OrmmaTheme.subtleSurface))

                        Text(citation.chunk.locator)
                            .font(OrmmaTheme.metaLabelFont)
                            .foregroundStyle(OrmmaTheme.accent)
                            .lineLimit(1)
                    }
                }

                Spacer()

                Button {
                    state.isInspectorVisible = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(OrmmaTheme.subtleSurface))
                }
                .buttonStyle(.plain)
                .help("Hide Inspector (⌘I)")
                .accessibilityLabel("Hide Source Inspector")
            }

            HStack(spacing: 8) {
                Button {
                    state.openFile(at: citation.chunk.documentPath)
                } label: {
                    Label("Open File", systemImage: "arrow.up.forward.app")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open in default Mac app (⌘O)")

                Button {
                    state.revealInFinder(path: citation.chunk.documentPath)
                } label: {
                    Label("Finder", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    state.copyQuote(citation)
                } label: {
                    Label("Copy Quote", systemImage: "quote.opening")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()
            }

            Text(abbreviatePath(citation.chunk.documentPath))
                .font(OrmmaTheme.metaLabelFont)
                .foregroundStyle(OrmmaTheme.inkTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
        .padding(14)
    }

    @ViewBuilder
    private func inspectorBody(for citation: Citation) -> some View {
        if citation.chunk.documentKind == .pdf,
           FileManager.default.fileExists(atPath: citation.chunk.documentPath) {
            AsyncPDFInspectorView(
                fileURL: URL(fileURLWithPath: citation.chunk.documentPath),
                pageNumber: citation.chunk.pageNumber ?? 1,
                highlightQuote: citation.quote
            )
            .id("\(citation.chunk.documentPath)#\(citation.chunk.id)")
        } else if citation.chunk.documentKind == .image,
                  FileManager.default.fileExists(atPath: citation.chunk.documentPath),
                  let nsImage = NSImage(contentsOfFile: citation.chunk.documentPath) {
            VStack(spacing: 0) {
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 220)
                    .padding(12)
                    .frame(maxWidth: .infinity)
                    .background(OrmmaTheme.subtleSurface)
                Divider().opacity(0.6)
                TextPassageInspectorView(
                    citation: citation,
                    context: state.passageContext
                )
            }
            .id(citation.chunk.id)
        } else {
            TextPassageInspectorView(
                citation: citation,
                context: state.passageContext
            )
            .id(citation.chunk.id)
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home) {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}

private struct SendablePDFPayload: @unchecked Sendable {
    let document: PDFDocument?
    let highlightRange: NSRange?
}

/// Loads PDFDocument and searches ONLY the cited page off the main thread so large (800+ page) PDFs never block UI.
private struct AsyncPDFInspectorView: View {
    let fileURL: URL
    let pageNumber: Int
    let highlightQuote: String

    @State private var loadedDoc: PDFDocument?
    @State private var highlightRange: NSRange?
    @State private var isLoading = true

    var body: some View {
        Group {
            if let doc = loadedDoc {
                PDFKitInspectorView(
                    document: doc,
                    pageNumber: pageNumber,
                    highlightRange: highlightRange
                )
            } else if isLoading {
                VStack(spacing: 8) {
                    ProgressView()
                    Text("Opening Page \(pageNumber)…")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkSecondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Could not open PDF preview.")
                    .font(.callout)
                    .foregroundStyle(OrmmaTheme.inkSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(fileURL.path)#\(pageNumber)#\(highlightQuote.prefix(40))") {
            isLoading = true
            let url = fileURL
            let targetPage = pageNumber
            let quote = highlightQuote

            let result = await Task.detached(priority: .userInitiated) { () -> SendablePDFPayload in
                guard let doc = PDFDocument(url: url), doc.pageCount > 0 else {
                    return SendablePDFPayload(document: nil, highlightRange: nil)
                }
                let clamped = max(0, min(doc.pageCount - 1, targetPage - 1))
                guard let page = doc.page(at: clamped), let pageText = page.string else {
                    return SendablePDFPayload(document: doc, highlightRange: nil)
                }
                let foundRange = Self.findBestRangeOnPage(quote: quote, pageText: pageText)
                return SendablePDFPayload(document: doc, highlightRange: foundRange)
            }.value

            guard !Task.isCancelled else { return }
            self.loadedDoc = result.document
            self.highlightRange = result.highlightRange
            self.isLoading = false
        }
    }

    nonisolated private static func findBestRangeOnPage(quote: String, pageText: String) -> NSRange? {
        let nsPage = pageText as NSString
        let cleaned = quote
            .replacingOccurrences(of: "…", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count >= 8 else { return nil }

        // 1. Exact full quote match on the cited page
        let full = nsPage.range(of: cleaned, options: [.caseInsensitive, .diacriticInsensitive])
        if full.location != NSNotFound { return full }

        // 2. Flexible whitespace regex over first 10 words (handles PDF line wraps inside a sentence!)
        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        for take in [min(12, words.count), min(7, words.count), min(4, words.count)] where take >= 3 {
            let pattern = words.prefix(take)
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: #"\s+"#)
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: pageText, range: NSRange(location: 0, length: nsPage.length)) {
                return match.range
            }
        }
        return nil
    }
}

private struct PDFKitInspectorView: NSViewRepresentable {
    let document: PDFDocument
    let pageNumber: Int
    let highlightRange: NSRange?

    func makeNSView(context: Context) -> PDFView {
        let pdfView = PDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = NSColor.controlBackgroundColor
        applySelection(pdfView)
        return pdfView
    }

    func updateNSView(_ pdfView: PDFView, context: Context) {
        applySelection(pdfView)
    }

    private func applySelection(_ pdfView: PDFView) {
        if pdfView.document !== document {
            pdfView.document = document
        }
        guard document.pageCount > 0 else { return }
        let clampedIndex = max(0, min(document.pageCount - 1, pageNumber - 1))
        guard let page = document.page(at: clampedIndex) else { return }

        pdfView.go(to: page)

        if let range = highlightRange, let selection = page.selection(for: range) {
            selection.color = NSColor(calibratedRed: 0.96, green: 0.78, blue: 0.34, alpha: 0.55)
            pdfView.highlightedSelections = [selection]
            pdfView.setCurrentSelection(selection, animate: false)
            pdfView.go(to: selection)
        } else {
            pdfView.highlightedSelections = nil
        }
    }
}

/// Full-context passage reader highlighting the complete matched passage in warm amber.
private struct TextPassageInspectorView: View {
    let citation: Citation
    let context: PassageContext?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let author = context?.documentAuthor, !author.isEmpty {
                        metadataRow(label: "From", value: author)
                    }
                    if let sourceURL = context?.documentSourceURL, !sourceURL.isEmpty {
                        metadataRow(label: "Saved from", value: sourceURL)
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cited passage")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(OrmmaTheme.accent)
                        Text(citation.quote)
                            .font(OrmmaTheme.readerProseFont)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                    }
                    .padding(13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(OrmmaTheme.highlightWash)
                            .overlay(
                                RoundedRectangle(cornerRadius: 9)
                                    .strokeBorder(OrmmaTheme.accent.opacity(0.35), lineWidth: 0.8)
                            )
                    )

                    Divider().opacity(0.5)

                    Text("In context")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.inkTertiary)

                    let passages = context?.surroundingChunks ?? [citation.chunk]
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(passages) { chunk in
                            let isTarget = chunk.id == citation.chunk.id
                            VStack(alignment: .leading, spacing: 4) {
                                Text(chunk.locator)
                                    .font(OrmmaTheme.metaLabelFont)
                                    .foregroundStyle(isTarget ? OrmmaTheme.accent : OrmmaTheme.inkTertiary)

                                Text(highlightedPassageText(chunk: chunk, isTarget: isTarget))
                                    .font(OrmmaTheme.readerProseFont)
                                    .lineSpacing(5)
                                    .foregroundStyle(isTarget ? OrmmaTheme.inkPrimary : OrmmaTheme.inkSecondary)
                                    .textSelection(.enabled)
                            }
                            .padding(isTarget ? 12 : 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(isTarget ? OrmmaTheme.accentSoft.opacity(0.75) : .clear)
                            )
                            .overlay(alignment: .leading) {
                                if isTarget {
                                    RoundedRectangle(cornerRadius: 2)
                                        .fill(OrmmaTheme.accent)
                                        .frame(width: 3)
                                        .padding(.vertical, 4)
                                }
                            }
                            .id(chunk.id)
                        }
                    }
                }
                .padding(16)
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                    proxy.scrollTo(citation.chunk.id, anchor: .center)
                }
            }
        }
    }

    private func metadataRow(label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(OrmmaTheme.inkTertiary)
            Text(value)
                .font(.caption)
                .foregroundStyle(OrmmaTheme.inkSecondary)
                .lineLimit(2)
                .textSelection(.enabled)
        }
    }

    /// Highlights the full verbatim quote (even across line breaks), not just an arbitrary 70-character prefix.
    private func highlightedPassageText(chunk: ChunkRecord, isTarget: Bool) -> AttributedString {
        var attr = AttributedString(chunk.text)
        guard isTarget else { return attr }

        let anchor = citation.quote.replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !anchor.isEmpty else { return attr }

        // 1. Direct full match
        if let range = attr.range(of: anchor, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[range].backgroundColor = OrmmaTheme.highlightWash
            return attr
        }

        // 2. Flexible whitespace regex matching full quote across newlines / normalized spaces
        let words = anchor.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        if words.count >= 3 {
            let pattern = words.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: #"\s+"#)
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: chunk.text, range: NSRange(chunk.text.startIndex..<chunk.text.endIndex, in: chunk.text)),
               let swiftRange = Range(match.range, in: chunk.text),
               let lower = AttributedString.Index(swiftRange.lowerBound, within: attr),
               let upper = AttributedString.Index(swiftRange.upperBound, within: attr) {
                attr[lower..<upper].backgroundColor = OrmmaTheme.highlightWash
                return attr
            }
        }

        // 3. Fallback: match first sentence of the quote
        if let firstSentence = anchor.components(separatedBy: ". ").first, firstSentence.count >= 12,
           let range = attr.range(of: firstSentence, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[range].backgroundColor = OrmmaTheme.highlightWash
        }
        return attr
    }
}
