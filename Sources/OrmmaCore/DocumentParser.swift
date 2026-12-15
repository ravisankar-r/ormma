import AppKit
import COrmmaObjCBridge
import CoreFoundation
import CoreML
import CryptoKit
import Foundation
import ImageIO
import PDFKit
import Vision

public struct ParsedFileResult: Sendable {
    public let document: ParsedDocumentInput
    public let chunks: [ParsedChunkInput]
    public let wasTruncated: Bool

    public init(document: ParsedDocumentInput, chunks: [ParsedChunkInput], wasTruncated: Bool = false) {
        self.document = document
        self.chunks = chunks
        self.wasTruncated = wasTruncated
    }
}

public struct XPCParseSkipEnvelope: Codable, Sendable {
    public let statusRaw: String
    public let reason: String

    public init(statusRaw: String, reason: String) {
        self.statusRaw = statusRaw
        self.reason = reason
    }
}

public struct XPCParsedChunkEnvelope: Codable, Sendable {
    public let chunkIndex: Int
    public let text: String
    public let locator: String
    public let pageNumber: Int?
    public let lineStart: Int?
    public let lineEnd: Int?
    public let charOffset: Int
    public let charLength: Int
    public let heading: String?
}

public struct XPCParsedDocumentEnvelope: Codable, Sendable {
    public let title: String
    public let kindRaw: String
    public let contentHash: String
    public let modifiedAt: Date
    public let fileSize: Int64
    public let author: String?
    public let subject: String?
    public let sourceURL: String?
    public let pageCount: Int?
    public let fullText: String
    public let chunks: [XPCParsedChunkEnvelope]
    public let wasTruncated: Bool
}

@objc public protocol OrmmaParserXPCProtocol {
    func parseFileHandle(
        _ handle: FileHandle,
        fileName: String,
        fileExtension: String,
        fileSize: Int64,
        modifiedAtTimestamp: Double,
        reply: @escaping (Data?, String?) -> Void
    )
}

public enum ParseOutcome: Sendable {
    case parsed(ParsedFileResult)
    case skipped(status: IndexedFileStatusKind, reason: String)
}

public enum XPCParseOutcome: Sendable {
    case parsed(XPCParsedDocumentEnvelope)
    case skipped(status: IndexedFileStatusKind, reason: String)
}

public enum DocumentParser {
    public static let parserVersion = "7"
    public static let chunkerVersion = "7"
    public static let maxExtractedCharacters = 1_500_000
    public static let maxPassagesPerFile = 1_200
    /// Hard per-file parse wall-clock budget (leaves ample headroom inside SPEC-07's 30 s total per-file ceiling).
    public static let maxParseDurationSeconds: TimeInterval = 18.0
    public static let maxArchiveUncompressedBytes: UInt64 = 25 * 1024 * 1024
    private static let maxChunkWords = 180
    private static let overlapWords = 30

    /// Sandboxed XPC helper entry point: parses ONLY from an already-opened read-only `FileHandle`
    /// completely in memory — ZERO plaintext temporary files ever written to disk (S2, SEC-04).
    public static func parseFileHandleInSandbox(
        handle: FileHandle,
        fileName: String,
        fileExtension: String,
        fileSize: Int64,
        modifiedAt: Date
    ) async -> XPCParseOutcome {
        let safeName = URL(fileURLWithPath: fileName).lastPathComponent
        let virtualName = safeName.isEmpty ? "input.\(fileExtension)" : safeName
        let virtualURL = URL(fileURLWithPath: "/in-memory/\(virtualName)")
        let rawData = handle.readDataToEndOfFile()
        let outcome = parseInMemory(
            url: virtualURL,
            ext: fileExtension.lowercased(),
            rawData: rawData,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            embedder: .shared,
            computeEmbeddings: false
        )
        switch outcome {
        case .parsed(let res):
            let env = XPCParsedDocumentEnvelope(
                title: res.document.title,
                kindRaw: res.document.kind.rawValue,
                contentHash: res.document.contentHash,
                modifiedAt: modifiedAt,
                fileSize: fileSize,
                author: res.document.author,
                subject: res.document.subject,
                sourceURL: res.document.sourceURL,
                pageCount: res.document.pageCount,
                fullText: res.document.fullText,
                chunks: res.chunks.map {
                    XPCParsedChunkEnvelope(
                        chunkIndex: $0.chunkIndex, text: $0.text, locator: $0.locator,
                        pageNumber: $0.pageNumber, lineStart: $0.lineStart, lineEnd: $0.lineEnd,
                        charOffset: $0.charOffset, charLength: $0.charLength, heading: $0.heading
                    )
                },
                wasTruncated: res.wasTruncated
            )
            return .parsed(env)
        case .skipped(let status, let reason):
            return .skipped(status: status, reason: reason)
        }
    }

    /// True when the bundled sandboxed `OrmmaParser.xpc` service is present inside the running `.app` bundle.
    private static var hasBundledParserXPC: Bool {
        guard let bundleURL = Bundle.main.bundleURL as URL? else { return false }
        let xpcPath = bundleURL.appendingPathComponent("Contents/XPCServices/OrmmaParser.xpc").path
        return FileManager.default.fileExists(atPath: xpcPath)
    }

    public static func parse(
        url: URL,
        embedder: OnDeviceEmbedder = .shared,
        computeEmbeddings: Bool = true
    ) async -> ParsedFileResult? {
        switch await parseWithOutcome(url: url, embedder: embedder, computeEmbeddings: computeEmbeddings) {
        case .parsed(let result): return result
        case .skipped: return nil
        }
    }

    public static func parseWithOutcome(
        url: URL,
        embedder: OnDeviceEmbedder = .shared,
        computeEmbeddings: Bool = true,
        useXPC: Bool = true
    ) async -> ParseOutcome {
        let ext = url.pathExtension.lowercased()
        guard SourceKind.from(fileExtension: ext) != nil else {
            if SourceKind.isAudioExtension(ext) {
                return .skipped(status: .skippedUnsupported, reason: "Audio transcription is not enabled in this build")
            }
            return .skipped(status: .skippedUnsupported, reason: "Unsupported file format (.\(ext))")
        }

        // Route untrusted formats (PDF, HTML, webarchive, docx, rtf, rtfd, eml) through sandboxed OrmmaParser.xpc when bundled (SEC-04, P0-1).
        // Fail closed: NEVER fall back to unsandboxed in-process parsing if XPC crashes or fails.
        if useXPC && hasBundledParserXPC {
            return await parseViaSandboxedXPC(url: url, ext: ext, embedder: embedder, computeEmbeddings: computeEmbeddings)
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path) else {
            return .skipped(status: .failed, reason: "Unable to read file attributes")
        }
        let modifiedAt = (attrs[.modificationDate] as? Date) ?? Date()
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        let rawData: Data
        if ext == "rtfd" {
            let inner = url.appendingPathComponent("TXT.rtf")
            rawData = (try? Data(contentsOf: inner)) ?? Data(url.path.utf8)
        } else {
            guard let data = try? Data(contentsOf: url) else {
                return .skipped(status: .failed, reason: "Unable to read file data")
            }
            rawData = data
        }

        // Enforce hard per-file wall-clock watchdog even when running in-process outside Ormma.app XPC (SPEC-07).
        let inProcessTimeout = maxParseDurationSeconds + 4.0
        return await withCheckedContinuation { continuation in
            final class OnceResume: @unchecked Sendable {
                private let lock = NSLock()
                private var done = false
                private var timer: DispatchWorkItem?
                private let cont: CheckedContinuation<ParseOutcome, Never>
                init(_ c: CheckedContinuation<ParseOutcome, Never>) { self.cont = c }
                func attachTimer(_ t: DispatchWorkItem) {
                    lock.lock()
                    self.timer = t
                    lock.unlock()
                }
                func resume(_ outcome: ParseOutcome) {
                    lock.lock()
                    guard !done else {
                        lock.unlock()
                        return
                    }
                    done = true
                    let t = timer
                    timer = nil
                    lock.unlock()
                    t?.cancel()
                    cont.resume(returning: outcome)
                }
            }
            let once = OnceResume(continuation)
            let timer = DispatchWorkItem {
                once.resume(.skipped(status: .failed, reason: "Parser timed out after per-file limit"))
            }
            once.attachTimer(timer)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + inProcessTimeout, execute: timer)
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = autoreleasepool {
                    parseInMemory(
                        url: url,
                        ext: ext,
                        rawData: rawData,
                        modifiedAt: modifiedAt,
                        fileSize: fileSize,
                        embedder: embedder,
                        computeEmbeddings: computeEmbeddings
                    )
                }
                once.resume(outcome)
            }
        }
    }

    private static func parseInMemory(
        url: URL,
        ext: String,
        rawData: Data,
        modifiedAt: Date,
        fileSize: Int64,
        embedder: OnDeviceEmbedder,
        computeEmbeddings: Bool
    ) -> ParseOutcome {
        guard let kind = SourceKind.from(fileExtension: ext) else {
            if SourceKind.isAudioExtension(ext) {
                return .skipped(status: .skippedUnsupported, reason: "Audio transcription is not enabled in this build")
            }
            return .skipped(status: .skippedUnsupported, reason: "Unsupported file format (.\(ext))")
        }

        let hash = sha256Hex(rawData)
        let defaultTitle = url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")

        let embedFn: (String) -> [Float] = computeEmbeddings
            ? { embedder.embed($0) }
            : { _ in [] }

        switch kind {
        case .note:
            guard !isLikelyBinaryData(rawData) else {
                return .skipped(status: .skippedBinary, reason: "Binary data inside text file")
            }
            let cappedData = rawData.count > (maxExtractedCharacters * 2)
                ? rawData.prefix(maxExtractedCharacters * 2)
                : rawData
            let wasPreTruncated = rawData.count > cappedData.count
            guard let text = decodeText(Data(cappedData)) else {
                return .skipped(status: .skippedBinary, reason: "Could not decode text encoding")
            }
            if let result = parseMarkdownOrText(
                url: url, text: text, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, preTruncated: wasPreTruncated, embed: embedFn
            ) {
                return .parsed(result)
            }
            return .skipped(status: .skippedEmpty, reason: "Empty note")

        case .pdf:
            let pdfResult = parsePDFSafe(
                url: url, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            )
            return pdfResult

        case .article:
            if let result = parseArticle(
                url: url, rawData: rawData, ext: ext, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            ) {
                return .parsed(result)
            }
            return .skipped(status: .skippedEmpty, reason: "No readable article text")

        case .email:
            if let result = parseEmail(
                url: url, rawData: rawData, ext: ext, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            ) {
                return .parsed(result)
            }
            return .skipped(status: .skippedEmpty, reason: "Email contained no readable body text")

        case .transcript:
            guard !isLikelyBinaryData(rawData) else {
                return .skipped(status: .skippedBinary, reason: "Binary data inside transcript file")
            }
            guard let text = decodeText(rawData) else {
                return .skipped(status: .skippedBinary, reason: "Could not decode transcript encoding")
            }
            if let result = parseTranscriptSubtitles(
                url: url, text: text, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            ) {
                return .parsed(result)
            }
            return .skipped(status: .skippedEmpty, reason: "Empty transcript")

        case .document:
            if ext == "epub" {
                return parseEPUBSafe(
                    url: url, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                    modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
                )
            }
            return parseRichDocumentSafe(
                url: url, ext: ext, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            )

        case .spreadsheet:
            return parseSpreadsheetSafe(
                url: url, ext: ext, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            )

        case .presentation:
            return parsePresentationSafe(
                url: url, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            )

        case .image:
            return parseImageOCRSafe(
                url: url, rawData: rawData, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embedFn
            )
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Markdown & Plain Text (Tracks Fenced Code Blocks)

    private static func parseMarkdownOrText(
        url: URL,
        text: String,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        preTruncated: Bool = false,
        embed: (String) -> [Float]
    ) -> ParsedFileResult? {
        let deadline = Date().addingTimeInterval(maxParseDurationSeconds)
        let boundedInput = text.count > maxExtractedCharacters
            ? String(text.prefix(maxExtractedCharacters))
            : text
        var truncated = preTruncated || text.count > maxExtractedCharacters
        let normalized = boundedInput.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lines = normalized.components(separatedBy: "\n")
        var title = defaultTitle
        var sections: [(heading: String?, startLine: Int, endLine: Int, text: String)] = []

        var currentHeading: String?
        var bufferLines: [String] = []
        var bufferStartLine = 1

        func flushBuffer(endLine: Int) {
            let joined = bufferLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                sections.append((currentHeading, bufferStartLine, max(bufferStartLine, endLine), joined))
            }
            bufferLines.removeAll(keepingCapacity: true)
        }

        var startIdx = 0
        var frontmatterAuthor: String?
        var frontmatterTags: String?
        var frontmatterDate: String?
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---" {
            for idx in 1..<min(lines.count, 40) {
                let l = lines[idx].trimmingCharacters(in: .whitespaces)
                let lower = l.lowercased()
                if lower.hasPrefix("title:") {
                    let val = l.dropFirst(6).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !val.isEmpty { title = val }
                } else if lower.hasPrefix("author:") {
                    let val = l.dropFirst(7).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !val.isEmpty { frontmatterAuthor = val }
                } else if lower.hasPrefix("tags:") {
                    let val = l.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " []\"'"))
                    if !val.isEmpty { frontmatterTags = val }
                } else if lower.hasPrefix("date:") {
                    let val = l.dropFirst(5).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
                    if !val.isEmpty { frontmatterDate = val }
                }
                if l == "---" {
                    startIdx = idx + 1
                    bufferStartLine = startIdx + 1
                    break
                }
            }
        }

        // Track heading breadcrumb hierarchy (H1 › H2 › H3) and fenced code blocks (``` or ~~~)
        var headingStack: [(level: Int, text: String)] = []
        var activeFenceChar: Character?
        var activeFenceLength = 0

        for idx in startIdx..<lines.count {
            let line = lines[idx]
            let lineNo = idx + 1
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)

            if let fence = detectCodeFence(trimmedLine) {
                if let currentChar = activeFenceChar {
                    if fence.char == currentChar && fence.length >= activeFenceLength && fence.rest.isEmpty {
                        activeFenceChar = nil
                        activeFenceLength = 0
                    }
                } else {
                    activeFenceChar = fence.char
                    activeFenceLength = fence.length
                }
                if bufferLines.isEmpty { bufferStartLine = lineNo }
                bufferLines.append(line)
                continue
            }

            if activeFenceChar == nil && trimmedLine.hasPrefix("#") {
                let hashes = trimmedLine.prefix(while: { $0 == "#" })
                if hashes.count <= 4, trimmedLine.dropFirst(hashes.count).first == " " {
                    let headingText = trimmedLine.dropFirst(hashes.count).trimmingCharacters(in: .whitespaces)
                    if hashes.count == 1 && title == defaultTitle && !headingText.isEmpty {
                        title = headingText
                    }
                    flushBuffer(endLine: lineNo - 1)
                    while let last = headingStack.last, last.level >= hashes.count {
                        headingStack.removeLast()
                    }
                    if !headingText.isEmpty {
                        headingStack.append((hashes.count, headingText))
                    }
                    currentHeading = headingStack.map(\.text).joined(separator: " › ")
                    bufferStartLine = lineNo
                    bufferLines.append(line)
                    continue
                }
            }

            if bufferLines.isEmpty {
                bufferStartLine = lineNo
            }
            bufferLines.append(line)
        }
        flushBuffer(endLine: lines.count)

        var chunks: [ParsedChunkInput] = []
        var chunkIdx = 0
        for section in sections {
            if chunks.count >= maxPassagesPerFile || Date() > deadline {
                truncated = true
                break
            }
            let subChunks = splitSectionByWords(
                text: section.text,
                startLine: section.startLine,
                endLine: section.endLine,
                heading: section.heading,
                maxWords: maxChunkWords,
                overlap: overlapWords
            )
            for sub in subChunks {
                if chunks.count >= maxPassagesPerFile || Date() > deadline {
                    truncated = true
                    break
                }
                let locator: String
                if let h = sub.heading, !h.isEmpty {
                    let leafHeading = h.components(separatedBy: " › ").last ?? h
                    locator = "§ \(leafHeading) · Lines \(sub.lineStart)–\(sub.lineEnd)"
                } else {
                    locator = "Lines \(sub.lineStart)–\(sub.lineEnd)"
                }
                let embedInput = contextualEmbedInput(
                    title: title,
                    kind: .note,
                    heading: sub.heading,
                    author: frontmatterAuthor,
                    extraMeta: [frontmatterDate.map { "Date: \($0)" }, frontmatterTags.map { "Tags: \($0)" }].compactMap { $0 }.joined(separator: " | "),
                    text: sub.text
                )
                let vector = embed(embedInput)
                chunks.append(ParsedChunkInput(
                    chunkIndex: chunkIdx,
                    text: sub.text,
                    locator: locator,
                    lineStart: sub.lineStart,
                    lineEnd: sub.lineEnd,
                    charOffset: 0,
                    charLength: sub.text.count,
                    heading: sub.heading,
                    embedding: vector
                ))
                chunkIdx += 1
            }
        }

        guard !chunks.isEmpty else { return nil }
        let cappedChunks = chunks
        let cappedFullText = normalized.count > maxExtractedCharacters
            ? String(normalized.prefix(maxExtractedCharacters))
            : normalized
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: title,
            kind: .note,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            author: frontmatterAuthor,
            fullText: cappedFullText
        )
        return ParsedFileResult(document: doc, chunks: cappedChunks, wasTruncated: truncated)
    }

    private static func detectCodeFence(_ trimmedLine: String) -> (char: Character, length: Int, rest: String)? {
        guard let first = trimmedLine.first, first == "`" || first == "~" else { return nil }
        let run = trimmedLine.prefix(while: { $0 == first })
        guard run.count >= 3 else { return nil }
        let rest = String(trimmedLine.dropFirst(run.count)).trimmingCharacters(in: .whitespaces)
        return (first, run.count, rest)
    }

    // MARK: - PDF (Obj-C Exception Safe via COrmmaObjCBridge + Vision OCR + Limits)

    private static func parsePDFSafe(
        url: URL,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        let deadline = Date().addingTimeInterval(maxParseDurationSeconds)
        var pdfDoc: PDFDocument?
        var attrTitle: String?
        var attrAuthor: String?
        var pageCount = 0
        var objcError: NSString?

        var isLockedPDF = false
        let openOK = OrmmaObjCTry({
            guard let doc = PDFDocument(data: rawData) else { return }
            pdfDoc = doc
            isLockedPDF = doc.isLocked
            pageCount = doc.pageCount
            if let attrs = doc.documentAttributes {
                attrTitle = (attrs[PDFDocumentAttribute.titleAttribute] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                attrAuthor = (attrs[PDFDocumentAttribute.authorAttribute] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }, &objcError)

        if !openOK {
            return .skipped(status: .failed, reason: "Malformed PDF caught safely (\(objcError ?? "Obj-C exception"))")
        }
        if isLockedPDF {
            return .skipped(status: .skippedEncrypted, reason: "Password-protected PDF (unlock to index)")
        }
        guard let pdf = pdfDoc, pageCount > 0 else {
            return .skipped(status: .skippedEmpty, reason: "PDF could not be opened or has no pages")
        }

        let title = (attrTitle?.isEmpty == false) ? attrTitle! : defaultTitle
        var fullTextParts: [String] = []
        var totalChars = 0
        var chunks: [ParsedChunkInput] = []
        var chunkIdx = 0
        var wasTruncated = false

        var ocrPagesAttempted = 0
        let maxOCRPages = 40
        var activeSectionHeading: String?
        var previousPageTailForBridge: String?

        for pageIndex in 0..<pageCount {
            if Task.isCancelled {
                return .skipped(status: .failed, reason: "Cancelled")
            }
            if Date() > deadline || totalChars >= maxExtractedCharacters || chunks.count >= maxPassagesPerFile {
                wasTruncated = true
                break
            }

            autoreleasepool {
                var pageRef: PDFPage?
                var rawPageText: String?
                var pageErr: NSString?
                let pageOK = OrmmaObjCTry({
                    if let p = pdf.page(at: pageIndex) {
                        pageRef = p
                        rawPageText = extractVisiblePDFPageText(p)
                    }
                }, &pageErr)
                if !pageOK { return }
                guard let page = pageRef else { return }

                var cleaned = cleanWhitespace(normalizePDFText(rawPageText ?? ""))
                if shouldFallbackToPDFOCR(cleaned) && ocrPagesAttempted < maxOCRPages && Date() < deadline {
                    ocrPagesAttempted += 1
                    var ocrOut: String?
                    var ocrErr: NSString?
                    if OrmmaObjCTry({ ocrOut = ocrPDFPage(page) }, &ocrErr), let ocrOut {
                        let ocrCleaned = cleanWhitespace(normalizePDFText(ocrOut))
                        if alphanumericCount(in: ocrCleaned) > alphanumericCount(in: cleaned) + 12 || isGarbledPDFText(cleaned) {
                            cleaned = ocrCleaned
                        }
                    }
                }
                guard !cleaned.isEmpty else { return }

                let remaining = maxExtractedCharacters - totalChars
                if cleaned.count > remaining {
                    cleaned = String(cleaned.prefix(remaining))
                    wasTruncated = true
                }
                totalChars += cleaned.count

                let pageNumber = pageIndex + 1
                if let detected = detectPDFPageHeading(from: cleaned) {
                    activeSectionHeading = detected
                }
                let pageHeading = activeSectionHeading.map { "Page \(pageNumber) — \($0)" } ?? "Page \(pageNumber)"
                fullTextParts.append("--- Page \(pageNumber) ---\n\(cleaned)")

                let pageChunks = chunkPDFPageText(cleaned, maxWords: maxChunkWords, overlap: overlapWords)
                for (subIdx, piece) in pageChunks.enumerated() {
                    if chunks.count >= maxPassagesPerFile || Date() > deadline {
                        wasTruncated = true
                        break
                    }
                    let locator = pageCount > 1
                        ? (pageChunks.count > 1 ? "Page \(pageNumber) of \(pageCount) (Part \(subIdx + 1))" : "Page \(pageNumber) of \(pageCount)")
                        : "Page 1"
                    let chunkHeading = detectPDFPageHeading(from: piece).map { "Page \(pageNumber) — \($0)" } ?? pageHeading
                    // Bridge cross-page sentence/table continuity for embedding when previous page ended mid-thought
                    let embedBody = (subIdx == 0 && previousPageTailForBridge != nil)
                        ? "\(previousPageTailForBridge!)\n\(piece)"
                        : piece
                    let vector = embed(contextualEmbedInput(
                        title: title,
                        kind: .pdf,
                        heading: chunkHeading,
                        author: attrAuthor,
                        extraMeta: nil,
                        text: embedBody
                    ))
                    chunks.append(ParsedChunkInput(
                        chunkIndex: chunkIdx,
                        text: piece,
                        locator: locator,
                        pageNumber: pageNumber,
                        charOffset: 0,
                        charLength: piece.count,
                        heading: chunkHeading,
                        embedding: vector
                    ))
                    chunkIdx += 1
                }

                // Record trailing lines if this page ends mid-sentence so the next page's first chunk inherits context
                let trimmedEnd = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                if let lastChar = trimmedEnd.last, !".!?:".contains(lastChar) {
                    let tailWords = trimmedEnd.split(whereSeparator: { $0.isWhitespace }).suffix(28)
                    previousPageTailForBridge = tailWords.joined(separator: " ")
                } else {
                    previousPageTailForBridge = nil
                }
            }
        }

        guard !chunks.isEmpty else {
            return .skipped(status: .skippedEmpty, reason: "PDF contained no extractable or OCR-readable text")
        }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: title,
            kind: .pdf,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            author: attrAuthor?.isEmpty == false ? attrAuthor : nil,
            pageCount: pageCount,
            fullText: fullTextParts.joined(separator: "\n\n")
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
    }

    /// Extracts visible text from a PDF page, filtering out invisible text drawn with microscopic font sizes (< 2.5 pt),
    /// near-white / zero-alpha foreground colors, or PDF text rendering mode 3 (`3 Tr`) (SEC-06).
    private static func extractVisiblePDFPageText(_ page: PDFPage) -> String {
        let hasRenderMode3 = pageUsesInvisibleRenderMode3(page)
        var cachedPageBitmap: PDFPageBitmapSample?
        var attemptedBitmap = false

        func isSpanVisibleAgainstBackground(selection: PDFSelection?) -> Bool {
            if !attemptedBitmap {
                attemptedBitmap = true
                cachedPageBitmap = PDFPageBitmapSample(page: page)
            }
            guard let bitmap = cachedPageBitmap, let sel = selection else {
                return false
            }
            let rect = sel.bounds(for: page)
            guard rect.width > 1, rect.height > 1 else { return false }
            return bitmap.hasDarkOrColoredBackground(in: rect)
        }

        func filterAttributedString(_ attr: NSAttributedString, lineSelection: PDFSelection? = nil) -> (text: String, hadFilteredInvisible: Bool) {
            let fullNS = attr.string as NSString
            var visibleParts: [String] = []
            var hadFilteredInvisible = false

            attr.enumerateAttributes(in: NSRange(location: 0, length: attr.length), options: []) { attrs, range, _ in
                let substring = fullNS.substring(with: range)
                if substring.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    visibleParts.append(substring)
                    return
                }

                if let font = attrs[.font] as? NSFont, font.pointSize < 2.5 {
                    hadFilteredInvisible = true
                    return
                }

                if let color = attrs[.foregroundColor] as? NSColor,
                   let rgb = color.usingColorSpace(.deviceRGB) {
                    if rgb.alphaComponent < 0.05 {
                        hadFilteredInvisible = true
                        return
                    }
                    let luminance = 0.2126 * rgb.redComponent + 0.7152 * rgb.greenComponent + 0.0722 * rgb.blueComponent
                    if luminance > 0.96 {
                        let sel = lineSelection ?? page.selection(for: range)
                        if !isSpanVisibleAgainstBackground(selection: sel) {
                            hadFilteredInvisible = true
                            return
                        }
                    }
                }

                visibleParts.append(substring)
            }
            return (visibleParts.joined(), hadFilteredInvisible)
        }

        // P2-13: Layout-aware PDF table reconstruction (invoices, statements, schedules) using exact PDF character bounds.
        if let tableFormatted = reconstructTabularPDFPageIfPresent(
            page: page,
            filterAttributed: filterAttributedString
        ) {
            return hasRenderMode3 ? PromptInjectionGuard.stripInjectedSentences(from: tableFormatted) : tableFormatted
        }

        // Check for clean two-column prose layouts.
        let pageBounds = page.bounds(for: .mediaBox)
        if pageBounds.width > 200,
           let fullSelection = page.selection(for: pageBounds) {
            let lineSelections = fullSelection.selectionsByLine()

            if lineSelections.count >= 10 {
                let midX = pageBounds.minX + pageBounds.width * 0.5
                struct PositionedLine {
                    let rect: CGRect
                    let sel: PDFSelection
                    let column: Int // 0 = full-width, 1 = left, 2 = right
                }
                var positioned: [PositionedLine] = []
                positioned.reserveCapacity(lineSelections.count)
                var leftCount = 0
                var rightCount = 0
                var fullCount = 0

                for lineSel in lineSelections {
                    let r = lineSel.bounds(for: page)
                    guard r.width > 2, r.height > 1 else { continue }
                    let text = lineSel.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    guard !text.isEmpty else { continue }
                    if r.maxX <= midX + 10 && r.width < pageBounds.width * 0.52 {
                        positioned.append(PositionedLine(rect: r, sel: lineSel, column: 1))
                        leftCount += 1
                    } else if r.minX >= midX - 10 && r.width < pageBounds.width * 0.52 {
                        positioned.append(PositionedLine(rect: r, sel: lineSel, column: 2))
                        rightCount += 1
                    } else {
                        positioned.append(PositionedLine(rect: r, sel: lineSel, column: 0))
                        fullCount += 1
                    }
                }

                let total = max(1, leftCount + rightCount + fullCount)
                let colFraction = Double(leftCount + rightCount) / Double(total)
                if leftCount >= 4 && rightCount >= 4 && colFraction >= 0.62 {
                    let leftLines = positioned.filter { $0.column == 1 }
                    let rightLines = positioned.filter { $0.column == 2 }
                    let maxColY = max(leftLines.map(\.rect.maxY).max() ?? 0, rightLines.map(\.rect.maxY).max() ?? 0)
                    let minColY = min(leftLines.map(\.rect.minY).min() ?? pageBounds.maxY, rightLines.map(\.rect.minY).min() ?? pageBounds.maxY)

                    let topHeaders = positioned.filter { $0.column == 0 && $0.rect.minY >= maxColY - 6 }
                        .sorted { $0.rect.maxY > $1.rect.maxY }
                    let bottomFooters = positioned.filter { $0.column == 0 && $0.rect.maxY <= minColY + 6 }
                        .sorted { $0.rect.maxY > $1.rect.maxY }
                    let midFull = positioned.filter { $0.column == 0 && $0.rect.minY < maxColY - 6 && $0.rect.maxY > minColY + 6 }
                        .sorted { $0.rect.maxY > $1.rect.maxY }

                    let ordered = topHeaders
                        + leftLines.sorted { $0.rect.maxY > $1.rect.maxY }
                        + rightLines.sorted { $0.rect.maxY > $1.rect.maxY }
                        + midFull
                        + bottomFooters

                    var outLines: [String] = []
                    outLines.reserveCapacity(ordered.count)
                    for item in ordered {
                        if let lineAttr = item.sel.attributedString, lineAttr.length > 0 {
                            let filtered = filterAttributedString(lineAttr, lineSelection: item.sel)
                            let t = filtered.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !t.isEmpty { outLines.append(t) }
                        } else if let s = item.sel.string?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                            outLines.append(s)
                        }
                    }
                    let joinedCols = outLines.joined(separator: "\n")
                    if !joinedCols.isEmpty {
                        return hasRenderMode3 ? PromptInjectionGuard.stripInjectedSentences(from: joinedCols) : joinedCols
                    }
                }
            }
        }

        if let attr = page.attributedString, attr.length > 0 {
            let filtered = filterAttributedString(attr)
            if filtered.hadFilteredInvisible || !hasRenderMode3 {
                return hasRenderMode3 ? PromptInjectionGuard.stripInjectedSentences(from: filtered.text) : filtered.text
            }
        }

        let raw = page.string ?? ""
        return hasRenderMode3 ? PromptInjectionGuard.stripInjectedSentences(from: raw) : raw
    }

    private struct PDFCellFragment {
        let minX: CGFloat
        let maxX: CGFloat
        let midY: CGFloat
        let text: String
    }

    /// P2-13: Detects repeating multi-column aligned table blocks on a `PDFPage` using exact word-selection
    /// geometry (`page.selection(for: wordRange)?.bounds(for: page)`), grouping words by visual Y-baseline
    /// and splitting columns on horizontal X-gaps (`>= 14 pt`), emitting `Columns: ...` / `Row N — Col1: Val1 | Col2: Val2`
    /// while leaving surrounding non-tabular prose untouched and preserving SEC-06 invisible-text filtering.
    private static func reconstructTabularPDFPageIfPresent(
        page: PDFPage,
        filterAttributed: (NSAttributedString, PDFSelection?) -> (text: String, hadFilteredInvisible: Bool)
    ) -> String? {
        guard let pageString = page.string, pageString.count >= 24, pageString.count <= 24_000 else {
            return nil
        }

        // Apply SEC-06 invisible-text filter once on the page so invisible words never enter reconstructed tables.
        let visiblePageText: String
        if let attr = page.attributedString, attr.length > 0 {
            visiblePageText = filterAttributed(attr, nil).text
        } else {
            visiblePageText = pageString
        }
        guard !visiblePageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }

        guard let wordRegex = try? NSRegularExpression(pattern: #"\S+"#) else { return nil }
        let nsPage = pageString as NSString
        let matches = wordRegex.matches(in: pageString, range: NSRange(location: 0, length: nsPage.length))
        guard matches.count >= 6, matches.count <= 1_500 else { return nil }

        struct WordBox {
            let text: String
            let rect: CGRect
        }

        var wordBoxes: [WordBox] = []
        wordBoxes.reserveCapacity(matches.count)
        var charWidthSum: CGFloat = 0
        var charWidthCount = 0

        for m in matches {
            let w = nsPage.substring(with: m.range)
            guard let sel = page.selection(for: m.range) else { continue }
            let rect = sel.bounds(for: page)
            guard rect.width > 0.5, rect.height > 1.0 else { continue }
            if !w.isEmpty {
                let perChar = rect.width / CGFloat(w.count)
                if perChar > 1.0 && perChar < 25.0 {
                    charWidthSum += perChar
                    charWidthCount += 1
                }
            }
            wordBoxes.append(WordBox(text: w, rect: rect))
        }
        guard wordBoxes.count >= 6, charWidthCount > 0 else { return nil }
        let avgCharW = charWidthSum / CGFloat(charWidthCount)
        let colGap = max(14.0, avgCharW * 2.6)

        // Group words into visual rows (top-to-bottom descending Y, tolerance 5.0 pt)
        wordBoxes.sort { a, b in
            if abs(a.rect.midY - b.rect.midY) > 5.0 { return a.rect.midY > b.rect.midY }
            return a.rect.minX < b.rect.minX
        }
        var rawWordRows: [[WordBox]] = []
        for wb in wordBoxes {
            if let last = rawWordRows.last, let refY = last.first?.rect.midY, abs(wb.rect.midY - refY) <= 5.0 {
                rawWordRows[rawWordRows.count - 1].append(wb)
            } else {
                rawWordRows.append([wb])
            }
        }
        guard rawWordRows.count >= 3 else { return nil }

        // Split each visual row into cell fragments wherever horizontal X-gap >= colGap
        var visualRows: [[PDFCellFragment]] = []
        visualRows.reserveCapacity(rawWordRows.count)

        for var wRow in rawWordRows {
            wRow.sort { $0.rect.minX < $1.rect.minX }
            var cells: [PDFCellFragment] = []
            var words: [String] = []
            var cellMinX: CGFloat = wRow[0].rect.minX
            var cellMaxX: CGFloat = wRow[0].rect.maxX
            let rowMidY: CGFloat = wRow[0].rect.midY
            var prevMaxX: CGFloat?

            func flush() {
                guard !words.isEmpty else { return }
                let text = words.joined(separator: " ")
                if !text.isEmpty, visiblePageText.contains(text) {
                    cells.append(PDFCellFragment(minX: cellMinX, maxX: cellMaxX, midY: rowMidY, text: text))
                }
                words.removeAll(keepingCapacity: true)
            }

            for wb in wRow {
                if let pMax = prevMaxX, (wb.rect.minX - pMax) >= colGap {
                    flush()
                    cellMinX = wb.rect.minX
                    cellMaxX = wb.rect.maxX
                }
                words.append(wb.text)
                cellMinX = min(cellMinX, wb.rect.minX)
                cellMaxX = max(cellMaxX, wb.rect.maxX)
                prevMaxX = wb.rect.maxX
            }
            flush()
            if !cells.isEmpty {
                visualRows.append(cells)
            }
        }
        guard visualRows.count >= 3 else { return nil }

        // Identify contiguous runs of >= 3 multi-column rows (2..8 compact cells per row)
        var outputLines: [String] = []
        var reconstructedAnyTable = false
        var idx = 0

        while idx < visualRows.count {
            let row = visualRows[idx]
            let isCompactMultiCol = row.count >= 2 && row.count <= 8
                && row.allSatisfy { $0.text.count <= 60 }

            if isCompactMultiCol {
                var endIdx = idx
                while endIdx < visualRows.count {
                    let r = visualRows[endIdx]
                    if r.count >= 2 && r.count <= 8 && r.allSatisfy({ $0.text.count <= 60 }) {
                        endIdx += 1
                    } else {
                        break
                    }
                }

                let block = Array(visualRows[idx..<endIdx])
                if block.count >= 3, let formattedBlock = formatAlignedPDFTableBlock(block) {
                    reconstructedAnyTable = true
                    outputLines.append(contentsOf: formattedBlock)
                    idx = endIdx
                    continue
                }
            }

            outputLines.append(row.map(\.text).joined(separator: " "))
            idx += 1
        }

        return reconstructedAnyTable ? outputLines.joined(separator: "\n") : nil
    }

    private static func formatAlignedPDFTableBlock(_ rows: [[PDFCellFragment]]) -> [String]? {
        guard rows.count >= 3 else { return nil }
        // Determine modal column count across the block
        var colCounts: [Int: Int] = [:]
        for r in rows { colCounts[r.count, default: 0] += 1 }
        guard let (targetCols, freq) = colCounts.max(by: { $0.value < $1.value }),
              targetCols >= 2, targetCols <= 8,
              Double(freq) / Double(rows.count) >= 0.70 else {
            return nil
        }

        // Guard against 2-column prose paragraphs: if targetCols == 2, require short tabular cells (avg <= 28 chars)
        // or at least one column predominantly containing numbers/currency/dates.
        if targetCols == 2 {
            let allCells = rows.flatMap { $0.map(\.text) }
            let avgLen = Double(allCells.reduce(0) { $0 + $1.count }) / Double(max(1, allCells.count))
            let hasNumericCells = rows.dropFirst().filter { row in
                row.contains { $0.text.rangeOfCharacter(from: .decimalDigits) != nil }
            }.count
            if avgLen > 28 && hasNumericCells < rows.count / 2 {
                return nil
            }
        }

        // Verify X-coordinate column alignment across rows that have `targetCols` cells
        let fullRows = rows.filter { $0.count == targetCols }
        guard fullRows.count >= 3 else { return nil }
        var colAnchorX = [CGFloat](repeating: 0, count: targetCols)
        for c in 0..<targetCols {
            let xs = fullRows.map { $0[c].minX }.sorted()
            colAnchorX[c] = xs[xs.count / 2]
        }
        let alignedRows = fullRows.filter { row in
            (0..<targetCols).allSatisfy { c in abs(row[c].minX - colAnchorX[c]) <= 36.0 }
        }
        guard Double(alignedRows.count) / Double(fullRows.count) >= 0.75 else {
            return nil
        }

        // Check whether row 0 looks like a text header row (short labels, no currency amounts)
        let firstRow = rows[0]
        let looksLikeHeader = firstRow.count == targetCols
            && firstRow.allSatisfy { cell in
                cell.text.count <= 32
                    && !cell.text.contains("$")
                    && !cell.text.contains("€")
                    && !cell.text.contains("£")
                    && cell.text.range(of: #"^\d[\d,\.\-/%]*$"#, options: .regularExpression) == nil
            }

        let headers: [String] = looksLikeHeader
            ? firstRow.map(\.text)
            : (1...targetCols).map { "Col \($0)" }
        let dataRows = looksLikeHeader ? Array(rows.dropFirst()) : rows
        guard !dataRows.isEmpty else { return nil }

        var out: [String] = []
        out.append("Columns: \(headers.joined(separator: " | "))")
        for (idx, row) in dataRows.enumerated() {
            var pairs: [String] = []
            for (cIdx, frag) in row.enumerated() {
                let colName = cIdx < headers.count ? headers[cIdx] : "Col \(cIdx + 1)"
                pairs.append("\(colName): \(frag.text)")
            }
            out.append("Row \(idx + 1) — \(pairs.joined(separator: " | "))")
        }
        return out
    }

    /// Low-resolution rendered page sample used lazily ONLY when a PDF page contains near-white text,
    /// distinguishing invisible white-on-white injections from visible white text on dark/colored banners.
    private struct PDFPageBitmapSample {
        let width: Int
        let height: Int
        let pageBounds: CGRect
        let scale: CGFloat
        let pixels: [UInt8] // RGBA

        init?(page: PDFPage) {
            let bounds = page.bounds(for: .mediaBox)
            guard bounds.width > 10, bounds.height > 10 else { return nil }
            let scale: CGFloat = min(0.5, 480.0 / max(bounds.width, bounds.height))
            let w = max(1, Int(bounds.width * scale))
            let h = max(1, Int(bounds.height * scale))
            var data = [UInt8](repeating: 255, count: w * h * 4)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let renderedOK: Bool = data.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                        data: base,
                        width: w,
                        height: h,
                        bitsPerComponent: 8,
                        bytesPerRow: w * 4,
                        space: colorSpace,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                      ) else { return false }
                ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
                ctx.scaleBy(x: scale, y: scale)
                ctx.translateBy(x: -bounds.minX, y: -bounds.minY)
                page.draw(with: .mediaBox, to: ctx)
                return true
            }
            guard renderedOK else { return nil }
            self.width = w
            self.height = h
            self.pageBounds = bounds
            self.scale = scale
            self.pixels = data
        }

        func hasDarkOrColoredBackground(in pdfRect: CGRect) -> Bool {
            let x0 = max(0, min(width - 1, Int((pdfRect.minX - pageBounds.minX) * scale)))
            let x1 = max(x0, min(width - 1, Int((pdfRect.maxX - pageBounds.minX) * scale)))
            let yTop = max(0, min(height - 1, height - 1 - Int((pdfRect.maxY - pageBounds.minY) * scale)))
            let yBot = max(yTop, min(height - 1, height - 1 - Int((pdfRect.minY - pageBounds.minY) * scale)))

            let stepX = max(1, (x1 - x0) / 16)
            let stepY = max(1, (yBot - yTop) / 8)
            var sampled = 0
            var nonWhite = 0

            var y = yTop
            while y <= yBot {
                var x = x0
                while x <= x1 {
                    let off = (y * width + x) * 4
                    if off + 2 < pixels.count {
                        let r = Double(pixels[off]) / 255.0
                        let g = Double(pixels[off + 1]) / 255.0
                        let b = Double(pixels[off + 2]) / 255.0
                        let lum = 0.2126 * r + 0.7152 * g + 0.0722 * b
                        sampled += 1
                        if lum < 0.85 {
                            nonWhite += 1
                        }
                    }
                    x += stepX
                }
                y += stepY
            }
            guard sampled > 0 else { return false }
            return Double(nonWhite) / Double(sampled) >= 0.20
        }
    }

    /// Normalizes common PDF extraction artifacts: ligatures, soft hyphens, and line-break hyphenation (`architec-\nture` -> `architecture`).
    public static func normalizePDFText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        var s = raw
            .replacingOccurrences(of: "\u{FB00}", with: "ff")
            .replacingOccurrences(of: "\u{FB01}", with: "fi")
            .replacingOccurrences(of: "\u{FB02}", with: "fl")
            .replacingOccurrences(of: "\u{FB03}", with: "ffi")
            .replacingOccurrences(of: "\u{FB04}", with: "ffl")
            .replacingOccurrences(of: "\u{00AD}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        s = regexReplace(s, pattern: #"([A-Za-zÀ-ÖØ-öø-ÿ]{2,})-[ \t]*\n[ \t]*([a-zà-öø-ÿ]{2,})"#, with: "$1$2", options: [])
        return s
    }

    private static func alphanumericCount(in text: String) -> Int {
        text.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
    }

    /// Detects broken CID/ToUnicode font mappings (mojibake) or dense non-letter symbol gibberish in PDF text layers.
    public static func isGarbledPDFText(_ text: String) -> Bool {
        let nonWS = text.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
        guard nonWS.count >= 12 else { return false }
        var suspicious = 0
        var alpha = 0
        for s in nonWS {
            let v = s.value
            if v == 0xFFFD || (v >= 0xE000 && v <= 0xF8FF) || (v < 0x20) {
                suspicious += 1
            } else if CharacterSet.letters.contains(s) {
                alpha += 1
            }
        }
        let suspiciousRatio = Double(suspicious) / Double(nonWS.count)
        if suspiciousRatio > 0.12 { return true }
        let alnum = alphanumericCount(in: text)
        if nonWS.count >= 40 && Double(alnum) / Double(nonWS.count) < 0.35 && alpha < 15 {
            return true
        }
        return false
    }

    /// Triggers Vision OCR not only when a page has < 10 chars, but also when a scanned page
    /// only has a tiny header/page-number text layer (< 35 alphanumerics) or garbled CID text.
    private static func shouldFallbackToPDFOCR(_ cleaned: String) -> Bool {
        if cleaned.isEmpty { return true }
        if alphanumericCount(in: cleaned) < 35 { return true }
        if isGarbledPDFText(cleaned) { return true }
        return false
    }

    private static func detectPDFPageHeading(from text: String) -> String? {
        for rawLine in text.components(separatedBy: "\n").prefix(6) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.count >= 4, line.count <= 90 else { continue }
            let lower = line.lowercased()
            if lower.range(of: #"^(?:page\s*)?\d+(?:\s*(?:of|/)\s*\d+)?$"#, options: .regularExpression) != nil {
                continue
            }
            if line.hasSuffix(",") || line.hasSuffix(";") { continue }
            let words = line.split(whereSeparator: { $0.isWhitespace })
            guard words.count >= 1 && words.count <= 14 else { continue }
            if let first = line.first, first.isLowercase { continue }
            return line
        }
        return nil
    }

    /// Structure-aware PDF page chunker: keeps paragraphs/lines coherent with ~35-word context overlap.
    private static func chunkPDFPageText(_ text: String, maxWords: Int, overlap: Int) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if trimmed.split(whereSeparator: { $0.isWhitespace }).count <= maxWords {
            return [trimmed]
        }
        if !trimmed.contains("\n\n") {
            let lines = trimmed.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            var chunks: [String] = []
            var current: [String] = []
            var wordCount = 0
            for line in lines {
                let lw = line.split(whereSeparator: { $0.isWhitespace }).count
                if wordCount > 0 && wordCount + lw > maxWords {
                    chunks.append(current.joined(separator: "\n"))
                    var tail: [String] = []
                    var tailWords = 0
                    for prev in current.reversed() {
                        let pw = prev.split(whereSeparator: { $0.isWhitespace }).count
                        if tailWords + pw > max(overlap, 35) && !tail.isEmpty { break }
                        tail.insert(prev, at: 0)
                        tailWords += pw
                        if tail.count >= 4 { break }
                    }
                    current = tail
                    wordCount = tailWords
                }
                current.append(line)
                wordCount += lw
            }
            if !current.isEmpty {
                chunks.append(current.joined(separator: "\n"))
            }
            return chunks
        }
        return chunkPlainText(trimmed, maxWords: maxWords, overlap: max(overlap, 35))
    }

    private static func pageUsesInvisibleRenderMode3(_ page: PDFPage) -> Bool {
        guard let cgPage = page.pageRef else { return false }
        let stream = CGPDFContentStreamCreateWithPage(cgPage)
        defer { CGPDFContentStreamRelease(stream) }

        final class Mode3Box { var found = false }
        let box = Mode3Box()
        guard let table = CGPDFOperatorTableCreate() else { return false }
        CGPDFOperatorTableSetCallback(table, "Tr") { scanner, info in
            guard let info else { return }
            var mode: CGPDFInteger = 0
            if CGPDFScannerPopInteger(scanner, &mode), mode == 3 {
                Unmanaged<Mode3Box>.fromOpaque(info).takeUnretainedValue().found = true
            }
        }
        let scanner = CGPDFScannerCreate(stream, table, Unmanaged.passUnretained(box).toOpaque())
        CGPDFScannerScan(scanner)
        CGPDFScannerRelease(scanner)
        CGPDFOperatorTableRelease(table)
        return box.found
    }

    private static func parseViaSandboxedXPC(
        url: URL,
        ext: String,
        embedder: OnDeviceEmbedder,
        computeEmbeddings: Bool
    ) async -> ParseOutcome {
        let targetURL = ext == "rtfd" ? url.appendingPathComponent("TXT.rtf") : url
        let effectiveExt = ext == "rtfd" ? "rtf" : ext
        let effectiveName = ext == "rtfd"
            ? url.deletingPathExtension().lastPathComponent + ".rtf"
            : url.lastPathComponent

        if ext == "rtfd" && !FileManager.default.fileExists(atPath: targetURL.path) {
            return .skipped(status: .skippedEmpty, reason: "RTFD package contains no TXT.rtf")
        }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: targetURL.path),
              let handle = FileHandle(forReadingAtPath: targetURL.path) else {
            return .skipped(status: .failed, reason: "Unable to open file for sandboxed parsing")
        }
        defer { try? handle.close() }
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let modifiedAt = (attrs[.modificationDate] as? Date) ?? Date()

        let connection = NSXPCConnection(serviceName: "app.ormma.mac.parser")
        connection.remoteObjectInterface = NSXPCInterface(with: OrmmaParserXPCProtocol.self)

        final class CancelBox: @unchecked Sendable {
            private let lock = NSLock()
            private var resumer: ((Data?, String?)?) -> Void = { _ in }
            private weak var connection: NSXPCConnection?
            private var cancelled = false

            func attach(connection: NSXPCConnection, resume: @escaping ((Data?, String?)?) -> Void) {
                lock.lock()
                self.connection = connection
                self.resumer = resume
                let wasCancelled = cancelled
                lock.unlock()
                if wasCancelled {
                    connection.invalidate()
                    resume((nil, "cancelled"))
                }
            }

            func cancel() {
                lock.lock()
                cancelled = true
                let conn = connection
                let r = resumer
                lock.unlock()
                conn?.invalidate()
                r((nil, "cancelled"))
            }
        }
        let cancelBox = CancelBox()

        let rawReply: (Data?, String?)? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                final class OnceResumer: @unchecked Sendable {
                    private let lock = NSLock()
                    private var resumed = false
                    private let continuation: CheckedContinuation<(Data?, String?)?, Never>
                    init(_ c: CheckedContinuation<(Data?, String?)?, Never>) { self.continuation = c }
                    func resume(_ val: (Data?, String?)?) {
                        lock.lock()
                        defer { lock.unlock() }
                        guard !resumed else { return }
                        resumed = true
                        continuation.resume(returning: val)
                    }
                }
                let resumer = OnceResumer(continuation)
                cancelBox.attach(connection: connection) { resumer.resume($0) }

                connection.interruptionHandler = {
                    resumer.resume((nil, "Sandboxed parser crashed while reading this file"))
                }
                connection.invalidationHandler = {
                    resumer.resume((nil, "Sandboxed parser connection terminated while reading this file"))
                }
                connection.resume()

                let proxy = connection.remoteObjectProxyWithErrorHandler { err in
                    resumer.resume((nil, "Sandboxed parser error: \(err.localizedDescription)"))
                } as? OrmmaParserXPCProtocol

                guard let proxy else {
                    resumer.resume((nil, "Sandboxed parser service unavailable"))
                    return
                }

                // Hard 30-second per-file watchdog (SPEC-07 / S-3 / P2-18):
                // Immediately invalidates a wedged XPC connection on timeout so launchd respawns a fresh worker,
                // and cancels cleanly as soon as parsing finishes.
                let watchdog = DispatchWorkItem { [weak connection] in
                    connection?.invalidate()
                    resumer.resume((nil, "timeout"))
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + maxParseDurationSeconds,
                    execute: watchdog
                )

                proxy.parseFileHandle(
                    handle,
                    fileName: effectiveName,
                    fileExtension: effectiveExt,
                    fileSize: fileSize,
                    modifiedAtTimestamp: modifiedAt.timeIntervalSince1970
                ) { data, errStr in
                    watchdog.cancel()
                    resumer.resume((data, errStr))
                }
            }
        } onCancel: {
            cancelBox.cancel()
        }
        connection.invalidate()

        guard let (data, errStr) = rawReply else {
            return .skipped(status: .failed, reason: "Sandboxed parser returned no response")
        }
        if let errStr {
            if errStr == "cancelled" {
                return .skipped(status: .failed, reason: "Cancelled")
            }
            if errStr == "timeout" {
                return .skipped(status: .failed, reason: "Parser timed out after 30 seconds")
            }
            if let errData = errStr.data(using: .utf8),
               let skip = try? JSONDecoder().decode(XPCParseSkipEnvelope.self, from: errData),
               let status = IndexedFileStatusKind(rawValue: skip.statusRaw) {
                return .skipped(status: status, reason: skip.reason)
            }
            return .skipped(status: .failed, reason: errStr)
        }
        guard let data,
              let env = try? JSONDecoder().decode(XPCParsedDocumentEnvelope.self, from: data),
              let kind = SourceKind(rawValue: env.kindRaw) else {
            return .skipped(status: .failed, reason: "Sandboxed parser returned malformed payload")
        }

        var chunks: [ParsedChunkInput] = []
        chunks.reserveCapacity(env.chunks.count)
        let vectors: [[Float]]
        if computeEmbeddings && !env.chunks.isEmpty {
            let embedInputs = env.chunks.map { ch in
                contextualEmbedInput(
                    title: env.title,
                    kind: kind,
                    heading: ch.heading,
                    author: env.author,
                    extraMeta: env.sourceURL.map { "Source: \($0)" },
                    text: ch.text
                )
            }
            vectors = embedder.embedBatch(embedInputs)
        } else {
            vectors = Array(repeating: [], count: env.chunks.count)
        }
        for (idx, ch) in env.chunks.enumerated() {
            if Task.isCancelled {
                return .skipped(status: .failed, reason: "Cancelled")
            }
            chunks.append(ParsedChunkInput(
                chunkIndex: ch.chunkIndex, text: ch.text, locator: ch.locator,
                pageNumber: ch.pageNumber, lineStart: ch.lineStart, lineEnd: ch.lineEnd,
                charOffset: ch.charOffset, charLength: ch.charLength, heading: ch.heading,
                embedding: idx < vectors.count ? vectors[idx] : []
            ))
        }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: env.title,
            kind: kind,
            contentHash: env.contentHash,
            modifiedAt: env.modifiedAt,
            fileSize: env.fileSize,
            author: env.author,
            subject: env.subject,
            sourceURL: env.sourceURL,
            pageCount: env.pageCount,
            fullText: env.fullText
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: env.wasTruncated))
    }

    private static func ocrPDFPage(_ page: PDFPage) -> String? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width > 10, bounds.height > 10 else { return nil }
        let scale: CGFloat = min(2.0, 1600.0 / max(bounds.width, bounds.height))
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: ctx)

        guard let cgImage = ctx.makeImage() else { return nil }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
            let observations = request.results ?? []
            let lines = observations.compactMap { $0.topCandidates(1).first?.string }
            let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return joined.isEmpty ? nil : joined
        } catch {
            return nil
        }
    }

    // MARK: - Saved Articles (HTML & Safari .webarchive)

    private static func parseArticle(
        url: URL,
        rawData: Data,
        ext: String,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParsedFileResult? {
        let deadline = Date().addingTimeInterval(maxParseDurationSeconds)
        var htmlString: String?
        var sourceURL: String?
        var wasTruncated = false
        let htmlByteCap = maxExtractedCharacters * 2

        if ext == "webarchive" {
            if let plist = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String: Any],
               let mainResource = plist["WebMainResource"] as? [String: Any] {
                sourceURL = mainResource["WebResourceURL"] as? String
                if let resourceData = mainResource["WebResourceData"] as? Data {
                    let slice = resourceData.count > htmlByteCap ? Data(resourceData.prefix(htmlByteCap)) : resourceData
                    if resourceData.count > htmlByteCap { wasTruncated = true }
                    htmlString = decodeText(slice)
                }
            }
        } else {
            let slice = rawData.count > htmlByteCap ? Data(rawData.prefix(htmlByteCap)) : rawData
            if rawData.count > htmlByteCap { wasTruncated = true }
            htmlString = decodeText(slice)
        }

        guard let html = htmlString else { return nil }
        let extractedTitle = extractHTMLTag(from: html, tag: "title") ?? defaultTitle
        let sections = extractHTMLSections(html, fallbackTitle: extractedTitle)
        let plainRaw = sections.map(\.text).joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !plainRaw.isEmpty else { return nil }
        let plain = plainRaw.count > maxExtractedCharacters ? String(plainRaw.prefix(maxExtractedCharacters)) : plainRaw
        if plainRaw.count > maxExtractedCharacters { wasTruncated = true }

        var chunks: [ParsedChunkInput] = []
        var chunkIdx = 0
        for section in sections {
            if chunks.count >= maxPassagesPerFile || Date() > deadline {
                wasTruncated = true
                break
            }
            let pieces = chunkPlainText(section.text, maxWords: maxChunkWords, overlap: overlapWords)
            for (subIdx, piece) in pieces.enumerated() {
                if chunks.count >= maxPassagesPerFile || Date() > deadline {
                    wasTruncated = true
                    break
                }
                let secHeading = section.heading ?? extractedTitle
                let locator: String
                if let h = section.heading, !h.isEmpty {
                    locator = pieces.count > 1 ? "§ \(h) (Part \(subIdx + 1))" : "§ \(h)"
                } else {
                    locator = sections.count > 1 || pieces.count > 1 ? "Article · Section \(chunkIdx + 1)" : "Saved Article"
                }
                let vector = embed(contextualEmbedInput(
                    title: extractedTitle,
                    kind: .article,
                    heading: secHeading,
                    author: nil,
                    extraMeta: sourceURL.map { "Source: \($0)" },
                    text: piece
                ))
                chunks.append(ParsedChunkInput(
                    chunkIndex: chunkIdx,
                    text: piece,
                    locator: locator,
                    charOffset: 0,
                    charLength: piece.count,
                    heading: secHeading,
                    embedding: vector
                ))
                chunkIdx += 1
            }
        }

        guard !chunks.isEmpty else { return nil }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: extractedTitle,
            kind: .article,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            sourceURL: sourceURL,
            fullText: plain
        )
        return ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated)
    }

    // MARK: - Emails (.eml & Apple Mail .emlx)

    private static func parseEmail(
        url: URL,
        rawData: Data,
        ext: String,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParsedFileResult? {
        guard var raw = decodeText(rawData) else { return nil }
        raw = raw.replacingOccurrences(of: "\r\n", with: "\n")

        if ext == "emlx" {
            let lines = raw.components(separatedBy: "\n")
            if let first = lines.first?.trimmingCharacters(in: .whitespaces),
               let byteCount = Int(first), byteCount > 0 {
                let remainder = lines.dropFirst().joined(separator: "\n")
                if let data = remainder.data(using: .utf8), data.count >= byteCount {
                    raw = String(data: data.prefix(byteCount), encoding: .utf8) ?? remainder
                } else {
                    raw = remainder
                }
            }
        }

        let parts = raw.components(separatedBy: "\n\n")
        let headerBlock = parts.first ?? ""
        let bodyRaw = parts.dropFirst().joined(separator: "\n\n")

        let headers = parseEmailHeaders(headerBlock)
        let subject = decodeMIMEHeader(headers["subject"] ?? defaultTitle)
        let from = decodeMIMEHeader(headers["from"] ?? "")
        let toHeader = decodeMIMEHeader(headers["to"] ?? "")
        let ccHeader = decodeMIMEHeader(headers["cc"] ?? "")
        let dateStr = headers["date"] ?? ""
        // Preserve original case of Content-Type so mixed-case MIME boundaries (Apple Mail / Gmail) match exactly!
        let rawContentType = headers["content-type"] ?? "text/plain"
        let transferEncoding = (headers["content-transfer-encoding"] ?? "").lowercased()

        let decodedBody = extractEmailBody(
            body: bodyRaw,
            rawContentType: rawContentType,
            transferEncoding: transferEncoding
        )
        let cleanedBody = cleanWhitespace(stripEmailDisclaimers(decodedBody))
        guard !cleanedBody.isEmpty else { return nil }

        let senderShort = shortSenderName(from)
        let headerSummary = [
            "Subject: \(subject)",
            from.isEmpty ? nil : "From: \(from)",
            toHeader.isEmpty ? nil : "To: \(toHeader)",
            ccHeader.isEmpty ? nil : "Cc: \(ccHeader)",
            dateStr.isEmpty ? nil : "Date: \(dateStr)"
        ].compactMap { $0 }.joined(separator: "\n")
        let fullText = "\(headerSummary)\n\n\(cleanedBody)"

        // Split email thread into distinct turns (current reply vs quoted history) so old senders never pollute the current message!
        let threadTurns = splitEmailThreadTurns(cleanedBody, primarySender: senderShort)
        var chunks: [ParsedChunkInput] = []
        var chunkIdx = 0
        let recipientMeta = [
            toHeader.isEmpty ? nil : "To: \(toHeader)",
            ccHeader.isEmpty ? nil : "Cc: \(ccHeader)",
            dateStr.isEmpty ? nil : "Date: \(shortEmailDate(dateStr))"
        ].compactMap { $0 }.joined(separator: " | ")

        for turn in threadTurns {
            let pieces = chunkPlainText(turn.text, maxWords: maxChunkWords, overlap: overlapWords)
            for (subIdx, piece) in pieces.enumerated() {
                var locatorParts: [String] = []
                if let speaker = turn.speaker, !speaker.isEmpty {
                    locatorParts.append(turn.isQuoted ? "Quoted \(speaker)" : "From \(speaker)")
                } else if !senderShort.isEmpty {
                    locatorParts.append("From \(senderShort)")
                }
                if !turn.isQuoted && !dateStr.isEmpty { locatorParts.append(shortEmailDate(dateStr)) }
                if pieces.count > 1 { locatorParts.append("Part \(subIdx + 1)") }
                let locator = locatorParts.isEmpty ? "Email" : locatorParts.joined(separator: " · ")

                let turnHeading = turn.isQuoted ? "\(subject) (Quoted Reply)" : subject
                let vector = embed(contextualEmbedInput(
                    title: subject,
                    kind: .email,
                    heading: turnHeading,
                    author: turn.speaker ?? (from.isEmpty ? nil : from),
                    extraMeta: recipientMeta.isEmpty ? nil : recipientMeta,
                    text: piece
                ))
                chunks.append(ParsedChunkInput(
                    chunkIndex: chunkIdx,
                    text: piece,
                    locator: locator,
                    charOffset: 0,
                    charLength: piece.count,
                    heading: turnHeading,
                    embedding: vector
                ))
                chunkIdx += 1
            }
        }

        guard !chunks.isEmpty else { return nil }
        let authorField: String? = {
            if from.isEmpty && toHeader.isEmpty { return nil }
            if !toHeader.isEmpty && !from.isEmpty { return "\(from) -> \(shortSenderName(toHeader))" }
            return from.isEmpty ? toHeader : from
        }()
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: subject,
            kind: .email,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            author: authorField,
            subject: subject,
            fullText: fullText
        )
        return ParsedFileResult(document: doc, chunks: chunks)
    }

    // MARK: - Transcripts (.vtt / .srt — Accurate Per-Cue Start & End Timestamps)

    private static func parseTranscriptSubtitles(
        url: URL,
        text: String,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParsedFileResult? {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")

        struct Cue {
            let start: String
            let end: String
            let text: String
        }

        var cues: [Cue] = []
        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            if lines.first?.uppercased().hasPrefix("WEBVTT") == true { continue }
            if lines.first?.uppercased().hasPrefix("NOTE") == true { continue }

            guard let timeIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timeLine = lines[timeIdx]
            let timeParts = timeLine.components(separatedBy: "-->")
            guard timeParts.count == 2 else { continue }

            let startRaw = timeParts[0].trimmingCharacters(in: .whitespaces)
            // Trim leading whitespace before splitting off optional VTT cue settings (e.g. `align:start`)!
            let endSide = timeParts[1].trimmingCharacters(in: .whitespaces)
            let endRaw = endSide.components(separatedBy: .whitespaces).first ?? endSide
            let start = formatTimestamp(startRaw)
            let end = formatTimestamp(endRaw)

            let spoken = lines[(timeIdx + 1)...]
                .joined(separator: " ")
                .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !spoken.isEmpty {
                cues.append(Cue(start: start, end: end, text: spoken))
            }
        }

        guard !cues.isEmpty else {
            return parseMarkdownOrText(
                url: url, text: text, defaultTitle: defaultTitle, hash: hash,
                modifiedAt: modifiedAt, fileSize: fileSize, embed: embed
            )
        }

        // Keep one chunk per cue so every citation carries the exact cue start–end timestamp (never smeared across hours),
        // while carrying forward active speaker labels and embedding a 3-cue contextual window (prev + current + next)
        // so speakers and topic nouns introduced in an adjacent cue stay semantically bound to the answer cue!
        var chunks: [ParsedChunkInput] = []
        var fullLines: [String] = []
        var activeSpeaker: String?

        var normalizedCueTexts: [String] = []
        normalizedCueTexts.reserveCapacity(cues.count)
        for cue in cues {
            if let sp = extractTranscriptSpeakerPrefix(from: cue.text) {
                activeSpeaker = sp
                normalizedCueTexts.append(cue.text)
            } else if let sp = activeSpeaker {
                normalizedCueTexts.append("\(sp): \(cue.text)")
            } else {
                normalizedCueTexts.append(cue.text)
            }
        }

        for (idx, cue) in cues.enumerated() {
            let locator = cue.end.isEmpty ? cue.start : "\(cue.start)–\(cue.end)"
            let displayCueText = normalizedCueTexts[idx]
            fullLines.append("[\(locator)] \(displayCueText)")

            // Embed each cue with its own verbatim text + contextual header (title, active speaker, timestamp)
            // so adjacent cues never bleed their topics across timestamps and steal exact cue locators!
            let vector = embed(contextualEmbedInput(
                title: defaultTitle,
                kind: .transcript,
                heading: "Transcript \(locator)",
                author: extractTranscriptSpeakerPrefix(from: displayCueText),
                extraMeta: nil,
                text: displayCueText
            ))
            chunks.append(ParsedChunkInput(
                chunkIndex: idx,
                text: displayCueText,
                locator: locator,
                charOffset: 0,
                charLength: displayCueText.count,
                heading: "Transcript \(locator)",
                embedding: vector
            ))
        }

        guard !chunks.isEmpty else { return nil }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: defaultTitle,
            kind: .transcript,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            fullText: fullLines.joined(separator: "\n")
        )
        return ParsedFileResult(document: doc, chunks: chunks)
    }

    // MARK: - Rich Documents (.rtf, .rtfd, .docx — ZIP-Bomb Guard + Obj-C Safe + Limits)

    private static func parseRichDocumentSafe(
        url: URL,
        ext: String,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        // Guard against .docx decompression bombs (e.g., 373 KB zip inflating to 100 MB XML / 3.2 GB RAM).
        if ext == "docx" {
            if isEncryptedOfficeContainer(data: rawData) {
                return .skipped(status: .skippedEncrypted, reason: "Password-protected Word document")
            }
            if let bombReason = inspectZipArchiveForBomb(data: rawData) {
                if bombReason.hasPrefix("Password-protected") {
                    return .skipped(status: .skippedEncrypted, reason: bombReason)
                }
                return .skipped(status: .skippedTooLarge, reason: bombReason)
            }
            // Direct XML parsing preserves exact Word headings (Heading1/2/3), Markdown-formatted tables, and footnotes!
            if let docx = StructuredFormatParsers.parseDOCX(data: rawData) {
                let docTitle = docx.title ?? defaultTitle
                var chunks: [ParsedChunkInput] = []
                var fullSections: [String] = []
                var chunkIdx = 0
                var totalChars = 0
                var wasTruncated = false

                for sec in docx.sections {
                    if totalChars >= maxExtractedCharacters || chunks.count >= maxPassagesPerFile {
                        wasTruncated = true
                        break
                    }
                    let cleanSec = cleanWhitespace(sec.text)
                    guard !cleanSec.isEmpty else { continue }
                    fullSections.append(cleanSec)
                    totalChars += cleanSec.count

                    let pieces = chunkTextPreservingTableHeaders(cleanSec, maxWords: maxChunkWords, overlap: max(overlapWords, 35))
                    let sectionBaseOffset = max(0, totalChars - cleanSec.count)
                    var runningPieceOffset = sectionBaseOffset
                    for (subIdx, piece) in pieces.enumerated() {
                        if chunks.count >= maxPassagesPerFile {
                            wasTruncated = true
                            break
                        }
                        let heading = sec.heading ?? docTitle
                        let locator: String
                        if let h = sec.heading, !h.isEmpty {
                            locator = pieces.count > 1 ? "§ \(h) › Paragraph \(subIdx + 1)" : "§ \(h)"
                        } else {
                            locator = "Paragraph \(chunkIdx + 1)"
                        }
                        let vector = embed(contextualEmbedInput(
                            title: docTitle,
                            kind: .document,
                            heading: heading,
                            author: nil,
                            extraMeta: nil,
                            text: piece
                        ))
                        chunks.append(ParsedChunkInput(
                            chunkIndex: chunkIdx,
                            text: piece,
                            locator: locator,
                            charOffset: runningPieceOffset,
                            charLength: piece.count,
                            heading: heading,
                            embedding: vector
                        ))
                        runningPieceOffset += max(1, piece.count)
                        chunkIdx += 1
                    }
                }
                if !chunks.isEmpty {
                    let fullText = fullSections.joined(separator: "\n\n")
                    let doc = ParsedDocumentInput(
                        path: url.standardizedFileURL.path,
                        title: docTitle,
                        kind: .document,
                        contentHash: hash,
                        modifiedAt: modifiedAt,
                        fileSize: fileSize,
                        fullText: fullText.count > maxExtractedCharacters ? String(fullText.prefix(maxExtractedCharacters)) : fullText
                    )
                    return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
                }
            }
        }

        var extractedString: String?
        var objcErr: NSString?
        let ok = OrmmaObjCTry({
            if let attributed = try? NSAttributedString(data: rawData, options: [:], documentAttributes: nil) {
                extractedString = attributed.string
            }
        }, &objcErr)

        if !ok {
            return .skipped(status: .failed, reason: "Rich document parser exception (\(objcErr ?? "Obj-C exception"))")
        }
        guard let rawStr = extractedString else {
            return .skipped(status: .failed, reason: "Could not extract text from rich document")
        }

        var plain = cleanWhitespace(rawStr)
        guard !plain.isEmpty else {
            return .skipped(status: .skippedEmpty, reason: "Empty rich document")
        }

        var wasTruncated = false
        if plain.count > maxExtractedCharacters {
            plain = String(plain.prefix(maxExtractedCharacters))
            wasTruncated = true
        }

        let allPieces = chunkPlainText(plain, maxWords: maxChunkWords, overlap: overlapWords)
        if allPieces.count > maxPassagesPerFile {
            wasTruncated = true
        }
        let pieces = Array(allPieces.prefix(maxPassagesPerFile))

        var chunks: [ParsedChunkInput] = []
        for (idx, piece) in pieces.enumerated() {
            let locator = pieces.count > 1 ? "Section \(idx + 1) of \(pieces.count)" : "Document"
            let vector = embed("\(defaultTitle)\n\(piece)")
            chunks.append(ParsedChunkInput(
                chunkIndex: idx,
                text: piece,
                locator: locator,
                charOffset: 0,
                charLength: piece.count,
                heading: defaultTitle,
                embedding: vector
            ))
        }

        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: defaultTitle,
            kind: .document,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            fullText: plain
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
    }

    /// Detects OLE2 Compound File Binary Format (`D0 CF 11 E0 A1 B1 1A E1`) used by Microsoft Office
    /// to wrap password-encrypted `.docx`, `.xlsx`, and `.pptx` files (`EncryptedPackage`).
    public static func isEncryptedOfficeContainer(data: Data) -> Bool {
        guard data.count >= 8 else { return false }
        let oleMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
        return Array(data.prefix(8)) == oleMagic
    }

    /// Inspects ZIP central directory in O(entries) with zero decompression
    /// to reject decompression bombs, encrypted ZIPs, and malformed ZIPs before handing a `.docx` to AppKit's importer (S-3, P2-5, P1-11).
    public static func inspectZipArchiveForBomb(data: Data) -> String? {
        if isEncryptedOfficeContainer(data: data) {
            return "Password-protected Office document"
        }
        let bytes = Array(data)
        guard bytes.count >= 22, bytes[0] == 0x50, bytes[1] == 0x4B else {
            return "Invalid or truncated DOCX/ZIP archive"
        }

        func readUInt16LE(_ offset: Int) -> UInt16 {
            UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
        }
        func readUInt32LE(_ offset: Int) -> UInt32 {
            UInt32(bytes[offset])
                | (UInt32(bytes[offset + 1]) << 8)
                | (UInt32(bytes[offset + 2]) << 16)
                | (UInt32(bytes[offset + 3]) << 24)
        }

        var totalUncompressed: UInt64 = 0
        var totalCompressed: UInt64 = 0
        var entryCount = 0

        // Locate End of Central Directory (EOCD: 0x06054b50) scanning backward up to 65 KB.
        let searchStart = max(0, bytes.count - 65_557)
        var eocdOffset: Int?
        var pos = bytes.count - 22
        while pos >= searchStart {
            if bytes[pos] == 0x50 && bytes[pos + 1] == 0x4B && bytes[pos + 2] == 0x05 && bytes[pos + 3] == 0x06 {
                eocdOffset = pos
                break
            }
            pos -= 1
        }

        guard let eocd = eocdOffset else {
            return "Malformed ZIP archive (missing End of Central Directory)"
        }

        let cdSize = Int(readUInt32LE(eocd + 12))
        let cdOffset = Int(readUInt32LE(eocd + 16))
        guard cdOffset >= 0, cdSize > 0, cdOffset + cdSize <= bytes.count else {
            return "Malformed ZIP central directory"
        }

        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize
        while cursor + 46 <= cdEnd {
            guard bytes[cursor] == 0x50, bytes[cursor + 1] == 0x4B,
                  bytes[cursor + 2] == 0x01, bytes[cursor + 3] == 0x02 else {
                return "Corrupt ZIP central directory entry"
            }
            let flags = readUInt16LE(cursor + 8)
            if (flags & 0x0001) != 0 {
                return "Password-protected archive"
            }
            let compSize = UInt64(readUInt32LE(cursor + 20))
            let uncompSize = UInt64(readUInt32LE(cursor + 24))
            let nameLen = Int(readUInt16LE(cursor + 28))
            let extraLen = Int(readUInt16LE(cursor + 30))
            let commentLen = Int(readUInt16LE(cursor + 32))

            if uncompSize == 0xFFFF_FFFF || compSize == 0xFFFF_FFFF {
                return "Skipped ZIP64 archive exceeding safe uncompressed size limit"
            }
            // Crafted ZIP bomb spoof: compressed payload present while header claims 0 uncompressed bytes
            if uncompSize == 0 && compSize > 2 {
                return "Suspicious ZIP entry with spoofed zero uncompressed size"
            }
            totalCompressed += max(1, compSize)
            totalUncompressed += uncompSize
            entryCount += 1

            if totalUncompressed > maxArchiveUncompressedBytes {
                let mb = Double(totalUncompressed) / (1024.0 * 1024.0)
                return String(format: "Archive expands to %.1f MB (exceeds 25 MB safe limit)", mb)
            }
            if entryCount > 2_000 {
                return "Archive contains too many entries (>2,000)"
            }
            let nextCursor = cursor + 46 + nameLen + extraLen + commentLen
            guard nextCursor <= cdEnd else {
                return "Truncated ZIP central directory entry"
            }
            cursor = nextCursor
        }

        if entryCount == 0 {
            return "Empty or malformed ZIP archive"
        }
        if totalUncompressed > 5 * 1024 * 1024 && totalCompressed > 0 && (totalUncompressed / totalCompressed) > 80 {
            return "Suspicious compression ratio (\(totalUncompressed / totalCompressed)x) — skipped as decompression bomb"
        }
        return nil
    }

    // MARK: - Chunking & Text Utilities

    private struct LineSectionChunk {
        let text: String
        let lineStart: Int
        let lineEnd: Int
        let heading: String?
    }

    private static func splitSectionByWords(
        text: String,
        startLine: Int,
        endLine: Int,
        heading: String?,
        maxWords: Int,
        overlap: Int
    ) -> [LineSectionChunk] {
        let lines = text.components(separatedBy: "\n")
        let totalWords = text.split(whereSeparator: { $0.isWhitespace }).count
        if totalWords <= maxWords {
            return [LineSectionChunk(text: text, lineStart: startLine, lineEnd: endLine, heading: heading)]
        }

        var result: [LineSectionChunk] = []
        var currentLines: [String] = []
        var currentWordCount = 0
        var chunkStartLine = startLine
        var activeTableHeader: [String]?

        for (offset, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            // Detect Markdown table header + separator (`| Col1 | Col2 |` followed by `| --- | --- |`)
            if trimmed.hasPrefix("|") && trimmed.contains("|") {
                if activeTableHeader == nil, offset + 1 < lines.count {
                    let nextTrimmed = lines[offset + 1].trimmingCharacters(in: .whitespaces)
                    if nextTrimmed.hasPrefix("|") && nextTrimmed.contains("---") {
                        activeTableHeader = [line, lines[offset + 1]]
                    }
                }
            } else if trimmed.isEmpty {
                activeTableHeader = nil
            }

            let lineWords = line.split(whereSeparator: { $0.isWhitespace }).count
            if currentWordCount > 0 && currentWordCount + lineWords > maxWords {
                let chunkText = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !chunkText.isEmpty {
                    result.append(LineSectionChunk(
                        text: chunkText,
                        lineStart: chunkStartLine,
                        lineEnd: startLine + offset - 1,
                        heading: heading
                    ))
                }
                if let tblHeader = activeTableHeader, trimmed.hasPrefix("|") {
                    currentLines = tblHeader
                    chunkStartLine = startLine + offset
                } else {
                    let overlapCount = min(2, currentLines.count)
                    currentLines = Array(currentLines.suffix(overlapCount))
                    chunkStartLine = max(startLine, startLine + offset - overlapCount)
                }
                currentWordCount = currentLines.joined(separator: " ").split(whereSeparator: { $0.isWhitespace }).count
            }
            currentLines.append(line)
            currentWordCount += lineWords
        }

        let finalText = currentLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalText.isEmpty {
            result.append(LineSectionChunk(
                text: finalText,
                lineStart: chunkStartLine,
                lineEnd: endLine,
                heading: heading
            ))
        }
        return result
    }

    private static func chunkPlainText(_ text: String, maxWords: Int, overlap: Int) -> [String] {
        let paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var chunks: [String] = []
        var buffer: [String] = []
        var bufferWords = 0

        for paragraph in paragraphs {
            let pWords = paragraph.split(whereSeparator: { $0.isWhitespace })
            if pWords.count > maxWords {
                if !buffer.isEmpty {
                    chunks.append(buffer.joined(separator: "\n\n"))
                    buffer.removeAll()
                    bufferWords = 0
                }
                var idx = 0
                let step = max(20, maxWords - overlap)
                while idx < pWords.count {
                    let end = min(pWords.count, idx + maxWords)
                    chunks.append(pWords[idx..<end].joined(separator: " "))
                    if end == pWords.count { break }
                    idx += step
                }
                continue
            }

            if bufferWords > 0 && bufferWords + pWords.count > maxWords {
                chunks.append(buffer.joined(separator: "\n\n"))
                let tail = buffer.last.map { [$0] } ?? []
                buffer = tail
                bufferWords = tail.first?.split(whereSeparator: { $0.isWhitespace }).count ?? 0
            }

            buffer.append(paragraph)
            bufferWords += pWords.count
        }

        if !buffer.isEmpty {
            chunks.append(buffer.joined(separator: "\n\n"))
        }
        return chunks
    }

    /// Detects random/binary files (including misnamed `.txt` files) while permitting valid UTF-16 BOM text.
    public static func isLikelyBinaryData(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        let sample = data.prefix(4096)
        let bytes = Array(sample)

        // Allow explicit UTF-16 BOM (LE or BE) or UTF-8 BOM.
        if bytes.count >= 2 {
            if (bytes[0] == 0xFF && bytes[1] == 0xFE) || (bytes[0] == 0xFE && bytes[1] == 0xFF) {
                return false
            }
        }

        var controlCount = 0
        for b in bytes {
            if b == 0x00 { return true } // NUL byte in non-UTF16 file => binary
            if b < 0x09 || (b >= 0x0E && b <= 0x1F) || b == 0x7F {
                controlCount += 1
            }
        }
        return Double(controlCount) / Double(bytes.count) > 0.08
    }

    /// Decodes text safely without misinterpreting Latin-1 bytes as UTF-16 CJK characters.
    public static func decodeText(_ data: Data) -> String? {
        guard !data.isEmpty else { return "" }
        let bytes = Array(data.prefix(4))

        // 1. Explicit UTF-16 BOM
        if bytes.count >= 2 {
            if bytes[0] == 0xFF && bytes[1] == 0xFE {
                return String(data: data, encoding: .utf16LittleEndian)
            }
            if bytes[0] == 0xFE && bytes[1] == 0xFF {
                return String(data: data, encoding: .utf16BigEndian)
            }
        }

        // 2. Strict UTF-8 (strip optional UTF-8 BOM)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8.hasPrefix("\u{FEFF}") ? String(utf8.dropFirst()) : utf8
        }

        // 3. Foundation encoding detection with safe single-byte Western encodings preferred over UTF-16
        var converted: NSString?
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: [
                String.Encoding.windowsCP1252.rawValue,
                String.Encoding.isoLatin1.rawValue,
                String.Encoding.macOSRoman.rawValue
            ],
            .allowLossyKey: false
        ]
        let detected = NSString.stringEncoding(for: data, encodingOptions: options, convertedString: &converted, usedLossyConversion: nil)
        if detected != 0, let str = converted as String? {
            return str
        }

        // 4. Fallback to Windows-1252 / ISO-8859-1 (never UTF-16 without BOM)
        return String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func cleanWhitespace(_ text: String) -> String {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n").map {
            $0.replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
              .trimmingCharacters(in: .whitespaces)
        }
        var collapsed: [String] = []
        var blankRun = 0
        for line in lines {
            if line.isEmpty {
                blankRun += 1
                if blankRun <= 1 { collapsed.append("") }
            } else {
                blankRun = 0
                collapsed.append(line)
            }
        }
        return collapsed.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - HTML Utilities (Multiline Stripping + Full Named & Numeric Entity Decoding)

    private static func extractHTMLTag(from html: String, tag: String) -> String? {
        let pattern = "<\(tag)[^>]*>(.*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let innerRange = Range(match.range(at: 1), in: html) else {
            return nil
        }
        let decoded = decodeHTMLEntities(String(html[innerRange]))
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    /// Stack-based HTML text extractor that strips `<script>`, `<style>`, `<head>`, `<nav>`, `<footer>`,
    /// HTML comments, stylesheet-hidden classes/IDs, CSS-hidden inline styles (`display:none`,
    /// `visibility:hidden`, `opacity:0`, `font-size:0`, transparent/white color, clip/clip-path, offscreen
    /// positioning, `height:0; overflow:hidden`), and the HTML `hidden` attribute (SEC-06, P0-5).
    /// Deliberately preserves `aria-hidden="true"` elements (visible on screen) and `<header>` inside `<article>`/`<main>`.
    public static func stripHTML(_ html: String) -> String {
        // 1. Remove HTML comments first so commented-out <style> blocks or tags are ignored
        let noComments = regexReplace(html, pattern: #"<!--.*?-->"#, with: " ", options: [.dotMatchesLineSeparators])

        // 2. Collect standalone CSS classes & IDs declared hidden inside <style> blocks
        var hiddenClasses = Set<String>()
        var hiddenIds = Set<String>()
        var hiddenTagClasses = Set<String>()
        var hiddenTagIds = Set<String>()
        if let styleRegex = try? NSRegularExpression(pattern: #"<style\b[^>]*>(.*?)</style>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let fullRange = NSRange(noComments.startIndex..<noComments.endIndex, in: noComments)
            for match in styleRegex.matches(in: noComments, range: fullRange) {
                if let r = Range(match.range(at: 1), in: noComments) {
                    parseHiddenCSSRules(
                        String(noComments[r]),
                        hiddenClasses: &hiddenClasses,
                        hiddenIds: &hiddenIds,
                        hiddenTagClasses: &hiddenTagClasses,
                        hiddenTagIds: &hiddenTagIds
                    )
                }
            }
        }

        // 3. Walk tags with quote-aware tag scanning, raw-text <script>/<style> skipping, and explicit nesting stack
        let alwaysSkipTags: Set<String> = ["head", "script", "style", "noscript", "svg", "nav", "footer", "template"]
        let rawTextTags: Set<String> = ["script", "style"]
        let voidTags: Set<String> = ["area", "base", "br", "col", "embed", "hr", "img", "input", "link", "meta", "param", "source", "track", "wbr"]
        let blockTags: Set<String> = ["p", "div", "br", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "blockquote", "article", "section", "pre", "hr", "header", "main"]
        let tableCellTags: Set<String> = ["td", "th"]

        var output = ""
        output.reserveCapacity(noComments.count / 2)
        var skipStack: [String] = []
        var articleDepth = 0

        var cursor = noComments.startIndex
        while cursor < noComments.endIndex {
            if let lt = noComments[cursor...].firstIndex(of: "<") {
                if skipStack.isEmpty && lt > cursor {
                    output.append(contentsOf: noComments[cursor..<lt])
                }
                guard let gt = findHTMLTagEnd(in: noComments, from: lt) else {
                    break
                }
                let rawTag = String(noComments[noComments.index(after: lt)..<gt]).trimmingCharacters(in: .whitespacesAndNewlines)
                cursor = noComments.index(after: gt)
                guard !rawTag.isEmpty, !rawTag.hasPrefix("!"), !rawTag.hasPrefix("?") else { continue }

                let isClosing = rawTag.hasPrefix("/")
                let isSelfClosing = rawTag.hasSuffix("/")
                let body = rawTag
                    .dropFirst(isClosing ? 1 : 0)
                    .dropLast(isSelfClosing ? 1 : 0)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let tagName = body.prefix(while: { $0.isLetter || $0.isNumber || $0 == "-" }).lowercased()
                guard !tagName.isEmpty else { continue }

                // For raw-text elements (<script>, <style>), jump straight to the matching closing tag so
                // strings like `var x = "</div>"` inside JS can never prematurely pop `skipStack` (P0-5).
                if !isClosing && !isSelfClosing && rawTextTags.contains(tagName) {
                    if let closeRange = noComments.range(
                        of: "</\(tagName)",
                        options: [.caseInsensitive],
                        range: cursor..<noComments.endIndex
                    ) {
                        if let closeGT = noComments[closeRange.upperBound...].firstIndex(of: ">") {
                            cursor = noComments.index(after: closeGT)
                        } else {
                            cursor = noComments.endIndex
                        }
                    } else {
                        cursor = noComments.endIndex
                    }
                    continue
                }

                if isClosing {
                    if (tagName == "article" || tagName == "main") && articleDepth > 0 {
                        articleDepth -= 1
                    }
                    if let lastIdx = skipStack.lastIndex(of: tagName) {
                        skipStack.removeSubrange(lastIdx...)
                    }
                    if skipStack.isEmpty {
                        if tableCellTags.contains(tagName) {
                            output.append(" | ")
                        } else if blockTags.contains(tagName) {
                            output.append("\n\n")
                        }
                    }
                    continue
                }

                if !isSelfClosing && (tagName == "article" || tagName == "main") {
                    articleDepth += 1
                }

                let attrPart = String(body.dropFirst(tagName.count))
                // Skip page-level <header> and <aside> chrome outside <article>/<main>; preserve article headlines!
                let isPageChrome = ((tagName == "header" || tagName == "aside") && articleDepth == 0)
                let isHidden = alwaysSkipTags.contains(tagName)
                    || isPageChrome
                    || elementAttributesHideContent(
                        attrPart,
                        tagName: tagName,
                        hiddenClasses: hiddenClasses,
                        hiddenIds: hiddenIds,
                        hiddenTagClasses: hiddenTagClasses,
                        hiddenTagIds: hiddenTagIds
                    )

                if !skipStack.isEmpty {
                    // Track same-tag nesting inside a skipped block so closing inner tags doesn't end the skip early!
                    if !isSelfClosing && !voidTags.contains(tagName) && skipStack.last == tagName {
                        skipStack.append(tagName)
                    }
                    continue
                }

                if isHidden {
                    if !isSelfClosing && !voidTags.contains(tagName) {
                        skipStack.append(tagName)
                    }
                } else if blockTags.contains(tagName) {
                    output.append("\n\n")
                } else {
                    output.append(" ")
                }
            } else {
                if skipStack.isEmpty {
                    output.append(contentsOf: noComments[cursor...])
                }
                break
            }
        }

        let decoded = decodeHTMLEntities(output)
        return cleanWhitespace(decoded)
    }

    /// Scans forward from `<` to the closing `>`, ignoring any `>` inside single- or double-quoted attribute values.
    private static func findHTMLTagEnd(in html: String, from lt: String.Index) -> String.Index? {
        var i = html.index(after: lt)
        var activeQuote: Character? = nil
        while i < html.endIndex {
            let ch = html[i]
            if let q = activeQuote {
                if ch == q { activeQuote = nil }
            } else if ch == "\"" || ch == "'" {
                activeQuote = ch
            } else if ch == ">" {
                return i
            }
            i = html.index(after: i)
        }
        return nil
    }

    /// Strips CSS `/* ... */` comments so obfuscated declarations like `display/*x*/:none` are caught.
    private static func stripCSSComments(_ css: String) -> String {
        regexReplace(css, pattern: #"/\*.*?\*/"#, with: "", options: [.dotMatchesLineSeparators])
    }

    /// Strips conditional `@media ... { ... }` and `@supports ... { ... }` blocks with brace-depth tracking
    /// so `@media print { .article-body { display: none } }` never hides visible screen content (P0-5).
    private static func stripConditionalCSSAtRules(_ css: String) -> String {
        var out = ""
        out.reserveCapacity(css.count)
        let lower = css.lowercased()
        var idx = css.startIndex
        while idx < css.endIndex {
            if css[idx] == "@" {
                let tail = lower[idx...]
                if tail.hasPrefix("@media") || tail.hasPrefix("@supports") || tail.hasPrefix("@keyframes") || tail.hasPrefix("@container") {
                    if let openBrace = css[idx...].firstIndex(of: "{") {
                        var depth = 1
                        var j = css.index(after: openBrace)
                        while j < css.endIndex && depth > 0 {
                            if css[j] == "{" { depth += 1 }
                            else if css[j] == "}" { depth -= 1 }
                            j = css.index(after: j)
                        }
                        idx = j
                        continue
                    }
                }
            }
            out.append(css[idx])
            idx = css.index(after: idx)
        }
        return out
    }

    /// Returns true if a CSS declaration block visually conceals element content.
    private static func cssDeclarationsHideContent(_ rawDecl: String) -> Bool {
        let decl = stripCSSComments(rawDecl).lowercased()
        if decl.range(
            of: #"(?:^|[;\s])(?:display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0*(?:\.0+)?(?:\s*!important)?(?:\s*;|\s*$)|font-size\s*:\s*0+(?:\.0+)?(?:px|pt|em|rem|%)?(?:\s*!important)?(?:\s*;|\s*$)|color\s*:\s*(?:transparent|white|#fff(?:fff)?\b|rgba?\(\s*255\s*,\s*255\s*,\s*255(?:\s*,\s*[\d.]+)?\s*\)|rgba\(\s*\d+\s*,\s*\d+\s*,\s*\d+\s*,\s*0*(?:\.0+)?\s*\))|clip-path\s*:\s*inset\(\s*100%|clip\s*:\s*rect\(\s*0(?:px)?\s*,\s*0(?:px)?\s*,\s*0(?:px)?\s*,\s*0(?:px)?\s*\)|(?:text-indent|left|top)\s*:\s*-\d{3,})"#,
            options: .regularExpression
        ) != nil {
            return true
        }
        // `height: 0` paired with `overflow: hidden` collapses element to zero visible height
        let hasZeroHeight = decl.range(of: #"(?:^|[;\s])(?:max-)?height\s*:\s*0+(?:\.0+)?(?:px|pt|em|rem|%)?(?:\s*!important)?(?:\s*;|\s*$)"#, options: .regularExpression) != nil
        let hasOverflowHidden = decl.range(of: #"(?:^|[;\s])overflow(?:-[xy])?\s*:\s*hidden"#, options: .regularExpression) != nil
        if hasZeroHeight && hasOverflowHidden {
            return true
        }
        return false
    }

    private static func parseHiddenCSSRules(
        _ rawCSS: String,
        hiddenClasses: inout Set<String>,
        hiddenIds: inout Set<String>,
        hiddenTagClasses: inout Set<String>,
        hiddenTagIds: inout Set<String>
    ) {
        let css = stripConditionalCSSAtRules(stripCSSComments(rawCSS))
        guard let ruleRegex = try? NSRegularExpression(pattern: #"([^{}]+)\{([^{}]+)\}"#, options: [.dotMatchesLineSeparators]) else { return }
        let range = NSRange(css.startIndex..<css.endIndex, in: css)
        for match in ruleRegex.matches(in: css, range: range) {
            guard let selRange = Range(match.range(at: 1), in: css),
                  let declRange = Range(match.range(at: 2), in: css) else { continue }
            guard cssDeclarationsHideContent(String(css[declRange])) else { continue }
            for selector in css[selRange].split(separator: ",") {
                let s = selector.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !s.isEmpty else { continue }
                // ONLY accept standalone simple selectors: `.cls`, `#id`, `tag.cls`, or `tag#id`.
                // Reject descendant (`.post-body .ad`), compound (`.card.collapsed`), pseudo (`:hover`), or attribute selectors (P0-5).
                if s.contains(" ") || s.contains("\t") || s.contains("\n") || s.contains(">") || s.contains("+") || s.contains("~") || s.contains(":") || s.contains("[") {
                    continue
                }
                if s.hasPrefix(".") {
                    let cls = String(s.dropFirst())
                    if !cls.isEmpty && !cls.contains(".") && !cls.contains("#") {
                        hiddenClasses.insert(cls)
                    }
                } else if s.hasPrefix("#") {
                    let id = String(s.dropFirst())
                    if !id.isEmpty && !id.contains(".") && !id.contains("#") {
                        hiddenIds.insert(id)
                    }
                } else if let dot = s.firstIndex(of: "."), !s.contains("#") {
                    let tag = String(s[..<dot])
                    let cls = String(s[s.index(after: dot)...])
                    if !tag.isEmpty && !cls.isEmpty && !cls.contains(".") {
                        hiddenTagClasses.insert("\(tag).\(cls)")
                    }
                } else if let hash = s.firstIndex(of: "#"), !s.contains(".") {
                    let tag = String(s[..<hash])
                    let id = String(s[s.index(after: hash)...])
                    if !tag.isEmpty && !id.isEmpty && !id.contains("#") {
                        hiddenTagIds.insert("\(tag)#\(id)")
                    }
                }
            }
        }
    }

    /// Parses raw HTML tag attributes into `(lowercasedName, decodedValue?)` pairs so visibility checks
    /// inspect ONLY actual attribute names/values (with HTML entities decoded) and NEVER match words inside unrelated values like `title="..."`.
    private static func parseHTMLAttributes(_ raw: String) -> [(name: String, value: String?)] {
        var result: [(String, String?)] = []
        var i = raw.startIndex
        let end = raw.endIndex

        func skipWS() {
            while i < end && raw[i].isWhitespace {
                i = raw.index(after: i)
            }
        }

        while i < end {
            skipWS()
            if i >= end { break }
            let nameStart = i
            while i < end && !raw[i].isWhitespace && raw[i] != "=" && raw[i] != "/" && raw[i] != ">" {
                i = raw.index(after: i)
            }
            let name = raw[nameStart..<i].lowercased()
            if name.isEmpty {
                if i < end { i = raw.index(after: i) }
                continue
            }
            skipWS()
            if i < end && raw[i] == "=" {
                i = raw.index(after: i)
                skipWS()
                if i < end && (raw[i] == "\"" || raw[i] == "'") {
                    let quote = raw[i]
                    i = raw.index(after: i)
                    let valStart = i
                    while i < end && raw[i] != quote {
                        i = raw.index(after: i)
                    }
                    let value = decodeHTMLEntities(String(raw[valStart..<i]))
                    if i < end { i = raw.index(after: i) }
                    result.append((name, value))
                } else {
                    let valStart = i
                    while i < end && !raw[i].isWhitespace && raw[i] != ">" {
                        i = raw.index(after: i)
                    }
                    result.append((name, decodeHTMLEntities(String(raw[valStart..<i]))))
                }
            } else {
                result.append((name, nil))
            }
        }
        return result
    }

    private static func elementAttributesHideContent(
        _ attrs: String,
        tagName: String,
        hiddenClasses: Set<String>,
        hiddenIds: Set<String>,
        hiddenTagClasses: Set<String>,
        hiddenTagIds: Set<String>
    ) -> Bool {
        if attrs.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        let parsedAttrs = parseHTMLAttributes(attrs)

        // Note: `aria-hidden="true"` is intentionally NOT treated as hidden because it remains visible
        // on screen and cannot conceal stealth prompt-injection text.
        for (name, value) in parsedAttrs {
            switch name {
            case "hidden":
                // HTML boolean `hidden` attribute (standalone, hidden="", hidden="hidden", hidden="until-found")
                return true

            case "style":
                if let styleVal = value, cssDeclarationsHideContent(styleVal) {
                    return true
                }

            case "class":
                if let classVal = value?.lowercased() {
                    for cls in classVal.split(whereSeparator: { $0.isWhitespace }).map(String.init) {
                        if hiddenClasses.contains(cls)
                            || hiddenTagClasses.contains("\(tagName).\(cls)")
                            || cls == "sr-only"
                            || cls == "visually-hidden" {
                            return true
                        }
                    }
                }

            case "id":
                if let idVal = value?.lowercased().trimmingCharacters(in: .whitespacesAndNewlines), !idVal.isEmpty {
                    if hiddenIds.contains(idVal) || hiddenTagIds.contains("\(tagName)#\(idVal)") {
                        return true
                    }
                }

            default:
                continue
            }
        }
        return false
    }

    private static func regexReplace(
        _ input: String,
        pattern: String,
        with template: String,
        options: NSRegularExpression.Options
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }

    public static func decodeHTMLEntities(_ text: String) -> String {
        var s = text

        // 1. Decode numeric decimal entities (e.g. &#8211;, &#8217;, &#176;) and hex entities (&#x2019;)
        if let numRegex = try? NSRegularExpression(pattern: #"&#(?:x([0-9a-fA-F]+)|([0-9]+));"#) {
            let matches = numRegex.matches(in: s, range: NSRange(s.startIndex..<s.endIndex, in: s)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: s) else { continue }
                var scalarValue: UInt32?
                if match.range(at: 1).location != NSNotFound, let hexRange = Range(match.range(at: 1), in: s) {
                    scalarValue = UInt32(s[hexRange], radix: 16)
                } else if match.range(at: 2).location != NSNotFound, let decRange = Range(match.range(at: 2), in: s) {
                    scalarValue = UInt32(s[decRange], radix: 10)
                }
                if let code = scalarValue, let scalar = UnicodeScalar(code) {
                    s.replaceSubrange(fullRange, with: String(scalar))
                }
            }
        }

        // 2. Decode named HTML entities
        let entities: [(String, String)] = [
            ("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"),
            ("&mdash;", "—"), ("&ndash;", "–"), ("&hellip;", "…"),
            ("&lsquo;", "‘"), ("&rsquo;", "’"), ("&ldquo;", "“"), ("&rdquo;", "”"),
            ("&deg;", "°"), ("&copy;", "©"), ("&reg;", "®"), ("&trade;", "™"),
            ("&euro;", "€"), ("&pound;", "£"), ("&yen;", "¥"), ("&cent;", "¢"),
            ("&times;", "×"), ("&divide;", "÷"), ("&plusmn;", "±"), ("&bull;", "•"),
            ("&middot;", "·"), ("&laquo;", "«"), ("&raquo;", "»"),
            ("&frac12;", "½"), ("&frac14;", "¼"), ("&frac34;", "¾"),
            ("&uuml;", "ü"), ("&ouml;", "ö"), ("&auml;", "ä"), ("&Uuml;", "Ü"), ("&Ouml;", "Ö"), ("&Auml;", "Ä"),
            ("&szlig;", "ß"), ("&eacute;", "é"), ("&egrave;", "è"), ("&aacute;", "á"), ("&ntilde;", "ñ"),
            ("&amp;", "&") // Decode &amp; last so double-encoded entities stay safe
        ]
        for (entity, replacement) in entities {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        return s
    }

    // MARK: - Email Utilities (Case-Preserving Boundaries + Multi-Charset RFC 2047)

    private static func parseEmailHeaders(_ block: String) -> [String: String] {
        var headers: [String: String] = [:]
        var currentKey: String?
        for line in block.components(separatedBy: "\n") {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let key = currentKey {
                headers[key] = (headers[key] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
            } else if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
                currentKey = key
            }
        }
        return headers
    }

    private static func extractEmailBody(body: String, rawContentType: String, transferEncoding: String) -> String {
        let lowerType = rawContentType.lowercased()
        let charset = extractCharset(from: rawContentType)

        if lowerType.contains("multipart/"),
           let boundary = extractBoundary(from: rawContentType) {
            let segments = body.components(separatedBy: "--\(boundary)")
            var plainTextCandidate: String?
            var htmlCandidate: String?

            for segment in segments {
                let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty || trimmed == "--" || trimmed.hasPrefix("--") { continue }
                let normalizedSegment = segment.hasPrefix("\n") ? String(segment.dropFirst()) : segment
                let pieces = normalizedSegment.components(separatedBy: "\n\n")
                guard pieces.count >= 2 else { continue }
                let partHeaders = parseEmailHeaders(pieces[0])
                let partBody = pieces.dropFirst().joined(separator: "\n\n")
                let partRawType = partHeaders["content-type"] ?? "text/plain"
                let partLowerType = partRawType.lowercased()
                let partEnc = (partHeaders["content-transfer-encoding"] ?? "").lowercased()
                let partCharset = extractCharset(from: partRawType)
                let partDisposition = (partHeaders["content-disposition"] ?? "").lowercased()

                if partDisposition.contains("attachment") { continue }

                if partLowerType.contains("text/plain") {
                    plainTextCandidate = decodeBodyTransfer(partBody, encoding: partEnc, charset: partCharset)
                } else if partLowerType.contains("text/html") {
                    htmlCandidate = stripHTML(decodeBodyTransfer(partBody, encoding: partEnc, charset: partCharset))
                } else if partLowerType.contains("multipart/") {
                    let nested = extractEmailBody(body: partBody, rawContentType: partRawType, transferEncoding: partEnc)
                    if !nested.isEmpty { plainTextCandidate = nested }
                }
            }
            return plainTextCandidate ?? htmlCandidate ?? ""
        }

        let decoded = decodeBodyTransfer(body, encoding: transferEncoding, charset: charset)
        if lowerType.contains("text/html") {
            return stripHTML(decoded)
        }
        return decoded
    }

    private static func extractBoundary(from rawContentType: String) -> String? {
        guard let range = rawContentType.range(of: "boundary=", options: .caseInsensitive) else { return nil }
        var rest = String(rawContentType[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("\"") {
            rest.removeFirst()
            if let endQuote = rest.firstIndex(of: "\"") {
                return String(rest[..<endQuote])
            }
        }
        if let semi = rest.firstIndex(of: ";") {
            return String(rest[..<semi]).trimmingCharacters(in: .whitespaces)
        }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func extractCharset(from rawContentType: String) -> String? {
        guard let range = rawContentType.range(of: "charset=", options: .caseInsensitive) else { return nil }
        var rest = String(rawContentType[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if rest.hasPrefix("\"") {
            rest.removeFirst()
            if let endQuote = rest.firstIndex(of: "\"") {
                return String(rest[..<endQuote])
            }
        }
        if let semi = rest.firstIndex(of: ";") {
            return String(rest[..<semi]).trimmingCharacters(in: .whitespaces)
        }
        return rest.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stringEncoding(forIANACharset charset: String?) -> String.Encoding {
        guard let charset, !charset.isEmpty else { return .utf8 }
        let cfEnc = CFStringConvertIANACharSetNameToEncoding(charset as CFString)
        if cfEnc != kCFStringEncodingInvalidId {
            let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
            return String.Encoding(rawValue: nsEnc)
        }
        switch charset.lowercased() {
        case "iso-8859-1", "latin1", "latin-1": return .isoLatin1
        case "windows-1252", "cp1252": return .windowsCP1252
        default: return .utf8
        }
    }

    private static func decodeBodyTransfer(_ body: String, encoding: String, charset: String?) -> String {
        let strEncoding = stringEncoding(forIANACharset: charset)
        if encoding.contains("base64") {
            let cleaned = body.replacingOccurrences(of: #"\s+"#, with: "", options: .regularExpression)
            if let data = Data(base64Encoded: cleaned, options: .ignoreUnknownCharacters) {
                return String(data: data, encoding: strEncoding)
                    ?? decodeText(data)
                    ?? body
            }
        } else if encoding.contains("quoted-printable") {
            return decodeQuotedPrintable(body, encoding: strEncoding)
        }
        return body
    }

    private static func decodeQuotedPrintable(_ input: String, encoding: String.Encoding = .utf8) -> String {
        let softRemoved = input.replacingOccurrences(of: "=\n", with: "")
        var bytes: [UInt8] = []
        let utf8 = Array(softRemoved.utf8)
        var i = 0
        while i < utf8.count {
            if utf8[i] == 61 && i + 2 < utf8.count {
                let hex = String(bytes: [utf8[i + 1], utf8[i + 2]], encoding: .ascii) ?? ""
                if let val = UInt8(hex, radix: 16) {
                    bytes.append(val)
                    i += 3
                    continue
                }
            }
            bytes.append(utf8[i])
            i += 1
        }
        return String(bytes: bytes, encoding: encoding)
            ?? String(bytes: bytes, encoding: .utf8)
            ?? String(bytes: bytes, encoding: .isoLatin1)
            ?? softRemoved
    }

    /// Decodes RFC 2047 encoded words across ANY IANA charset (UTF-8, ISO-8859-1, Windows-1252, etc.).
    public static func decodeMIMEHeader(_ value: String) -> String {
        // Per RFC 2047 §6.2, linear whitespace between adjacent encoded-words is ignored.
        var working = regexReplace(value, pattern: #"\?=\s+=\?"#, with: "?==?", options: [])
        let pattern = #"=\?([^?]+)\?([bq])\?([^?]+)\?="#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return value }
        let matches = regex.matches(in: working, range: NSRange(working.startIndex..<working.endIndex, in: working)).reversed()
        for match in matches {
            guard let fullRange = Range(match.range, in: working),
                  let charsetRange = Range(match.range(at: 1), in: working),
                  let encRange = Range(match.range(at: 2), in: working),
                  let dataRange = Range(match.range(at: 3), in: working) else { continue }
            let charset = String(working[charsetRange])
            let enc = working[encRange].lowercased()
            let payload = String(working[dataRange])
            let strEnc = stringEncoding(forIANACharset: charset)

            let decoded: String
            if enc == "b", let data = Data(base64Encoded: payload, options: .ignoreUnknownCharacters) {
                decoded = String(data: data, encoding: strEnc) ?? decodeText(data) ?? payload
            } else {
                decoded = decodeQuotedPrintable(payload.replacingOccurrences(of: "_", with: " "), encoding: strEnc)
            }
            working.replaceSubrange(fullRange, with: decoded)
        }
        return working
    }

    private static func shortSenderName(_ from: String) -> String {
        let trimmed = from.trimmingCharacters(in: .whitespacesAndNewlines)
        if let angle = trimmed.firstIndex(of: "<") {
            let name = trimmed[..<angle].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if !name.isEmpty { return name }
        }
        return trimmed
    }

    private static func shortEmailDate(_ dateStr: String) -> String {
        let tokens = dateStr.replacingOccurrences(of: ",", with: "").split(separator: " ")
        if tokens.count >= 4 {
            return "\(tokens[1]) \(tokens[2]) \(tokens[3])"
        }
        return String(dateStr.prefix(16))
    }

    private static func formatTimestamp(_ raw: String) -> String {
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: ".")
        let noMillis = clean.components(separatedBy: ".").first ?? clean
        let parts = noMillis.components(separatedBy: ":")
        if parts.count == 3, parts[0] == "00" {
            return "\(parts[1]):\(parts[2])"
        }
        return noMillis
    }

    // MARK: - Contextual Retrieval & Cross-Format Structural Helpers

    /// Builds a compact Anthropic-style contextual envelope prepended ONLY to embedding inputs
    /// (never polluting displayed verbatim quotes) so every chunk carries document/section/author provenance.
    public static func contextualEmbedInput(
        title: String,
        kind: SourceKind,
        heading: String?,
        author: String?,
        extraMeta: String?,
        text: String
    ) -> String {
        OnDeviceEmbedder.contextualEmbedInput(
            title: title,
            kind: kind,
            heading: heading,
            author: author,
            extraMeta: extraMeta,
            text: text
        )
    }

    /// Extracts main-content HTML sections split cleanly on `<h1>`–`<h4>` headings while running full `SEC-06` hidden-text stripping.
    private static func extractHTMLSections(_ html: String, fallbackTitle: String) -> [(heading: String?, text: String)] {
        // Preserve document-level <style> blocks when narrowing to <article>/<main> so SEC-06 stylesheet-hidden rules stay 100% active!
        var styleBlocksPrefix = ""
        if let styleRegex = try? NSRegularExpression(pattern: #"<style\b[^>]*>.*?</style>"#, options: [.caseInsensitive, .dotMatchesLineSeparators]) {
            let fullRange = NSRange(html.startIndex..<html.endIndex, in: html)
            let styles = styleRegex.matches(in: html, range: fullRange).compactMap { m -> String? in
                guard let r = Range(m.range, in: html) else { return nil }
                return String(html[r])
            }
            if !styles.isEmpty {
                styleBlocksPrefix = styles.joined(separator: "\n") + "\n"
            }
        }

        // Prefer `<article>` or `<main>` when substantial to drop navigation/footer/sidebar clutter
        var sourceHTML = html
        if let mainMatch = extractTagInnerHTML(from: html, tag: "article") ?? extractTagInnerHTML(from: html, tag: "main") {
            let scopedMain = styleBlocksPrefix + mainMatch
            let strippedMain = stripHTML(scopedMain)
            if strippedMain.count >= 180 {
                sourceHTML = scopedMain
            }
        }

        // Inject heading sentinel markers INSIDE the original <h1..4> tags (preserving all attributes!)
        // so `stripHTML` still strips hidden headings (`display:none`, `hidden`, stylesheet-hidden classes).
        let marked = regexReplace(
            sourceHTML,
            pattern: #"<h([1-4])\b([^>]*)>(.*?)</h\1>"#,
            with: "<h$1$2>@@ORMMA_HEADING@@ $3 @@ORMMA_HEADING_END@@</h$1>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        )
        let stripped = stripHTML(marked)
        guard !stripped.isEmpty else { return [] }

        var sections: [(heading: String?, text: String)] = []
        var currentHeading: String?
        var buffer: [String] = []

        func flush() {
            let joined = buffer.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                sections.append((currentHeading, joined))
            }
            buffer.removeAll(keepingCapacity: true)
        }

        for para in stripped.components(separatedBy: "\n\n") {
            let trimmed = para.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.contains("@@ORMMA_HEADING@@") {
                let headingClean = trimmed
                    .replacingOccurrences(of: "@@ORMMA_HEADING@@", with: "")
                    .replacingOccurrences(of: "@@ORMMA_HEADING_END@@", with: "")
                    .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !headingClean.isEmpty && headingClean.count <= 120 {
                    flush()
                    currentHeading = headingClean
                    buffer.append(headingClean)
                    continue
                }
            }
            buffer.append(trimmed)
        }
        flush()
        return sections.isEmpty ? [(fallbackTitle, stripHTML(sourceHTML))] : sections
    }

    private static func extractTagInnerHTML(from html: String, tag: String) -> String? {
        let pattern = "<\(tag)\\b[^>]*>(.*?)</\(tag)>"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else {
            return nil
        }
        let range = NSRange(html.startIndex..<html.endIndex, in: html)
        guard let match = regex.firstMatch(in: html, range: range),
              let inner = Range(match.range(at: 1), in: html) else {
            return nil
        }
        return String(html[inner])
    }

    /// Strips common boilerplate legal/confidentiality paragraphs from emails without touching quoted reply turns below them.
    private static func stripEmailDisclaimers(_ body: String) -> String {
        let patterns = [
            #"(?im)^(?:CONFIDENTIALITY NOTICE|DISCLAIMER|PRIVILEGED AND CONFIDENTIAL)[:\s][^\n]*(?:\n(?!(?:On\s+.+wrote:|-{3,}|From:\s|>\s?|\s*$))[^\n]*)*"#,
            #"(?im)^This (?:e-?mail|message) and any attachments? (?:are|is) (?:intended solely|confidential|privileged)[^\n]*(?:\n(?!(?:On\s+.+wrote:|-{3,}|From:\s|>\s?|\s*$))[^\n]*)*"#
        ]
        var cleaned = body
        for p in patterns {
            cleaned = regexReplace(cleaned, pattern: p, with: "", options: [])
        }
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct EmailThreadTurn {
        let speaker: String?
        let isQuoted: Bool
        let text: String
    }

    /// Splits an email body into distinct speaker turns (latest message vs. quoted previous replies)
    /// so old messages never bleed into the current sender's chunk or confuse attribution.
    private static func splitEmailThreadTurns(_ body: String, primarySender: String) -> [EmailThreadTurn] {
        let lines = body.components(separatedBy: "\n")
        let quoteHeaderPattern = #"^(?:On\s+.{4,80}\s+wrote:|-{3,}\s*Original Message\s*-{3,}|From:\s+.+@.+)$"#
        guard let headerRegex = try? NSRegularExpression(pattern: quoteHeaderPattern, options: [.caseInsensitive]) else {
            return [EmailThreadTurn(speaker: primarySender.isEmpty ? nil : primarySender, isQuoted: false, text: body)]
        }

        var turns: [EmailThreadTurn] = []
        var currentSpeaker: String? = primarySender.isEmpty ? nil : primarySender
        var currentQuoted = false
        var buf: [String] = []

        func flush() {
            let joined = buf.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !joined.isEmpty {
                turns.append(EmailThreadTurn(speaker: currentSpeaker, isQuoted: currentQuoted, text: joined))
            }
            buf.removeAll(keepingCapacity: true)
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if headerRegex.firstMatch(in: trimmed, range: range) != nil {
                flush()
                currentQuoted = true
                // Extract quoted speaker name if present ("On Mon, ... Alice Smith <...> wrote:")
                if let wroteRange = trimmed.range(of: "wrote:", options: .caseInsensitive) {
                    let beforeWrote = String(trimmed[..<wroteRange.lowerBound]).trimmingCharacters(in: .whitespaces)
                    let parts = beforeWrote.components(separatedBy: ",")
                    if let last = parts.last {
                        let sp = shortSenderName(last)
                        if !sp.isEmpty && sp.count <= 50 { currentSpeaker = sp }
                    }
                } else if trimmed.lowercased().hasPrefix("from:") {
                    let sp = shortSenderName(String(trimmed.dropFirst(5)))
                    if !sp.isEmpty { currentSpeaker = sp }
                }
                continue
            }

            if currentQuoted && trimmed.hasPrefix(">") {
                let unquoted = trimmed.drop(while: { $0 == ">" || $0 == " " })
                buf.append(String(unquoted))
            } else {
                buf.append(line)
            }
        }
        flush()

        return turns.isEmpty
            ? [EmailThreadTurn(speaker: primarySender.isEmpty ? nil : primarySender, isQuoted: false, text: body)]
            : turns
    }

    private static func extractTranscriptSpeakerPrefix(from text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let prefix = String(text[..<colon]).trimmingCharacters(in: .whitespaces)
        guard prefix.count >= 2, prefix.count <= 40 else { return nil }
        let words = prefix.split(whereSeparator: { $0.isWhitespace })
        guard words.count >= 1 && words.count <= 4 else { return nil }
        // Require capitalized speaker name (e.g. "Miriam Vance:", "Host:", "Dr. Chen:")
        guard let first = prefix.first, first.isUppercase else { return nil }
        let lower = prefix.lowercased()
        if ["note", "http", "https", "warning", "tip"].contains(lower) { return nil }
        return prefix
    }

    /// Chunks text while keeping Markdown/OOXML table headers attached when a table spans multiple chunks.
    private static func chunkTextPreservingTableHeaders(_ text: String, maxWords: Int, overlap: Int) -> [String] {
        let lines = text.components(separatedBy: "\n")
        if text.split(whereSeparator: { $0.isWhitespace }).count <= maxWords {
            return [text]
        }
        let sections = splitSectionByWords(
            text: text,
            startLine: 1,
            endLine: max(1, lines.count),
            heading: nil,
            maxWords: maxWords,
            overlap: overlap
        )
        return sections.map(\.text)
    }

    // MARK: - Spreadsheets (.csv, .tsv, .xlsx), Presentations (.pptx), Books (.epub), & Images (Vision OCR)

    private static func parseSpreadsheetSafe(
        url: URL,
        ext: String,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        var sheets: [(name: String, rows: [[String]])] = []
        if ext == "xlsx" {
            if isEncryptedOfficeContainer(data: rawData) {
                return .skipped(status: .skippedEncrypted, reason: "Password-protected Excel workbook")
            }
            if let bombReason = inspectZipArchiveForBomb(data: rawData) {
                if bombReason.hasPrefix("Password-protected") {
                    return .skipped(status: .skippedEncrypted, reason: bombReason)
                }
                return .skipped(status: .skippedTooLarge, reason: bombReason)
            }
            guard let parsed = StructuredFormatParsers.parseXLSX(data: rawData) else {
                return .skipped(status: .skippedEmpty, reason: "XLSX workbook contained no readable cells")
            }
            sheets = parsed.map { ($0.name, $0.rows) }
        } else {
            guard !isLikelyBinaryData(rawData), let text = decodeText(rawData) else {
                return .skipped(status: .skippedBinary, reason: "Could not decode spreadsheet text")
            }
            let delimiter: Character = (ext == "tsv") ? "\t" : ","
            let rows = StructuredFormatParsers.parseDelimitedTable(text, delimiter: delimiter)
            guard !rows.isEmpty else {
                return .skipped(status: .skippedEmpty, reason: "Empty spreadsheet")
            }
            sheets = [(defaultTitle, rows)]
        }

        var chunks: [ParsedChunkInput] = []
        var fullParts: [String] = []
        var chunkIdx = 0
        var totalChars = 0
        var wasTruncated = false

        for sheet in sheets {
            if totalChars >= maxExtractedCharacters || chunks.count >= maxPassagesPerFile {
                wasTruncated = true
                break
            }
            let grouped = StructuredFormatParsers.chunkTabularRows(sheet.rows, maxWords: maxChunkWords)
            var sheetFull: [String] = ["--- Sheet: \(sheet.name) ---"]
            for grp in grouped {
                if chunks.count >= maxPassagesPerFile || totalChars >= maxExtractedCharacters {
                    wasTruncated = true
                    break
                }
                let locator = sheets.count > 1
                    ? "Sheet '\(sheet.name)' · Rows \(grp.startRow)–\(grp.endRow)"
                    : "Rows \(grp.startRow)–\(grp.endRow)"
                let heading = sheets.count > 1 ? "Sheet: \(sheet.name)" : defaultTitle
                let vector = embed(contextualEmbedInput(
                    title: defaultTitle,
                    kind: .spreadsheet,
                    heading: heading,
                    author: nil,
                    extraMeta: "Rows \(grp.startRow)–\(grp.endRow)",
                    text: grp.text
                ))
                chunks.append(ParsedChunkInput(
                    chunkIndex: chunkIdx,
                    text: grp.text,
                    locator: locator,
                    lineStart: grp.startRow,
                    lineEnd: grp.endRow,
                    charOffset: 0,
                    charLength: grp.text.count,
                    heading: heading,
                    embedding: vector
                ))
                sheetFull.append(grp.text)
                totalChars += grp.text.count
                chunkIdx += 1
            }
            fullParts.append(sheetFull.joined(separator: "\n"))
        }

        guard !chunks.isEmpty else {
            return .skipped(status: .skippedEmpty, reason: "Spreadsheet contained no indexable rows")
        }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: defaultTitle,
            kind: .spreadsheet,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            fullText: fullParts.joined(separator: "\n\n")
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
    }

    private static func parsePresentationSafe(
        url: URL,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        if isEncryptedOfficeContainer(data: rawData) {
            return .skipped(status: .skippedEncrypted, reason: "Password-protected PowerPoint presentation")
        }
        if let bombReason = inspectZipArchiveForBomb(data: rawData) {
            if bombReason.hasPrefix("Password-protected") {
                return .skipped(status: .skippedEncrypted, reason: bombReason)
            }
            return .skipped(status: .skippedTooLarge, reason: bombReason)
        }
        guard let slides = StructuredFormatParsers.parsePPTX(data: rawData) else {
            return .skipped(status: .skippedEmpty, reason: "Presentation contained no readable slide text")
        }

        let totalSlides = slides.count
        var chunks: [ParsedChunkInput] = []
        var fullParts: [String] = []
        var chunkIdx = 0
        var totalChars = 0
        var wasTruncated = false

        for slide in slides {
            if chunks.count >= maxPassagesPerFile || totalChars >= maxExtractedCharacters {
                wasTruncated = true
                break
            }
            var combinedSlide = slide.body
            if let notes = slide.notes, !notes.isEmpty {
                combinedSlide += "\n\nSpeaker Notes: \(notes)"
            }
            let cleaned = cleanWhitespace(combinedSlide)
            guard !cleaned.isEmpty else { continue }

            let slideHeading = slide.title.map { "Slide \(slide.slideNumber) — \($0)" } ?? "Slide \(slide.slideNumber)"
            fullParts.append("--- \(slideHeading) ---\n\(cleaned)")

            let pieces = chunkPlainText(cleaned, maxWords: maxChunkWords, overlap: overlapWords)
            for (subIdx, piece) in pieces.enumerated() {
                if chunks.count >= maxPassagesPerFile {
                    wasTruncated = true
                    break
                }
                let locator = pieces.count > 1
                    ? "Slide \(slide.slideNumber) of \(totalSlides) (Part \(subIdx + 1))"
                    : "Slide \(slide.slideNumber) of \(totalSlides)"
                let vector = embed(contextualEmbedInput(
                    title: defaultTitle,
                    kind: .presentation,
                    heading: slideHeading,
                    author: nil,
                    extraMeta: nil,
                    text: piece
                ))
                chunks.append(ParsedChunkInput(
                    chunkIndex: chunkIdx,
                    text: piece,
                    locator: locator,
                    pageNumber: slide.slideNumber,
                    charOffset: 0,
                    charLength: piece.count,
                    heading: slideHeading,
                    embedding: vector
                ))
                totalChars += piece.count
                chunkIdx += 1
            }
        }

        guard !chunks.isEmpty else {
            return .skipped(status: .skippedEmpty, reason: "Presentation contained no readable text")
        }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: slides.first?.title ?? defaultTitle,
            kind: .presentation,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            pageCount: totalSlides,
            fullText: fullParts.joined(separator: "\n\n")
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
    }

    private static func parseEPUBSafe(
        url: URL,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        if isEncryptedOfficeContainer(data: rawData) {
            return .skipped(status: .skippedEncrypted, reason: "Password-protected PowerPoint presentation")
        }
        if let bombReason = inspectZipArchiveForBomb(data: rawData) {
            if bombReason.hasPrefix("Password-protected") {
                return .skipped(status: .skippedEncrypted, reason: bombReason)
            }
            return .skipped(status: .skippedTooLarge, reason: bombReason)
        }
        guard let epub = StructuredFormatParsers.parseEPUB(data: rawData) else {
            return .skipped(status: .skippedEmpty, reason: "EPUB contained no readable chapters")
        }

        let bookTitle = epub.title ?? defaultTitle
        var chunks: [ParsedChunkInput] = []
        var fullParts: [String] = []
        var chunkIdx = 0
        var totalChars = 0
        var wasTruncated = false

        for ch in epub.chapters {
            if chunks.count >= maxPassagesPerFile || totalChars >= maxExtractedCharacters {
                wasTruncated = true
                break
            }
            let sections = extractHTMLSections(ch.html, fallbackTitle: "Chapter \(ch.index)")
            for sec in sections {
                if chunks.count >= maxPassagesPerFile || totalChars >= maxExtractedCharacters {
                    wasTruncated = true
                    break
                }
                let cleaned = cleanWhitespace(sec.text)
                guard !cleaned.isEmpty else { continue }
                let chHeading = sec.heading.map { "Chapter \(ch.index) — \($0)" } ?? "Chapter \(ch.index)"
                fullParts.append("--- \(chHeading) ---\n\(cleaned)")

                let pieces = chunkPlainText(cleaned, maxWords: maxChunkWords, overlap: max(overlapWords, 35))
                for (subIdx, piece) in pieces.enumerated() {
                    if chunks.count >= maxPassagesPerFile {
                        wasTruncated = true
                        break
                    }
                    let locator = pieces.count > 1 ? "\(chHeading) (Part \(subIdx + 1))" : chHeading
                    let vector = embed(contextualEmbedInput(
                        title: bookTitle,
                        kind: .document,
                        heading: chHeading,
                        author: epub.author,
                        extraMeta: nil,
                        text: piece
                    ))
                    chunks.append(ParsedChunkInput(
                        chunkIndex: chunkIdx,
                        text: piece,
                        locator: locator,
                        charOffset: 0,
                        charLength: piece.count,
                        heading: chHeading,
                        embedding: vector
                    ))
                    totalChars += piece.count
                    chunkIdx += 1
                }
            }
        }

        guard !chunks.isEmpty else {
            return .skipped(status: .skippedEmpty, reason: "EPUB contained no extractable text")
        }
        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: bookTitle,
            kind: .document,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            author: epub.author,
            fullText: fullParts.joined(separator: "\n\n")
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks, wasTruncated: wasTruncated))
    }

    private static func parseImageOCRSafe(
        url: URL,
        rawData: Data,
        defaultTitle: String,
        hash: String,
        modifiedAt: Date,
        fileSize: Int64,
        embed: (String) -> [Float]
    ) -> ParseOutcome {
        guard let imgSource = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(imgSource, 0, nil) else {
            return .skipped(status: .skippedEmpty, reason: "Image could not be decoded for OCR")
        }
        // Skip tiny UI icons / thumbnails so asset folders don't clutter the index
        guard cgImage.width >= 120 && cgImage.height >= 120 else {
            return .skipped(status: .skippedEmpty, reason: "Image too small for text OCR (\(cgImage.width)x\(cgImage.height))")
        }

        func runOCR(cpuOnly: Bool) throws -> String {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            if cpuOnly, let cpuDevice = MLComputeDevice.allComputeDevices.first(where: {
                if case .cpu = $0 { return true }
                return false
            }) {
                request.setComputeDevice(cpuDevice, for: .main)
            }
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            let observations = request.results ?? []
            return observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }

        var ocrText = ""
        do {
            ocrText = try runOCR(cpuOnly: false)
            if ocrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ocrText = (try? runOCR(cpuOnly: true)) ?? ""
            }
        } catch {
            do {
                ocrText = try runOCR(cpuOnly: true)
            } catch {
                return .skipped(status: .failed, reason: "Vision OCR failed: \(error.localizedDescription)")
            }
        }

        let cleaned = cleanWhitespace(ocrText)
        guard alphanumericCount(in: cleaned) >= 15 else {
            return .skipped(status: .skippedEmpty, reason: "Image contained no readable text")
        }

        let pieces = chunkPlainText(cleaned, maxWords: maxChunkWords, overlap: overlapWords)
        var chunks: [ParsedChunkInput] = []
        for (idx, piece) in pieces.enumerated() {
            let locator = pieces.count > 1 ? "Image (OCR · Part \(idx + 1))" : "Image (OCR)"
            let vector = embed(contextualEmbedInput(
                title: defaultTitle,
                kind: .image,
                heading: defaultTitle,
                author: nil,
                extraMeta: "Extracted via on-device OCR",
                text: piece
            ))
            chunks.append(ParsedChunkInput(
                chunkIndex: idx,
                text: piece,
                locator: locator,
                charOffset: 0,
                charLength: piece.count,
                heading: defaultTitle,
                embedding: vector
            ))
        }

        let doc = ParsedDocumentInput(
            path: url.standardizedFileURL.path,
            title: defaultTitle,
            kind: .image,
            contentHash: hash,
            modifiedAt: modifiedAt,
            fileSize: fileSize,
            fullText: cleaned
        )
        return .parsed(ParsedFileResult(document: doc, chunks: chunks))
    }
}
