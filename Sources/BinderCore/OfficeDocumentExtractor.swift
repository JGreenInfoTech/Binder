import Foundation
import zlib

public struct ExtractedOfficeDocument: Sendable, Equatable {
    public var format: String // "xlsx" | "docx"
    public var text: String
    public var truncated: Bool

    public init(format: String, text: String, truncated: Bool = false) {
        self.format = format
        self.text = text
        self.truncated = truncated
    }
}

/// Pure-Swift, zero-dependency extractor for OpenXML spreadsheets (`.xlsx`) and documents (`.docx`).
/// Reads ZIP archives directly in memory with strict archive, entry, and output limits to prevent zip bombs.
public enum OfficeDocumentExtractor {
    public static let maxArchiveBytes: Int64 = 25 * 1024 * 1024 // 25 MB
    public static let maxEntryBytes: Int = 10 * 1024 * 1024     // 10 MB per XML entry
    public static let maxOutputChars: Int = 120_000             // ~40k tokens
    public static let maxColumnsPerRow: Int = 50

    public static let supportedExtensions: Set<String> = ["xlsx", "docx"]

    public static func extract(from url: URL, maxOutputChars: Int = OfficeDocumentExtractor.maxOutputChars) -> ExtractedOfficeDocument? {
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return nil }

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              size > 0, size <= maxArchiveBytes,
              let data = try? Data(contentsOf: url),
              let archive = ZipArchive(data: data, maxEntryBytes: maxEntryBytes) else {
            return nil
        }

        switch ext {
        case "xlsx":
            return extractXLSX(archive: archive, filename: url.lastPathComponent, maxOutputChars: maxOutputChars)
        case "docx":
            return extractDOCX(archive: archive, filename: url.lastPathComponent, maxOutputChars: maxOutputChars)
        default:
            return nil
        }
    }

    // MARK: - XLSX Extraction

    private static func extractXLSX(archive: ZipArchive, filename: String, maxOutputChars: Int) -> ExtractedOfficeDocument? {
        let workbookInfo: WorkbookInfo
        if let wbData = archive.readEntry("xl/workbook.xml") {
            let rels = archive.readEntry("xl/_rels/workbook.xml.rels").map(parseRelationships) ?? [:]
            workbookInfo = parseWorkbook(data: wbData, relationships: rels)
        } else {
            workbookInfo = WorkbookInfo(sheets: [], use1904Dates: false)
        }

        var sheetSpecs = workbookInfo.sheets
        if sheetSpecs.isEmpty {
            let fallbackPaths = archive.entryPaths
                .filter { $0.lowercased().hasPrefix("xl/worksheets/sheet") && $0.lowercased().hasSuffix(".xml") }
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            sheetSpecs = fallbackPaths.enumerated().map { idx, path in
                SheetSpec(name: "Sheet\(idx + 1)", path: path, hidden: false)
            }
        }
        guard !sheetSpecs.isEmpty else { return nil }

        let sharedStrings: [String]
        if let ssData = archive.readEntry("xl/sharedStrings.xml") {
            sharedStrings = parseSharedStrings(data: ssData)
        } else {
            sharedStrings = []
        }

        let dateStyleIndices: Set<Int>
        if let stylesData = archive.readEntry("xl/styles.xml") {
            dateStyleIndices = parseDateStyleIndices(data: stylesData)
        } else {
            dateStyleIndices = []
        }

        struct RenderedSheet {
            let name: String
            let hidden: Bool
            let totalRows: Int
            let renderedRows: Int
            let maxCols: Int
            let body: String
            let truncated: Bool
        }

        let charBudget = max(200, maxOutputChars)
        var usedChars = 0
        var truncated = false
        var renderedSheets: [RenderedSheet] = []
        var skippedSheets: [String] = []

        for spec in sheetSpecs {
            guard let sheetData = archive.readEntry(spec.path) else {
                skippedSheets.append(spec.name)
                continue
            }
            if truncated {
                skippedSheets.append(spec.name)
                continue
            }

            let parsedRows = parseWorksheet(
                data: sheetData,
                sharedStrings: sharedStrings,
                dateStyleIndices: dateStyleIndices,
                use1904Dates: workbookInfo.use1904Dates,
                maxColumns: maxColumnsPerRow
            )

            let nonEmptyRows = parsedRows.filter { row in
                row.contains { !$0.isEmpty }
            }

            guard !nonEmptyRows.isEmpty else {
                renderedSheets.append(RenderedSheet(
                    name: spec.name,
                    hidden: spec.hidden,
                    totalRows: 0,
                    renderedRows: 0,
                    maxCols: 0,
                    body: "_(empty sheet)_",
                    truncated: false
                ))
                continue
            }

            let maxCols = min(maxColumnsPerRow, nonEmptyRows.map(\.count).max() ?? 0)
            var lines: [String] = []
            var sheetTruncated = false
            var renderedCount = 0

            for (rowIdx, row) in nonEmptyRows.enumerated() {
                let padded = (0..<maxCols).map { col -> String in
                    col < row.count ? escapeMarkdownCell(row[col]) : ""
                }
                let line = "| " + padded.joined(separator: " | ") + " |"
                let sepLine = rowIdx == 0 ? "| " + Array(repeating: "---", count: maxCols).joined(separator: " | ") + " |" : nil
                let addedLen = line.count + 1 + (sepLine.map { $0.count + 1 } ?? 0)

                if usedChars + addedLen > charBudget && rowIdx > 0 {
                    truncated = true
                    sheetTruncated = true
                    break
                }

                lines.append(line)
                if let sepLine { lines.append(sepLine) }
                usedChars += addedLen
                renderedCount += 1

                if usedChars >= charBudget {
                    if rowIdx + 1 < nonEmptyRows.count {
                        truncated = true
                        sheetTruncated = true
                    }
                    break
                }
            }

            var sheetBody = lines.joined(separator: "\n")
            if sheetTruncated {
                sheetBody += "\n_[Sheet truncated: showed \(renderedCount) of \(nonEmptyRows.count) rows]_"
            }

            renderedSheets.append(RenderedSheet(
                name: spec.name,
                hidden: spec.hidden,
                totalRows: nonEmptyRows.count,
                renderedRows: renderedCount,
                maxCols: maxCols,
                body: sheetBody,
                truncated: sheetTruncated
            ))
        }

        guard !renderedSheets.isEmpty else { return nil }

        let sheetSummaries = renderedSheets.map { sheet -> String in
            let hiddenTag = sheet.hidden ? ", hidden" : ""
            if sheet.totalRows == 0 {
                return "\(sheet.name) (empty\(hiddenTag))"
            } else if sheet.truncated {
                return "\(sheet.name) (\(sheet.renderedRows)/\(sheet.totalRows) rows\(hiddenTag))"
            } else {
                return "\(sheet.name) (\(sheet.totalRows) rows\(hiddenTag))"
            }
        } + skippedSheets.map { "\($0) (omitted)" }

        var parts: [String] = [
            "Workbook: \(filename)",
            "Sheets (\(renderedSheets.count) of \(sheetSpecs.count) included): \(sheetSummaries.joined(separator: ", "))"
        ]

        for sheet in renderedSheets {
            let hiddenSuffix = sheet.hidden ? " [hidden]" : ""
            let dims = sheet.totalRows == 0 ? "empty" : "\(sheet.totalRows) rows × \(sheet.maxCols) cols"
            parts.append("\n## Sheet: \(sheet.name)\(hiddenSuffix) (\(dims))\n\(sheet.body)")
        }

        if truncated {
            parts.append("\n_[Workbook output truncated at ~\(charBudget) characters (\(renderedSheets.count) of \(sheetSpecs.count) sheets shown)]_")
        }

        return ExtractedOfficeDocument(
            format: "xlsx",
            text: parts.joined(separator: "\n"),
            truncated: truncated
        )
    }

    // MARK: - DOCX Extraction

    private static func extractDOCX(archive: ZipArchive, filename: String, maxOutputChars: Int) -> ExtractedOfficeDocument? {
        guard let docData = archive.readEntry("word/document.xml") else { return nil }
        let blocks = parseWordDocument(data: docData)
        guard !blocks.isEmpty else { return nil }

        let charBudget = max(200, maxOutputChars)
        var kept: [String] = []
        var used = 0
        var truncated = false

        for block in blocks {
            let addLen = block.count + 2
            if used + addLen > charBudget && !kept.isEmpty {
                truncated = true
                break
            }
            if block.count > charBudget && kept.isEmpty {
                kept.append(String(block.prefix(charBudget)))
                truncated = true
                break
            }
            kept.append(block)
            used += addLen
        }

        var output = "Document: \(filename)\n\n" + kept.joined(separator: "\n\n")
        if truncated {
            output += "\n\n_[Document output truncated at ~\(charBudget) characters]_"
        }
        return ExtractedOfficeDocument(format: "docx", text: output, truncated: truncated)
    }

    // MARK: - XML Helpers

    private struct SheetSpec {
        let name: String
        let path: String
        let hidden: Bool
    }

    private struct WorkbookInfo {
        let sheets: [SheetSpec]
        let use1904Dates: Bool
    }

    private static func localName(_ name: String) -> String {
        if let idx = name.lastIndex(of: ":") {
            return String(name[name.index(after: idx)...])
        }
        return name
    }

    private static func attribute(_ attrs: [String: String], local target: String) -> String? {
        if let direct = attrs[target] { return direct }
        for (k, v) in attrs where localName(k) == target {
            return v
        }
        return nil
    }

    private static func parseRelationships(data: Data) -> [String: String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var rels: [String: String] = [:]
            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                guard OfficeDocumentExtractor.localName(elementName) == "Relationship",
                      let id = attributeDict["Id"],
                      let target = attributeDict["Target"] else { return }
                let normalized: String
                if target.hasPrefix("/") {
                    normalized = String(target.dropFirst())
                } else if target.hasPrefix("xl/") {
                    normalized = target
                } else {
                    normalized = "xl/" + target
                }
                rels[id] = normalized
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rels
    }

    private static func parseWorkbook(data: Data, relationships: [String: String]) -> WorkbookInfo {
        final class Delegate: NSObject, XMLParserDelegate {
            let relationships: [String: String]
            var sheets: [SheetSpec] = []
            var use1904Dates = false

            init(relationships: [String: String]) {
                self.relationships = relationships
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = OfficeDocumentExtractor.localName(elementName)
                if local == "workbookPr" {
                    if let d1904 = attributeDict["date1904"], d1904 == "1" || d1904.lowercased() == "true" {
                        use1904Dates = true
                    }
                } else if local == "sheet",
                          let name = attributeDict["name"] {
                    let relID = attributeDict["r:id"] ?? OfficeDocumentExtractor.attribute(attributeDict, local: "id")
                    let path = relID.flatMap { relationships[$0] } ?? "xl/worksheets/sheet\(sheets.count + 1).xml"
                    let state = attributeDict["state"]?.lowercased()
                    let hidden = (state == "hidden" || state == "veryhidden")
                    sheets.append(SheetSpec(name: name, path: path, hidden: hidden))
                }
            }
        }
        let delegate = Delegate(relationships: relationships)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return WorkbookInfo(sheets: delegate.sheets, use1904Dates: delegate.use1904Dates)
    }

    private static func parseSharedStrings(data: Data) -> [String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var strings: [String] = []
            private var inSI = false
            private var inText = false
            private var phoneticDepth = 0
            private var buffer = ""

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = OfficeDocumentExtractor.localName(elementName)
                if local == "si" {
                    inSI = true
                    buffer = ""
                } else if local == "rPh" {
                    phoneticDepth += 1
                } else if local == "t" && inSI && phoneticDepth == 0 {
                    inText = true
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inText {
                    buffer.append(string)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = OfficeDocumentExtractor.localName(elementName)
                if local == "t" {
                    inText = false
                } else if local == "rPh" {
                    phoneticDepth = max(0, phoneticDepth - 1)
                } else if local == "si" {
                    strings.append(buffer)
                    inSI = false
                    inText = false
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.strings
    }

    private static func parseDateStyleIndices(data: Data) -> Set<Int> {
        final class Delegate: NSObject, XMLParserDelegate {
            private let builtInDateIDs: Set<Int> = Set(14...22).union([45, 46, 47])
            private var customDateIDs: Set<Int> = []
            private var inCellXfs = false
            private var xfIndex = 0
            var dateStyleIndices: Set<Int> = []

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = OfficeDocumentExtractor.localName(elementName)
                if local == "numFmt",
                   let idStr = attributeDict["numFmtId"], let numFmtID = Int(idStr),
                   let code = attributeDict["formatCode"],
                   OfficeDocumentExtractor.isDateFormatCode(code) {
                    customDateIDs.insert(numFmtID)
                } else if local == "cellXfs" {
                    inCellXfs = true
                    xfIndex = 0
                } else if local == "xf" && inCellXfs {
                    if let idStr = attributeDict["numFmtId"], let numFmtID = Int(idStr),
                       builtInDateIDs.contains(numFmtID) || customDateIDs.contains(numFmtID) {
                        dateStyleIndices.insert(xfIndex)
                    }
                    xfIndex += 1
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                if OfficeDocumentExtractor.localName(elementName) == "cellXfs" {
                    inCellXfs = false
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.dateStyleIndices
    }

    private static func isDateFormatCode(_ code: String) -> Bool {
        // Strip quoted literals and bracketed conditions/locales before checking date tokens.
        var stripped = ""
        var inQuotes = false
        var inBrackets = false
        for ch in code {
            if ch == "\"" { inQuotes.toggle(); continue }
            if !inQuotes {
                if ch == "[" { inBrackets = true; continue }
                if ch == "]" { inBrackets = false; continue }
                if !inBrackets { stripped.append(ch) }
            }
        }
        let lower = stripped.lowercased()
        let hasDateToken = lower.contains("yy") || lower.contains("dd")
        let hasNumericPlaceholders = lower.contains("0") || lower.contains("#")
        return hasDateToken && !hasNumericPlaceholders
    }

    private static func formatExcelSerialDate(_ serial: Double, use1904: Bool) -> String? {
        guard serial >= 1 && serial < 2958466 else { return nil } // 1900..9999
        let days = Int(floor(serial))
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        if use1904 {
            components.year = 1904
            components.month = 1
            components.day = 1
        } else {
            // Excel's 1900 epoch treats 1900 as a leap year (day 60 = Feb 29, 1900).
            components.year = 1899
            components.month = 12
            components.day = 30
        }
        guard let epoch = components.date,
              let date = Calendar(identifier: .gregorian).date(byAdding: .day, value: days, to: epoch) else {
            return nil
        }
        return BinderUtilities.formatDatePrefix(date)
    }

    private static func parseWorksheet(
        data: Data,
        sharedStrings: [String],
        dateStyleIndices: Set<Int>,
        use1904Dates: Bool,
        maxColumns: Int
    ) -> [[String]] {
        final class Delegate: NSObject, XMLParserDelegate {
            let sharedStrings: [String]
            let dateStyleIndices: Set<Int>
            let use1904Dates: Bool
            let maxColumns: Int

            var rows: [[String]] = []
            private var currentRow: [Int: String] = [:]
            private var inRow = false
            private var nextColIndex = 0

            private var cellColIndex = 0
            private var cellType: String?
            private var cellStyleIndex: Int?
            private var inValue = false
            private var inInlineString = false
            private var inInlineText = false
            private var valueBuffer = ""

            init(sharedStrings: [String], dateStyleIndices: Set<Int>, use1904Dates: Bool, maxColumns: Int) {
                self.sharedStrings = sharedStrings
                self.dateStyleIndices = dateStyleIndices
                self.use1904Dates = use1904Dates
                self.maxColumns = maxColumns
            }

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = OfficeDocumentExtractor.localName(elementName)
                switch local {
                case "row":
                    inRow = true
                    currentRow = [:]
                    nextColIndex = 0
                case "c" where inRow:
                    if let ref = attributeDict["r"], let col = OfficeDocumentExtractor.columnIndex(fromCellRef: ref) {
                        cellColIndex = col
                    } else {
                        cellColIndex = nextColIndex
                    }
                    nextColIndex = cellColIndex + 1
                    cellType = attributeDict["t"]
                    cellStyleIndex = attributeDict["s"].flatMap(Int.init)
                    valueBuffer = ""
                    inValue = false
                    inInlineString = false
                    inInlineText = false
                case "v" where inRow:
                    inValue = true
                case "is" where inRow:
                    inInlineString = true
                case "t" where inInlineString:
                    inInlineText = true
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inValue || inInlineText {
                    valueBuffer.append(string)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = OfficeDocumentExtractor.localName(elementName)
                switch local {
                case "v":
                    inValue = false
                case "t":
                    inInlineText = false
                case "is":
                    inInlineString = false
                case "c" where inRow:
                    guard cellColIndex < maxColumns else { return }
                    let resolved: String
                    switch cellType {
                    case "s":
                        if let idx = Int(valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines)),
                           idx >= 0, idx < sharedStrings.count {
                            resolved = sharedStrings[idx]
                        } else {
                            resolved = ""
                        }
                    case "inlineStr", "str", "e":
                        resolved = valueBuffer
                    case "b":
                        let v = valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                        resolved = (v == "1" || v.lowercased() == "true") ? "TRUE" : "FALSE"
                    default:
                        let trimmed = valueBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                        if let style = cellStyleIndex,
                           dateStyleIndices.contains(style),
                           let serial = Double(trimmed),
                           let formattedDate = OfficeDocumentExtractor.formatExcelSerialDate(serial, use1904: use1904Dates) {
                            resolved = formattedDate
                        } else {
                            resolved = trimmed
                        }
                    }
                    if !resolved.isEmpty {
                        currentRow[cellColIndex] = resolved
                    }
                case "row" where inRow:
                    inRow = false
                    if let maxCol = currentRow.keys.max() {
                        var arr = Array(repeating: "", count: min(maxCol + 1, maxColumns))
                        for (col, val) in currentRow where col < arr.count {
                            arr[col] = val
                        }
                        rows.append(arr)
                    }
                default:
                    break
                }
            }
        }
        let delegate = Delegate(
            sharedStrings: sharedStrings,
            dateStyleIndices: dateStyleIndices,
            use1904Dates: use1904Dates,
            maxColumns: maxColumns
        )
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.rows
    }

    private static func columnIndex(fromCellRef ref: String) -> Int? {
        var col = 0
        var sawLetter = false
        for scalar in ref.unicodeScalars {
            if scalar >= "A" && scalar <= "Z" {
                col = col * 26 + Int(scalar.value - 65) + 1
                sawLetter = true
            } else if scalar >= "a" && scalar <= "z" {
                col = col * 26 + Int(scalar.value - 97) + 1
                sawLetter = true
            } else {
                break
            }
        }
        return sawLetter ? (col - 1) : nil
    }

    private static func escapeMarkdownCell(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "|", with: "\\|")
            .trimmingCharacters(in: .whitespaces)
    }

    private static func parseWordDocument(data: Data) -> [String] {
        final class Delegate: NSObject, XMLParserDelegate {
            var blocks: [String] = []
            private var tableDepth = 0
            private var currentTableRows: [[String]] = []
            private var currentRowCells: [String] = []
            private var currentCellParagraphs: [String] = []

            private var inParagraph = false
            private var headingLevel: Int?
            private var paragraphBuffer = ""
            private var inText = false
            private var deletedDepth = 0

            func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
                let local = OfficeDocumentExtractor.localName(elementName)
                switch local {
                case "del":
                    deletedDepth += 1
                case "tbl":
                    tableDepth += 1
                    if tableDepth == 1 {
                        currentTableRows = []
                    }
                case "tr" where tableDepth == 1:
                    currentRowCells = []
                case "tc" where tableDepth == 1:
                    currentCellParagraphs = []
                case "p":
                    inParagraph = true
                    headingLevel = nil
                    paragraphBuffer = ""
                case "pStyle" where inParagraph:
                    if let val = OfficeDocumentExtractor.attribute(attributeDict, local: "val") {
                        let lower = val.lowercased()
                        if lower.hasPrefix("heading"), let lvl = Int(lower.dropFirst("heading".count)), (1...6).contains(lvl) {
                            headingLevel = lvl
                        } else if lower == "title" {
                            headingLevel = 1
                        }
                    }
                case "t" where inParagraph && deletedDepth == 0:
                    inText = true
                case "tab" where inParagraph && deletedDepth == 0:
                    paragraphBuffer.append("\t")
                case "br", "cr":
                    if inParagraph && deletedDepth == 0 {
                        paragraphBuffer.append("\n")
                    }
                default:
                    break
                }
            }

            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inText && deletedDepth == 0 {
                    paragraphBuffer.append(string)
                }
            }

            func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
                let local = OfficeDocumentExtractor.localName(elementName)
                switch local {
                case "del":
                    deletedDepth = max(0, deletedDepth - 1)
                case "t":
                    inText = false
                case "p" where inParagraph:
                    inParagraph = false
                    let trimmed = paragraphBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                    if tableDepth >= 1 {
                        if !trimmed.isEmpty {
                            currentCellParagraphs.append(trimmed)
                        }
                    } else if !trimmed.isEmpty {
                        if let lvl = headingLevel {
                            blocks.append(String(repeating: "#", count: lvl) + " " + trimmed)
                        } else {
                            blocks.append(trimmed)
                        }
                    }
                case "tc" where tableDepth == 1:
                    currentRowCells.append(currentCellParagraphs.joined(separator: " "))
                case "tr" where tableDepth == 1:
                    if currentRowCells.contains(where: { !$0.isEmpty }) {
                        currentTableRows.append(currentRowCells)
                    }
                case "tbl":
                    if tableDepth == 1 && !currentTableRows.isEmpty {
                        let cols = min(OfficeDocumentExtractor.maxColumnsPerRow, currentTableRows.map(\.count).max() ?? 0)
                        if cols > 0 {
                            var lines: [String] = []
                            for (idx, row) in currentTableRows.enumerated() {
                                let cells = (0..<cols).map { c in
                                    c < row.count ? OfficeDocumentExtractor.escapeMarkdownCell(row[c]) : ""
                                }
                                lines.append("| " + cells.joined(separator: " | ") + " |")
                                if idx == 0 {
                                    lines.append("| " + Array(repeating: "---", count: cols).joined(separator: " | ") + " |")
                                }
                            }
                            blocks.append(lines.joined(separator: "\n"))
                        }
                        currentTableRows = []
                    }
                    tableDepth = max(0, tableDepth - 1)
                default:
                    break
                }
            }
        }
        let delegate = Delegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.blocks
    }
}

// MARK: - Minimal Hardened ZIP Reader

private struct ZipArchive {
    private struct Entry {
        let path: String
        let compressionMethod: UInt16
        let compressedSize: Int
        let uncompressedSize: Int
        let localHeaderOffset: Int
    }

    private let data: Data
    private let maxEntryBytes: Int
    private let entriesByLowerPath: [String: Entry]
    let entryPaths: [String]

    init?(data: Data, maxEntryBytes: Int) {
        // Must begin with a ZIP signature (PK\x03\x04 or empty archive PK\x05\x06).
        guard data.count >= 22,
              data[0] == 0x50, data[1] == 0x4B,
              (data[2] == 0x03 && data[3] == 0x04) || (data[2] == 0x05 && data[3] == 0x06) else {
            return nil
        }

        // Locate End of Central Directory (EOCD) signature 0x06054b50 from the end.
        let minOffset = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= minOffset {
            if Self.readUInt32LE(data, at: cursor) == 0x0605_4b50 {
                let commentLen = Int(Self.readUInt16LE(data, at: cursor + 20))
                if cursor + 22 + commentLen == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else { return nil }

        let totalEntries = Int(Self.readUInt16LE(data, at: eocd + 10))
        let cdSize = Int(Self.readUInt32LE(data, at: eocd + 12))
        let cdOffset = Int(Self.readUInt32LE(data, at: eocd + 16))
        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= data.count else { return nil }

        var byLower: [String: Entry] = [:]
        var paths: [String] = []
        var pos = cdOffset
        let end = cdOffset + cdSize

        for _ in 0..<totalEntries {
            guard pos + 46 <= end, Self.readUInt32LE(data, at: pos) == 0x0201_4b50 else { break }
            let method = Self.readUInt16LE(data, at: pos + 10)
            let compSize = Int(Self.readUInt32LE(data, at: pos + 20))
            let uncompSize = Int(Self.readUInt32LE(data, at: pos + 24))
            let nameLen = Int(Self.readUInt16LE(data, at: pos + 28))
            let extraLen = Int(Self.readUInt16LE(data, at: pos + 30))
            let commentLen = Int(Self.readUInt16LE(data, at: pos + 32))
            let localOffset = Int(Self.readUInt32LE(data, at: pos + 42))

            let nameStart = pos + 46
            let nextPos = nameStart + nameLen + extraLen + commentLen
            guard nextPos <= end else { break }

            if let rawName = String(data: data[nameStart..<(nameStart + nameLen)], encoding: .utf8) {
                let normalized = Self.normalizePath(rawName)
                if let normalized {
                    let entry = Entry(
                        path: normalized,
                        compressionMethod: method,
                        compressedSize: compSize,
                        uncompressedSize: uncompSize,
                        localHeaderOffset: localOffset
                    )
                    byLower[normalized.lowercased()] = entry
                    paths.append(normalized)
                }
            }
            pos = nextPos
        }

        self.data = data
        self.maxEntryBytes = maxEntryBytes
        self.entriesByLowerPath = byLower
        self.entryPaths = paths
    }

    func readEntry(_ path: String) -> Data? {
        guard let normalized = Self.normalizePath(path),
              let entry = entriesByLowerPath[normalized.lowercased()] else {
            return nil
        }
        guard entry.uncompressedSize <= maxEntryBytes else { return nil }

        let lh = entry.localHeaderOffset
        guard lh >= 0, lh + 30 <= data.count,
              Self.readUInt32LE(data, at: lh) == 0x0403_4b50 else {
            return nil
        }
        let localNameLen = Int(Self.readUInt16LE(data, at: lh + 26))
        let localExtraLen = Int(Self.readUInt16LE(data, at: lh + 28))
        let payloadStart = lh + 30 + localNameLen + localExtraLen
        let payloadEnd = payloadStart + entry.compressedSize
        guard payloadStart >= 0, payloadEnd <= data.count else { return nil }

        let compressed = data.subdata(in: payloadStart..<payloadEnd)
        switch entry.compressionMethod {
        case 0:
            guard compressed.count <= maxEntryBytes else { return nil }
            return compressed
        case 8:
            return Self.inflateRawDeflate(compressed, maxOutputBytes: maxEntryBytes)
        default:
            return nil
        }
    }

    private static func normalizePath(_ raw: String) -> String? {
        var components: [String] = []
        for part in raw.replacingOccurrences(of: "\\", with: "/").split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
            } else {
                components.append(String(part))
            }
        }
        guard !components.isEmpty else { return nil }
        return components.joined(separator: "/")
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func inflateRawDeflate(_ input: Data, maxOutputBytes: Int) -> Data? {
        guard !input.isEmpty else { return Data() }

        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let success: Bool = input.withUnsafeBytes { rawIn -> Bool in
            guard let inBase = rawIn.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: inBase)
            stream.avail_in = uInt(input.count)

            while true {
                let status: Int32 = buffer.withUnsafeMutableBytes { rawOut in
                    guard let outBase = rawOut.bindMemory(to: Bytef.self).baseAddress else { return Z_MEM_ERROR }
                    stream.next_out = outBase
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }

                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    if output.count + produced > maxOutputBytes {
                        return false
                    }
                    output.append(buffer, count: produced)
                }

                if status == Z_STREAM_END {
                    return true
                }
                if status != Z_OK {
                    return false
                }
                if stream.avail_in == 0 && produced == 0 {
                    return false
                }
            }
        }

        return success ? output : nil
    }
}
