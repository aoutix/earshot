import AppKit
import EarshotCore
import PDFKit
import Vision

/// Gets the text out of whatever the user drops in. Everything happens on this Mac, and nothing a file links to is loaded.
/// Long reads stop when the surrounding task is cancelled.
enum FileText {
    static let images: Set<String> = ["png", "jpg", "jpeg", "heic", "tif", "tiff", "gif", "webp", "bmp"]
    static let rich: Set<String> = ["docx", "doc", "rtf", "rtfd", "odt", "webarchive"]
    static let folderLimit = 100
    /// No office part or converted document with useful text comes near this. An archive built to fill the memory does.
    private static let outputLimit = 60_000_000

    static func read(_ url: URL) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        switch url.pathExtension.lowercased() {
        case "pdf": return try pdf(url)
        case "pptx": return try Archive(url).slides()
        case "xlsx": return try Archive(url).sheets()
        case "html", "htm":
            // Without a declared encoding, textutil takes UTF-8 for Latin-1.
            let isUTF8 = String(data: try Data(contentsOf: url, options: .mappedIfSafe), encoding: .utf8) != nil
            return try textutil(url, isUTF8 ? ["-inputencoding", "UTF-8"] : [])
        case let e where rich.contains(e): return try textutil(url, [])
        case let e where images.contains(e):
            guard let i = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw unreadable(url) }
            return try recognize(i)
        default: return try plain(url)
        }
    }

    /// Files inside dropped folders, leaving out hidden and generated ones, and how many had to be left out.
    static func expand(_ urls: [URL]) -> (files: [URL], left: Int) {
        var files: [URL] = [], left = 0
        for url in urls {
            guard url.hasDirectoryPath, url.pathExtension.lowercased() != "rtfd" else { files.append(url); continue }
            let skip: Set<String> = ["node_modules", "build", "dist", "target", "venv", "__pycache__"]
            var found: [URL] = []
            let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
            while let f = e?.nextObject() as? URL, found.count < 5000 {
                if f.hasDirectoryPath { if skip.contains(f.lastPathComponent) { e?.skipDescendants() } } else { found.append(f) }
            }
            files += found.sorted { $0.path < $1.path }.prefix(folderLimit)
            left += max(0, found.count - folderLimit)
        }
        return (files, left)
    }

    fileprivate static func unreadable(_ url: URL) -> Error { ContextError.unreadable(url.lastPathComponent) }

    private static func textutil(_ url: URL, _ options: [String]) throws -> String {
        String(decoding: try run("/usr/bin/textutil", ["-convert", "txt", "-noload", "-stdout"] + options + ["--", url.path], url), as: UTF8.self)
    }

    private static func plain(_ url: URL) throws -> String {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count < 20_000_000 else { throw ContextError.tooLarge(url.lastPathComponent) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]), let s = String(data: data, encoding: .utf16) { return s }
        guard !data.prefix(8000).contains(0) else { throw ContextError.unsupported(url.lastPathComponent) }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    private static func pdf(_ url: URL) throws -> String {
        guard let doc = PDFDocument(url: url), !doc.isLocked else { throw unreadable(url) }
        var pages: [String] = [], size = 0
        for i in 0..<doc.pageCount {
            try Task.checkCancellation()
            // Page images are large, so each one is let go before the next.
            let text = try autoreleasepool { try doc.page(at: i).map(pdfPage) ?? "" }
            if !text.isEmpty { pages.append(text) }
            size += text.count
            guard size <= ContextLibrary.limit else { throw ContextError.tooLarge(url.lastPathComponent) }
        }
        return pages.joined(separator: "\n\n")
    }

    private static func pdfPage(_ page: PDFPage) throws -> String {
        let text = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        // A page with little text is often a scan, perhaps with a stamp on it that is real text.
        guard text.count < 200 else { return text }
        let box = page.bounds(for: .mediaBox), scale = 2000 / max(box.width, box.height, 1)
        let image = page.thumbnail(of: CGSize(width: box.width * scale, height: box.height * scale), for: .mediaBox)
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return text }
        let seen = try recognize(cg)
        return Double(seen.count) > Double(text.count) * 1.3 ? seen : text
    }

    private static func recognize(_ image: CGImage) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }

    fileprivate static func run(_ tool: String, _ arguments: [String], _ url: URL) throws -> Data {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        try p.run()
        var data = Data()
        while case let d = out.fileHandleForReading.availableData, !d.isEmpty {
            data.append(d)
            if data.count > outputLimit || Task.isCancelled {
                p.terminate()
                try Task.checkCancellation()
                throw ContextError.tooLarge(url.lastPathComponent)
            }
        }
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw unreadable(url) }
        return data
    }
}

// MARK: - Office files are zip archives of XML

private struct Archive {
    let url: URL
    private let names: [String]

    init(_ url: URL) throws {
        self.url = url
        names = String(decoding: try Self.unzip(["-Z1"], url, []), as: UTF8.self).components(separatedBy: "\n")
    }

    /// unzip reads [ ] * ? in the archive's own name as wildcards, so it gets a link with a plain name.
    private static func unzip(_ options: [String], _ url: URL, _ entry: [String]) throws -> Data {
        let link = FileManager.default.temporaryDirectory.appending(path: "earshot-\(UUID().uuidString).zip")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        defer { try? FileManager.default.removeItem(at: link) }
        return try FileText.run("/usr/bin/unzip", options + [link.path] + entry, url)
    }

    private func entries(_ pattern: String) -> [String] {
        names.filter { $0.range(of: pattern, options: .regularExpression) != nil }
            .sorted { $0.compare($1, options: .numeric) == .orderedAscending }
    }

    private func parse(_ name: String, _ reader: XMLReader) throws {
        guard names.contains(name) else { return }
        let parser = XMLParser(data: try Self.unzip(["-p"], url, [name]))
        parser.shouldProcessNamespaces = true
        parser.delegate = reader
        parser.parse()
        try Task.checkCancellation()
    }

    func slides() throws -> String {
        try entries(#"^ppt/slides/slide\d+\.xml$"#).enumerated().compactMap { i, name -> String? in
            var lines: [String] = [], line = "", inText = false
            try parse(name, XMLReader(start: { tag, _ in
                switch tag {
                case "t": inText = true
                case "br": line += "\n"
                default: break
                }
            }, end: { tag in
                if tag == "t" { inText = false }
                if tag == "p" { lines.append(line); line = "" }
            }, text: { if inText { line += $0 } }))
            lines.removeAll { $0.allSatisfy(\.isWhitespace) }
            return lines.isEmpty ? nil : "Slide \(i + 1)\n" + lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    func sheets() throws -> String {
        let strings = try sharedStrings(), dates = try dateStyles()
        // The workbook names the sheets and points to their files through a list of relations.
        var sheets: [(name: String, relation: String)] = [], targets: [String: String] = [:], since1904 = false
        try parse("xl/workbook.xml", XMLReader(start: { tag, a in
            if tag == "sheet" { sheets.append((a["name"] ?? "", a.first { $0.key.hasSuffix(":id") }?.value ?? "")) }
            if tag == "workbookPr" { since1904 = ["1", "true"].contains(a["date1904"] ?? "") }
        }))
        try parse("xl/_rels/workbook.xml.rels", XMLReader(start: { tag, a in
            if tag == "Relationship", let id = a["Id"], let t = a["Target"] { targets[id] = t.hasPrefix("/") ? String(t.dropFirst()) : "xl/" + t }
        }))
        var files = sheets.compactMap { s in targets[s.relation].map { (s.name, $0) } }.filter { names.contains($0.1) }
        if files.isEmpty { files = entries(#"^xl/worksheets/sheet\d+\.xml$"#).enumerated().map { ("\($0 + 1)", $1) } }

        var size = 0
        return try files.compactMap { name, file -> String? in
            var rows: [String] = [], row = "", column = 0, next = 0, type = "", style = 0, value = "", inValue = false
            try parse(file, XMLReader(start: { tag, a in
                switch tag {
                case "row": row = ""; column = 0; next = 0
                case "c":
                    // Empty cells are left out of the file, so the position has to come from the cell's own name.
                    column = a["r"].map(Self.column) ?? next
                    next = column + 1
                    type = a["t"] ?? ""
                    style = Int(a["s"] ?? "") ?? 0
                    value = ""
                case "v", "t": inValue = true
                case "rPh": inValue = false
                default: break
                }
            }, end: { tag in
                switch tag {
                case "v", "t": inValue = false
                case "c":
                    var s = value
                    if type == "s" { s = Int(value).flatMap { strings.indices.contains($0) ? strings[$0] : nil } ?? "" }
                    if type == "b" { s = value == "1" ? "TRUE" : "FALSE" }
                    if type.isEmpty || type == "n", dates.contains(style), let n = Double(value) { s = Self.date(n, since1904) }
                    guard !s.isEmpty else { return }
                    let filled = row.reduce(0) { $1 == "\t" ? $0 + 1 : $0 }
                    row += String(repeating: "\t", count: min(max(0, column - filled), 200))
                        + s.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
                case "row":
                    if !row.isEmpty { rows.append(row); size += row.count }
                default: break
                }
            }, text: { if inValue { value += $0 } }))
            guard size <= ContextLibrary.limit else { throw ContextError.tooLarge(url.lastPathComponent) }
            return rows.isEmpty ? nil : "Sheet \(name)\n" + rows.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    private func sharedStrings() throws -> [String] {
        var all: [String] = [], s = "", inText = false, phonetic = false
        try parse("xl/sharedStrings.xml", XMLReader(start: { tag, _ in
            if tag == "si" { s = "" }
            if tag == "rPh" { phonetic = true }
            if tag == "t" { inText = !phonetic }
        }, end: { tag in
            if tag == "t" { inText = false }
            if tag == "rPh" { phonetic = false }
            if tag == "si" { all.append(s) }
        }, text: { if inText { s += $0 } }))
        return all
    }

    /// The cell styles that show a number as a date.
    private func dateStyles() throws -> Set<Int> {
        var custom: Set<Int> = [], styles: Set<Int> = [], inCells = false, n = 0
        try parse("xl/styles.xml", XMLReader(start: { tag, a in
            if tag == "numFmt", let id = Int(a["numFmtId"] ?? ""), let code = a["formatCode"] {
                let plain = code.replacingOccurrences(of: #""[^"]*"|\[[^\]]*\]|\\."#, with: "", options: .regularExpression).lowercased()
                if plain.contains(where: { "ymdh".contains($0) }) { custom.insert(id) }
            }
            if tag == "cellXfs" { inCells = true }
            if tag == "xf", inCells {
                let id = Int(a["numFmtId"] ?? "") ?? 0
                if (14...22).contains(id) || (45...47).contains(id) || custom.contains(id) { styles.insert(n) }
                n += 1
            }
        }, end: { if $0 == "cellXfs" { inCells = false } }))
        return styles
    }

    /// "D12" is column 3.
    private static func column(_ cell: String) -> Int {
        max(0, cell.uppercased().unicodeScalars.prefix { ("A"..."Z").contains($0) }.reduce(0) { min($0 * 26 + Int($1.value) - 64, 20_000) } - 1)
    }

    /// Spreadsheets count days from the end of 1899, or from 1904.
    private static func date(_ days: Double, _ since1904: Bool) -> String {
        guard days >= 0, days < 3_000_000 else { return "\(days)" }
        let d = Date(timeIntervalSince1970: ((days - (since1904 ? 24107 : 25569)) * 86_400).rounded())
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = days < 1 ? "HH:mm" : days == days.rounded() ? "yyyy-MM-dd" : "yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}

/// Element names arrive without their namespace prefix, because exporters choose different ones.
private final class XMLReader: NSObject, XMLParserDelegate {
    private let start: (String, [String: String]) -> Void, end: (String) -> Void, text: (String) -> Void

    init(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void = { _ in }, text: @escaping (String) -> Void = { _ in }) {
        self.start = start
        self.end = end
        self.text = text
    }

    func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String] = [:]) { start(e, a) }
    func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) { end(e) }
    func parser(_ p: XMLParser, foundCharacters s: String) { text(s) }
}
