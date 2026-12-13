import Foundation

/// Pure-Swift, bomb-safe structured parsers for OOXML (`.docx`, `.xlsx`, `.pptx`), `.epub`, and `.csv`/`.tsv`.
/// Preserves headings, tables, sheets, slides, speaker notes, and chapter structure with zero third-party dependencies.
public enum StructuredFormatParsers {

    // MARK: - Hardened XML Parsing (XXE & Entity-Expansion / Billion-Laughs Guard)

    public static let maxXMLElements = 200_000
    public static let maxXMLCharacters = 4_000_000

    /// Rejects DTD `<!ENTITY` declarations (blocking Billion Laughs & quadratic entity blowup before libxml2 runs),
    /// disables external entity resolution, and enforces hard element/character caps via a forwarding delegate.
    private static func parseXMLSafely(data: Data, delegate inner: XMLParserDelegate) -> Bool {
        // Fast scan of the XML prolog / payload for `<!ENTITY` (case-insensitive) to block entity-expansion bombs.
        if let prefixStr = String(data: data.prefix(65_536), encoding: .utf8) ?? String(data: data.prefix(65_536), encoding: .isoLatin1) {
            if prefixStr.range(of: "<!entity", options: .caseInsensitive) != nil {
                return false
            }
        }

        final class GuardDelegate: NSObject, XMLParserDelegate {
            let inner: XMLParserDelegate
            var elementCount = 0
            var charCount = 0
            var trippedLimit = false

            init(inner: XMLParserDelegate) { self.inner = inner }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                elementCount += 1
                if elementCount > StructuredFormatParsers.maxXMLElements {
                    trippedLimit = true
                    parser.abortParsing()
                    return
                }
                inner.parser?(parser, didStartElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName, attributes: attributeDict)
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                charCount += string.count
                if charCount > StructuredFormatParsers.maxXMLCharacters {
                    trippedLimit = true
                    parser.abortParsing()
                    return
                }
                inner.parser?(parser, foundCharacters: string)
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                inner.parser?(parser, didEndElement: elementName, namespaceURI: namespaceURI, qualifiedName: qName)
            }

            func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
                trippedLimit = true
                parser.abortParsing()
            }

            func parser(_ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?, systemID: String?) {
                trippedLimit = true
                parser.abortParsing()
            }
        }

        let guardDelegate = GuardDelegate(inner: inner)
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = guardDelegate
        let ok = parser.parse()
        return ok && !guardDelegate.trippedLimit
    }

    // MARK: - DOCX (`word/document.xml` + `word/footnotes.xml`)

    public struct DOCXSection: Sendable {
        public let heading: String?
        public let text: String
    }

    public struct DOCXResult: Sendable {
        public let title: String?
        public let sections: [DOCXSection]
    }

    public static func parseDOCX(data: Data) -> DOCXResult? {
        guard let entries = SafeZipArchive.listEntries(in: data),
              let docXML = SafeZipArchive.extractFile(named: "word/document.xml", from: data, entries: entries) else {
            return nil
        }

        final class DOCXDelegate: NSObject, XMLParserDelegate {
            var title: String?
            var sections: [DOCXSection] = []
            var currentHeading: String?
            var sectionBlocks: [String] = []

            var inParagraph = false
            var currentStyle: String?
            var paraText = ""

            var inTable = false
            var tableRows: [[String]] = []
            var currentRow: [String] = []
            var inCell = false
            var cellParas: [String] = []

            var inText = false

            func flushSection() {
                let joined = sectionBlocks.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joined.isEmpty {
                    sections.append(DOCXSection(heading: currentHeading, text: joined))
                }
                sectionBlocks.removeAll(keepingCapacity: true)
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "tbl":
                    inTable = true
                    tableRows = []
                case "tr":
                    if inTable { currentRow = [] }
                case "tc":
                    if inTable {
                        inCell = true
                        cellParas = []
                    }
                case "p":
                    inParagraph = true
                    currentStyle = nil
                    paraText = ""
                case "pStyle":
                    if inParagraph, let val = attributeDict["w:val"] ?? attributeDict["val"] {
                        currentStyle = val
                    }
                case "t", "instrText":
                    if local == "t" { inText = true }
                case "tab":
                    if inParagraph { paraText.append("\t") }
                case "br", "cr":
                    if inParagraph { paraText.append("\n") }
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inText && inParagraph {
                    paraText.append(string)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "t":
                    inText = false
                case "p":
                    let cleaned = paraText
                        .replacingOccurrences(of: #"[ \t]+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        if inCell {
                            cellParas.append(cleaned)
                        } else if let style = currentStyle?.lowercased(),
                                  style.hasPrefix("heading") || style == "title" || style == "subtitle" || style.hasPrefix("toc") == false && style.contains("heading") {
                            if style == "title" && title == nil {
                                title = cleaned
                            }
                            flushSection()
                            currentHeading = cleaned
                            sectionBlocks.append(cleaned)
                        } else {
                            sectionBlocks.append(cleaned)
                        }
                    }
                    inParagraph = false
                    paraText = ""
                    currentStyle = nil
                case "tc":
                    if inCell {
                        let cellText = cellParas.joined(separator: " ")
                            .replacingOccurrences(of: "|", with: "/")
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        currentRow.append(cellText)
                        cellParas = []
                        inCell = false
                    }
                case "tr":
                    if inTable && !currentRow.isEmpty {
                        if currentRow.contains(where: { !$0.isEmpty }) {
                            tableRows.append(currentRow)
                        }
                        currentRow = []
                    }
                case "tbl":
                    if inTable && !tableRows.isEmpty {
                        let formatted = StructuredFormatParsers.formatMarkdownTable(tableRows)
                        if !formatted.isEmpty {
                            sectionBlocks.append(formatted)
                        }
                    }
                    inTable = false
                    tableRows = []
                default:
                    break
                }
            }
        }

        let delegate = DOCXDelegate()
        guard parseXMLSafely(data: docXML, delegate: delegate) else { return nil }
        delegate.flushSection()

        // Optional footnotes
        if let fnXML = SafeZipArchive.extractFile(named: "word/footnotes.xml", from: data, entries: entries) {
            let fnDelegate = DOCXDelegate()
            if parseXMLSafely(data: fnXML, delegate: fnDelegate) {
                fnDelegate.flushSection()
                let fnText = fnDelegate.sections.map(\.text).joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if fnText.count >= 15 {
                    delegate.sections.append(DOCXSection(heading: "Footnotes", text: fnText))
                }
            }
        }

        guard !delegate.sections.isEmpty else { return nil }
        return DOCXResult(title: delegate.title, sections: delegate.sections)
    }

    // MARK: - XLSX (`xl/workbook.xml` + `xl/sharedStrings.xml` + `xl/worksheets/*.xml`)

    public struct XLSXSheet: Sendable {
        public let name: String
        public let rows: [[String]]
    }

    public static func parseXLSX(data: Data) -> [XLSXSheet]? {
        guard let entries = SafeZipArchive.listEntries(in: data) else { return nil }

        // 1. Parse shared strings table (if present)
        var sharedStrings: [String] = []
        if let ssData = SafeZipArchive.extractFile(named: "xl/sharedStrings.xml", from: data, entries: entries) {
            final class SSDelegate: NSObject, XMLParserDelegate {
                var strings: [String] = []
                var inSI = false
                var inT = false
                var current = ""
                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    if local == "si" { inSI = true; current = "" }
                    else if local == "t" && inSI { inT = true }
                }
                func parser(_ parser: XMLParser, foundCharacters string: String) {
                    if inT && inSI { current.append(string) }
                }
                func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    if local == "t" { inT = false }
                    else if local == "si" {
                        strings.append(current)
                        inSI = false
                    }
                }
            }
            let del = SSDelegate()
            if parseXMLSafely(data: ssData, delegate: del) { sharedStrings = del.strings }
        }

        // 2. Map relationship IDs -> worksheet paths
        var relTargets: [String: String] = [:]
        if let relsData = SafeZipArchive.extractFile(named: "xl/_rels/workbook.xml.rels", from: data, entries: entries) {
            final class RelsDel: NSObject, XMLParserDelegate {
                var map: [String: String] = [:]
                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    if local == "Relationship", let id = attributes["Id"], let target = attributes["Target"] {
                        let norm = target.hasPrefix("/") ? String(target.dropFirst()) : (target.hasPrefix("xl/") ? target : "xl/\(target)")
                        map[id] = norm
                    }
                }
            }
            let del = RelsDel()
            if parseXMLSafely(data: relsData, delegate: del) { relTargets = del.map }
        }

        // 3. Read sheet names and order from `xl/workbook.xml`
        var sheetSpecs: [(name: String, path: String)] = []
        if let wbData = SafeZipArchive.extractFile(named: "xl/workbook.xml", from: data, entries: entries) {
            final class WBDel: NSObject, XMLParserDelegate {
                var specs: [(String, String)] = []
                let rels: [String: String]
                init(rels: [String: String]) { self.rels = rels }
                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    if local == "sheet", let name = attributes["name"] {
                        let rid = attributes["r:id"] ?? attributes["id"] ?? ""
                        if let path = rels[rid] {
                            specs.append((name, path))
                        }
                    }
                }
            }
            let del = WBDel(rels: relTargets)
            if parseXMLSafely(data: wbData, delegate: del) { sheetSpecs = del.specs }
        }

        // Fallback if workbook.xml didn't map rels: enumerate xl/worksheets/sheet*.xml
        if sheetSpecs.isEmpty {
            let wsEntries = entries
                .filter { $0.name.lowercased().hasPrefix("xl/worksheets/sheet") && $0.name.lowercased().hasSuffix(".xml") }
                .sorted { numericNameOrder($0.name, $1.name) }
            for (idx, e) in wsEntries.enumerated() {
                sheetSpecs.append(("Sheet \(idx + 1)", e.name))
            }
        }

        var sheets: [XLSXSheet] = []
        for spec in sheetSpecs.prefix(20) {
            guard let wsData = SafeZipArchive.extractFile(named: spec.path, from: data, entries: entries) else { continue }
            let rows = parseXLSXWorksheet(wsData, sharedStrings: sharedStrings)
            if !rows.isEmpty {
                sheets.append(XLSXSheet(name: spec.name, rows: rows))
            }
        }
        return sheets.isEmpty ? nil : sheets
    }

    private static func parseXLSXWorksheet(_ xmlData: Data, sharedStrings: [String]) -> [[String]] {
        final class WSDelegate: NSObject, XMLParserDelegate {
            let sharedStrings: [String]
            var rows: [[String]] = []
            var currentRowMap: [Int: String] = [:]
            var maxColInRow = -1

            var inRow = false
            var inCell = false
            var cellColIndex = 0
            var cellType = ""
            var inValue = false
            var inInlineText = false
            var cellBuf = ""

            init(sharedStrings: [String]) { self.sharedStrings = sharedStrings }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "row":
                    inRow = true
                    currentRowMap = [:]
                    maxColInRow = -1
                case "c":
                    if inRow {
                        inCell = true
                        cellType = attributes["t"] ?? ""
                        cellBuf = ""
                        if let ref = attributes["r"], let col = StructuredFormatParsers.columnIndex(fromCellRef: ref) {
                            cellColIndex = col
                        } else {
                            cellColIndex = maxColInRow + 1
                        }
                    }
                case "v":
                    if inCell { inValue = true }
                case "t":
                    if inCell && cellType == "inlineStr" { inInlineText = true }
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inValue || inInlineText {
                    cellBuf.append(string)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                switch local {
                case "v":
                    inValue = false
                case "t":
                    inInlineText = false
                case "c":
                    if inCell {
                        let resolved: String
                        let trimmed = cellBuf.trimmingCharacters(in: .whitespacesAndNewlines)
                        if cellType == "s", let idx = Int(trimmed), idx >= 0, idx < sharedStrings.count {
                            resolved = sharedStrings[idx]
                        } else if cellType == "b" {
                            resolved = trimmed == "1" ? "TRUE" : "FALSE"
                        } else {
                            resolved = trimmed
                        }
                        let cleanVal = resolved
                            .replacingOccurrences(of: "\r\n", with: " ")
                            .replacingOccurrences(of: "\n", with: " ")
                            .replacingOccurrences(of: "|", with: "/")
                            .trimmingCharacters(in: .whitespaces)
                        if !cleanVal.isEmpty && cellColIndex < 64 {
                            currentRowMap[cellColIndex] = cleanVal
                            maxColInRow = max(maxColInRow, cellColIndex)
                        }
                        inCell = false
                    }
                case "row":
                    if inRow && maxColInRow >= 0 && rows.count < 2_500 {
                        var arr = [String](repeating: "", count: maxColInRow + 1)
                        for (c, v) in currentRowMap where c < arr.count {
                            arr[c] = v
                        }
                        rows.append(arr)
                    }
                    inRow = false
                default:
                    break
                }
            }
        }

        let del = WSDelegate(sharedStrings: sharedStrings)
        guard parseXMLSafely(data: xmlData, delegate: del) else { return [] }
        return del.rows
    }

    private static func columnIndex(fromCellRef ref: String) -> Int? {
        var col = 0
        var sawLetter = false
        for scalar in ref.unicodeScalars {
            if scalar.value >= 65 && scalar.value <= 90 {
                sawLetter = true
                col = col * 26 + Int(scalar.value - 64)
            } else if scalar.value >= 97 && scalar.value <= 122 {
                sawLetter = true
                col = col * 26 + Int(scalar.value - 96)
            } else {
                break
            }
        }
        return sawLetter ? max(0, col - 1) : nil
    }

    // MARK: - CSV / TSV (RFC 4180 Quote-Aware)

    public static func parseDelimitedTable(_ text: String, delimiter: Character) -> [[String]] {
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var rows: [[String]] = []
        var currentRow: [String] = []
        var currentField = ""
        var inQuotes = false
        let chars = Array(normalized)
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inQuotes {
                if ch == "\"" {
                    if i + 1 < chars.count && chars[i + 1] == "\"" {
                        currentField.append("\"")
                        i += 2
                        continue
                    } else {
                        inQuotes = false
                    }
                } else {
                    currentField.append(ch == "\n" ? " " : ch)
                }
            } else {
                if ch == "\"" && currentField.isEmpty {
                    inQuotes = true
                } else if ch == delimiter {
                    currentRow.append(currentField.trimmingCharacters(in: .whitespaces))
                    currentField = ""
                } else if ch == "\n" {
                    currentRow.append(currentField.trimmingCharacters(in: .whitespaces))
                    currentField = ""
                    if currentRow.contains(where: { !$0.isEmpty }) {
                        rows.append(currentRow)
                    }
                    currentRow = []
                    if rows.count >= 2_500 { break }
                } else {
                    currentField.append(ch)
                }
            }
            i += 1
        }
        if !currentField.isEmpty || !currentRow.isEmpty {
            currentRow.append(currentField.trimmingCharacters(in: .whitespaces))
            if currentRow.contains(where: { !$0.isEmpty }) {
                rows.append(currentRow)
            }
        }
        return rows
    }

    // MARK: - PPTX (`ppt/slides/slide*.xml` + `ppt/notesSlides/notesSlide*.xml`)

    public struct PPTXSlide: Sendable {
        public let slideNumber: Int
        public let title: String?
        public let body: String
        public let notes: String?
    }

    public static func parsePPTX(data: Data) -> [PPTXSlide]? {
        guard let entries = SafeZipArchive.listEntries(in: data) else { return nil }
        let slideEntries = entries
            .filter { $0.name.lowercased().hasPrefix("ppt/slides/slide") && $0.name.lowercased().hasSuffix(".xml") }
            .sorted { numericNameOrder($0.name, $1.name) }
        guard !slideEntries.isEmpty else { return nil }

        func extractSlideLines(from xmlData: Data) -> [String] {
            final class SlideDel: NSObject, XMLParserDelegate {
                var lines: [String] = []
                var inP = false
                var inT = false
                var inTable = false
                var rowCells: [String] = []
                var inCell = false
                var cellBuf = ""
                var pBuf = ""

                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    switch local {
                    case "tbl": inTable = true
                    case "tr": if inTable { rowCells = [] }
                    case "tc": if inTable { inCell = true; cellBuf = "" }
                    case "p": inP = true; pBuf = ""
                    case "t": if inP { inT = true }
                    case "br": if inP { pBuf.append(" ") }
                    default: break
                    }
                }
                func parser(_ parser: XMLParser, foundCharacters string: String) {
                    if inT && inP { pBuf.append(string) }
                }
                func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    switch local {
                    case "t": inT = false
                    case "p":
                        let clean = pBuf.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty {
                            if inCell {
                                cellBuf = cellBuf.isEmpty ? clean : "\(cellBuf) \(clean)"
                            } else {
                                lines.append(clean)
                            }
                        }
                        inP = false
                    case "tc":
                        if inCell {
                            rowCells.append(cellBuf.replacingOccurrences(of: "|", with: "/"))
                            inCell = false
                        }
                    case "tr":
                        if inTable && rowCells.contains(where: { !$0.isEmpty }) {
                            lines.append(rowCells.joined(separator: " | "))
                        }
                    case "tbl":
                        inTable = false
                    default: break
                    }
                }
            }
            let del = SlideDel()
            guard parseXMLSafely(data: xmlData, delegate: del) else { return [] }
            return del.lines
        }

        var slides: [PPTXSlide] = []
        for (idx, entry) in slideEntries.prefix(150).enumerated() {
            guard let xmlData = SafeZipArchive.extractEntry(entry, from: data) else { continue }
            let lines = extractSlideLines(from: xmlData)
            let slideNum = extractTrailingNumber(from: entry.name) ?? (idx + 1)

            // Optional matching speaker notes slide
            var notesText: String?
            if let notesData = SafeZipArchive.extractFile(named: "ppt/notesSlides/notesSlide\(slideNum).xml", from: data, entries: entries) {
                let nLines = extractSlideLines(from: notesData).filter { line in
                    // Drop bare slide-number placeholder
                    Int(line.trimmingCharacters(in: .whitespaces)) == nil
                }
                let joinedNotes = nLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                if !joinedNotes.isEmpty {
                    notesText = joinedNotes
                }
            }

            let title = lines.first.flatMap { $0.count <= 100 ? $0 : nil }
            let body = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            if !body.isEmpty || notesText != nil {
                slides.append(PPTXSlide(slideNumber: slideNum, title: title, body: body, notes: notesText))
            }
        }
        return slides.isEmpty ? nil : slides
    }

    // MARK: - EPUB (`META-INF/container.xml` -> `.opf` Spine -> Chapters)

    public struct EPUBChapter: Sendable {
        public let index: Int
        public let html: String
    }

    public struct EPUBResult: Sendable {
        public let title: String?
        public let author: String?
        public let chapters: [EPUBChapter]
    }

    public static func parseEPUB(data: Data) -> EPUBResult? {
        guard let entries = SafeZipArchive.listEntries(in: data) else { return nil }

        // 1. Locate .opf path from META-INF/container.xml
        var opfPath: String?
        if let containerData = SafeZipArchive.extractFile(named: "META-INF/container.xml", from: data, entries: entries) {
            final class ContainerDel: NSObject, XMLParserDelegate {
                var fullPath: String?
                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init) ?? elementName
                    if local == "rootfile", let fp = attributes["full-path"], !fp.isEmpty {
                        fullPath = fp
                    }
                }
            }
            let del = ContainerDel()
            if parseXMLSafely(data: containerData, delegate: del) { opfPath = del.fullPath }
        }
        if opfPath == nil {
            opfPath = entries.first(where: { $0.name.lowercased().hasSuffix(".opf") })?.name
        }

        var bookTitle: String?
        var bookAuthor: String?
        var chapterPaths: [String] = []

        if let opfPath, let opfData = SafeZipArchive.extractFile(named: opfPath, from: data, entries: entries) {
            let baseDir: String = {
                if let slash = opfPath.lastIndex(of: "/") {
                    return String(opfPath[...slash])
                }
                return ""
            }()

            final class OPFDel: NSObject, XMLParserDelegate {
                var title: String?
                var author: String?
                var manifest: [String: (href: String, mediaType: String)] = [:]
                var spineIds: [String] = []
                var currentTag: String?
                var buf = ""

                func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes: [String: String] = [:]) {
                    let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
                    currentTag = local
                    buf = ""
                    if local == "item", let id = attributes["id"], let href = attributes["href"] {
                        manifest[id] = (href, attributes["media-type"] ?? "")
                    } else if local == "itemref", let idref = attributes["idref"] {
                        spineIds.append(idref)
                    }
                }
                func parser(_ parser: XMLParser, foundCharacters string: String) {
                    if currentTag == "title" || currentTag == "creator" {
                        buf.append(string)
                    }
                }
                func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                    let local = elementName.split(separator: ":").last.map(String.init)?.lowercased() ?? elementName.lowercased()
                    let trimmed = buf.trimmingCharacters(in: .whitespacesAndNewlines)
                    if local == "title" && title == nil && !trimmed.isEmpty { title = trimmed }
                    if local == "creator" && author == nil && !trimmed.isEmpty { author = trimmed }
                    currentTag = nil
                }
            }
            let del = OPFDel()
            if parseXMLSafely(data: opfData, delegate: del) {
                bookTitle = del.title
                bookAuthor = del.author
                for idref in del.spineIds {
                    if let item = del.manifest[idref],
                       item.mediaType.contains("html") || item.href.lowercased().hasSuffix(".xhtml") || item.href.lowercased().hasSuffix(".html") || item.href.lowercased().hasSuffix(".htm") {
                        let decodedHref = item.href.removingPercentEncoding ?? item.href
                        chapterPaths.append(baseDir + decodedHref)
                    }
                }
            }
        }

        if chapterPaths.isEmpty {
            chapterPaths = entries
                .filter {
                    let l = $0.name.lowercased()
                    return (l.hasSuffix(".xhtml") || l.hasSuffix(".html") || l.hasSuffix(".htm"))
                        && !l.contains("nav") && !l.contains("toc")
                }
                .sorted { numericNameOrder($0.name, $1.name) }
                .map(\.name)
        }

        var chapters: [EPUBChapter] = []
        for (idx, path) in chapterPaths.prefix(120).enumerated() {
            guard let chData = SafeZipArchive.extractFile(named: path, from: data, entries: entries),
                  let html = String(data: chData, encoding: .utf8) ?? String(data: chData, encoding: .isoLatin1),
                  !html.isEmpty else { continue }
            chapters.append(EPUBChapter(index: idx + 1, html: html))
        }
        guard !chapters.isEmpty else { return nil }
        return EPUBResult(title: bookTitle, author: bookAuthor, chapters: chapters)
    }

    // MARK: - Formatting & Sorting Helpers

    public static func formatMarkdownTable(_ rows: [[String]]) -> String {
        guard !rows.isEmpty else { return "" }
        let maxCols = rows.map(\.count).max() ?? 0
        guard maxCols > 0 else { return "" }
        var lines: [String] = []
        for (idx, row) in rows.enumerated() {
            var padded = row
            while padded.count < maxCols { padded.append("") }
            lines.append("| " + padded.joined(separator: " | ") + " |")
            if idx == 0 && rows.count >= 2 {
                lines.append("| " + Array(repeating: "---", count: maxCols).joined(separator: " | ") + " |")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Chunks a tabular dataset into ~maxWords chunks where EVERY row explicitly binds each cell
    /// to its column header (`Row N — Col1: Val1 | Col2: Val2`), making every single row 100%
    /// self-contained for lexical search, dense embedding, cross-encoder reranking, and sentence citations.
    public static func chunkTabularRows(
        _ rows: [[String]],
        maxWords: Int = 180
    ) -> [(startRow: Int, endRow: Int, text: String)] {
        guard !rows.isEmpty else { return [] }
        let headerRow = rows[0].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if rows.count == 1 {
            return [(1, 1, headerRow.joined(separator: " | "))]
        }

        let headerLine = "Columns: " + headerRow.filter { !$0.isEmpty }.joined(separator: " | ")
        let headerWords = headerLine.split(whereSeparator: { $0.isWhitespace }).count

        var chunks: [(Int, Int, String)] = []
        var buf: [String] = [headerLine]
        var bufWords = headerWords
        var chunkStart = 2

        for idx in 1..<rows.count {
            let rowNumber = idx + 1
            let row = rows[idx]
            var pairs: [String] = []
            let colCount = max(headerRow.count, row.count)
            for c in 0..<colCount {
                let val = c < row.count ? row[c].trimmingCharacters(in: .whitespacesAndNewlines) : ""
                guard !val.isEmpty else { continue }
                let colName = (c < headerRow.count && !headerRow[c].isEmpty) ? headerRow[c] : "Column \(c + 1)"
                pairs.append("\(colName): \(val)")
            }
            guard !pairs.isEmpty else { continue }
            let line = "Row \(rowNumber) — " + pairs.joined(separator: " | ")
            let lw = max(1, line.split(whereSeparator: { $0.isWhitespace }).count)

            if buf.count > 1 && bufWords + lw > maxWords {
                chunks.append((chunkStart, rowNumber - 1, buf.joined(separator: "\n")))
                buf = [headerLine]
                bufWords = headerWords
                chunkStart = rowNumber
            }
            buf.append(line)
            bufWords += lw
        }

        if buf.count > 1 {
            chunks.append((chunkStart, rows.count, buf.joined(separator: "\n")))
        }
        return chunks
    }

    private static func extractTrailingNumber(from path: String) -> Int? {
        let base = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        let digits = base.reversed().prefix(while: { $0.isNumber }).reversed()
        return Int(String(digits))
    }

    private static func numericNameOrder(_ a: String, _ b: String) -> Bool {
        if let na = extractTrailingNumber(from: a), let nb = extractTrailingNumber(from: b), na != nb {
            return na < nb
        }
        return a.localizedStandardCompare(b) == .orderedAscending
    }
}
