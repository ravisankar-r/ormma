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
        } else if citation.chunk.documentKind == .spreadsheet {
            SpreadsheetPassageInspectorView(
                citation: citation,
                context: state.passageContext
            )
            .id(citation.chunk.id)
        } else if citation.chunk.documentKind == .email {
            EmailPassageInspectorView(
                citation: citation,
                context: state.passageContext
            )
            .id(citation.chunk.id)
        } else if citation.chunk.documentKind == .note {
            MarkdownPassageInspectorView(
                citation: citation,
                context: state.passageContext
            )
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

// MARK: - P2-15: Rich Spreadsheet Table Inspector

private struct ParsedSpreadsheetRow: Identifiable {
    let id: String
    let rowLabel: String
    let cells: [String]
    let rawLine: String
    let isCited: Bool
}

private struct SpreadsheetPassageInspectorView: View {
    let citation: Citation
    let context: PassageContext?

    private var parsedTable: (headers: [String], rows: [ParsedSpreadsheetRow])? {
        let passages = context?.surroundingChunks ?? [citation.chunk]
        let combined = passages.map(\.text).joined(separator: "\n")
        let lines = combined.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        var headers: [String] = []
        var rows: [ParsedSpreadsheetRow] = []
        let quoteNorm = citation.quote.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let targetText = citation.chunk.text.lowercased()

        for (idx, line) in lines.enumerated() {
            if line.hasPrefix("Columns:") {
                let cols = line.dropFirst("Columns:".count)
                    .split(separator: "|")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if !cols.isEmpty && headers.isEmpty {
                    headers = cols
                }
                continue
            }
            if line.hasPrefix("Row "), let dashRange = line.range(of: " — ") ?? line.range(of: " - ") {
                let rowLabel = String(line[..<dashRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                let body = String(line[dashRange.upperBound...])
                let pairs = body.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                var rowHeaders: [String] = []
                var values: [String] = []
                for pair in pairs {
                    if let colonIdx = pair.firstIndex(of: ":") {
                        let k = String(pair[..<colonIdx]).trimmingCharacters(in: .whitespaces)
                        let v = String(pair[pair.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                        rowHeaders.append(k)
                        values.append(v)
                    } else {
                        values.append(pair)
                    }
                }
                if headers.isEmpty && !rowHeaders.isEmpty {
                    headers = rowHeaders
                }
                let lowerLine = line.lowercased()
                let isCited = (!quoteNorm.isEmpty && (lowerLine.contains(quoteNorm) || quoteNorm.contains(lowerLine)))
                    || (!quoteNorm.isEmpty && quoteNorm.count >= 12 && lowerLine.contains(String(quoteNorm.prefix(32))))
                    || (rows.isEmpty && targetText.contains(lowerLine))
                rows.append(ParsedSpreadsheetRow(
                    id: "\(idx)-\(rowLabel)",
                    rowLabel: rowLabel,
                    cells: values,
                    rawLine: line,
                    isCited: isCited
                ))
            }
        }
        guard !headers.isEmpty, !rows.isEmpty else { return nil }
        return (headers, rows)
    }

    var body: some View {
        if let table = parsedTable {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cited row")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(OrmmaTheme.accent)
                        Text(citation.quote)
                            .font(.callout)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9)
                            .fill(OrmmaTheme.highlightWash)
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(OrmmaTheme.accent.opacity(0.35), lineWidth: 0.8))
                    )

                    Text("Table preview (\(table.rows.count) \(table.rows.count == 1 ? "row" : "rows"))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.inkTertiary)

                    ScrollView(.horizontal, showsIndicators: true) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack(spacing: 0) {
                                Text("#")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(OrmmaTheme.inkSecondary)
                                    .frame(width: 62, alignment: .leading)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 7)
                                ForEach(Array(table.headers.enumerated()), id: \.offset) { _, col in
                                    Text(col)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(OrmmaTheme.inkPrimary)
                                        .frame(minWidth: 108, maxWidth: 160, alignment: .leading)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 7)
                                }
                            }
                            .background(OrmmaTheme.subtleSurface)

                            Divider().opacity(0.6)

                            ForEach(Array(table.rows.enumerated()), id: \.element.id) { idx, row in
                                HStack(spacing: 0) {
                                    Text(row.rowLabel)
                                        .font(.caption.monospacedDigit().weight(row.isCited ? .bold : .regular))
                                        .foregroundStyle(row.isCited ? OrmmaTheme.accent : OrmmaTheme.inkTertiary)
                                        .frame(width: 62, alignment: .leading)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 6)

                                    ForEach(0..<table.headers.count, id: \.self) { cIdx in
                                        let val = cIdx < row.cells.count ? row.cells[cIdx] : ""
                                        Text(val)
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(OrmmaTheme.inkPrimary)
                                            .lineLimit(3)
                                            .frame(minWidth: 108, maxWidth: 160, alignment: .leading)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 6)
                                            .textSelection(.enabled)
                                    }
                                }
                                .background(
                                    row.isCited
                                        ? OrmmaTheme.highlightWash
                                        : (idx % 2 == 1 ? OrmmaTheme.subtleSurface.opacity(0.45) : Color.clear)
                                )
                                Divider().opacity(0.35)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(OrmmaTheme.hairline, lineWidth: 0.8))
                    }
                }
                .padding(16)
            }
        } else {
            TextPassageInspectorView(citation: citation, context: context)
        }
    }
}

// MARK: - P2-15: Rich Email Inspector

private struct EmailPassageInspectorView: View {
    let citation: Citation
    let context: PassageContext?

    private var emailHeaders: (from: String?, to: String?, date: String?, subject: String?) {
        var from = context?.documentAuthor
        var to: String?
        var date: String?
        var subject = context?.documentSubject ?? citation.chunk.documentTitle

        let sourceText = (context?.surroundingChunks.first?.text ?? citation.chunk.text)
        for rawLine in sourceText.components(separatedBy: .newlines).prefix(10) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("from:") && (from == nil || from!.isEmpty) {
                from = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("to:") && to == nil {
                to = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("date:") && date == nil {
                date = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("subject:") {
                let s = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                if !s.isEmpty { subject = s }
            }
        }
        return (from, to, date, subject)
    }

    var body: some View {
        let headers = emailHeaders
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    let initial = String((headers.from ?? headers.subject ?? "M").trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
                    Text(initial.isEmpty ? "M" : initial)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.accent)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(OrmmaTheme.accentSoft))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(headers.subject ?? citation.chunk.documentTitle)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .lineLimit(2)
                        if let from = headers.from, !from.isEmpty {
                            Text("From: \(from)")
                                .font(.caption)
                                .foregroundStyle(OrmmaTheme.inkSecondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                }
                if let to = headers.to, !to.isEmpty {
                    Text("To: \(to)")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                        .lineLimit(1)
                }
                if let date = headers.date, !date.isEmpty {
                    Text("Date: \(date)")
                        .font(.caption)
                        .foregroundStyle(OrmmaTheme.inkTertiary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(OrmmaTheme.subtleSurface.opacity(0.7))

            Divider().opacity(0.6)

            TextPassageInspectorView(citation: citation, context: context)
        }
    }
}

// MARK: - P2-15: Rich Markdown Inspector

private struct MarkdownPassageInspectorView: View {
    let citation: Citation
    let context: PassageContext?

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Cited passage")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(OrmmaTheme.accent)
                        Text(renderedInlineMarkdown(citation.quote))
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
                            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(OrmmaTheme.accent.opacity(0.35), lineWidth: 0.8))
                    )

                    Divider().opacity(0.5)

                    Text("In context")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(OrmmaTheme.inkTertiary)

                    let passages = context?.surroundingChunks ?? [citation.chunk]
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(passages) { chunk in
                            let isTarget = chunk.id == citation.chunk.id
                            VStack(alignment: .leading, spacing: 6) {
                                Text(chunk.locator)
                                    .font(OrmmaTheme.metaLabelFont)
                                    .foregroundStyle(isTarget ? OrmmaTheme.accent : OrmmaTheme.inkTertiary)

                                renderedMarkdownBlocks(chunk.text, highlightQuote: isTarget ? citation.quote : nil)
                            }
                            .padding(isTarget ? 12 : 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(isTarget ? OrmmaTheme.accentSoft.opacity(0.65) : .clear)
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

    @ViewBuilder
    private func renderedMarkdownBlocks(_ text: String, highlightQuote: String?) -> some View {
        let lines = text.components(separatedBy: .newlines)
        let blocks = parseBlocks(lines)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .heading(let level, let content):
                    Text(renderedInlineMarkdown(content))
                        .font(level <= 1 ? .headline : (level == 2 ? .subheadline.weight(.semibold) : .callout.weight(.semibold)))
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                        .textSelection(.enabled)
                case .code(let content):
                    Text(content)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 6).fill(OrmmaTheme.subtleSurface))
                        .textSelection(.enabled)
                case .bullet(let content):
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•")
                            .foregroundStyle(OrmmaTheme.accent)
                        Text(styledTextWithHighlight(content, highlightQuote: highlightQuote))
                            .font(OrmmaTheme.readerProseFont)
                            .lineSpacing(4)
                            .foregroundStyle(OrmmaTheme.inkPrimary)
                            .textSelection(.enabled)
                    }
                case .paragraph(let content):
                    Text(styledTextWithHighlight(content, highlightQuote: highlightQuote))
                        .font(OrmmaTheme.readerProseFont)
                        .lineSpacing(4)
                        .foregroundStyle(OrmmaTheme.inkPrimary)
                        .textSelection(.enabled)
                }
            }
        }
    }

    private enum MDBlock {
        case heading(Int, String)
        case code(String)
        case bullet(String)
        case paragraph(String)
    }

    private func parseBlocks(_ lines: [String]) -> [MDBlock] {
        var result: [MDBlock] = []
        var inCode = false
        var codeBuffer: [String] = []
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                if inCode {
                    result.append(.code(codeBuffer.joined(separator: "\n")))
                    codeBuffer.removeAll()
                    inCode = false
                } else {
                    inCode = true
                }
                continue
            }
            if inCode {
                codeBuffer.append(line)
                continue
            }
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("### ") {
                result.append(.heading(3, String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                result.append(.heading(2, String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                result.append(.heading(1, String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                result.append(.bullet(String(trimmed.dropFirst(2))))
            } else {
                result.append(.paragraph(trimmed))
            }
        }
        if !codeBuffer.isEmpty {
            result.append(.code(codeBuffer.joined(separator: "\n")))
        }
        return result
    }

    private func renderedInlineMarkdown(_ raw: String) -> AttributedString {
        (try? AttributedString(
            markdown: raw,
            options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(raw)
    }

    private func styledTextWithHighlight(_ raw: String, highlightQuote: String?) -> AttributedString {
        var attr = renderedInlineMarkdown(raw)
        guard let q = highlightQuote else { return attr }
        let anchor = q.replacingOccurrences(of: "…", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard anchor.count >= 8 else { return attr }
        if let r = attr.range(of: anchor, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[r].backgroundColor = OrmmaTheme.highlightWash
        } else if let firstSentence = anchor.components(separatedBy: ". ").first,
                  firstSentence.count >= 12,
                  let r = attr.range(of: firstSentence, options: [.caseInsensitive, .diacriticInsensitive]) {
            attr[r].backgroundColor = OrmmaTheme.highlightWash
        }
        return attr
    }
}
