import Foundation
import Compression

enum BookImportError: LocalizedError {
    case unreadableFile
    case unsupportedEncoding
    case invalidEPUB(String)
    case emptyContent
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .unreadableFile: return "无法读取该文件，请确认文件权限或格式。"
        case .unsupportedEncoding: return "无法识别该文本文件的字符编码。"
        case .invalidEPUB(let msg): return "EPUB 解析失败：\(msg)"
        case .emptyContent: return "未提取到有效的小说正文内容。"
        case .networkError(let msg): return "下载失败：\(msg)"
        }
    }
}

struct ParsedBookResult {
    var book: Book
    var chapters: [ChapterContent]
}

final class BookImporterService: Sendable {
    static let shared = BookImporterService()
    private init() {}

    // MARK: - Import Local File (TXT / EPUB)

    func importLocalFile(url: URL, category: String = "导入小说") throws -> ParsedBookResult {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            throw BookImportError.unreadableFile
        }

        let ext = url.pathExtension.lowercased()
        let fallbackTitle = url.deletingPathExtension().lastPathComponent

        if ext == "epub" || isZIPSignature(data) {
            return try parseEPUB(data: data, fallbackTitle: fallbackTitle, sourceURL: nil, category: category)
        } else {
            return try parseTXT(data: data, fallbackTitle: fallbackTitle, sourceURL: nil, category: category)
        }
    }

    // MARK: - Download Direct URL (TXT / EPUB)

    func importDirectFileURL(_ url: URL, category: String = "网络下载") async throws -> ParsedBookResult {
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.setValue(BookSourceRule.defaultGeneric.userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw BookImportError.networkError("HTTP \(http.statusCode)")
        }
        guard !data.isEmpty else { throw BookImportError.emptyContent }

        let filename = response.suggestedFilename ?? url.lastPathComponent
        let fallbackTitle = (filename as NSString).deletingPathExtension
        let cleanTitle = fallbackTitle.isEmpty ? (url.host ?? "网络小说") : fallbackTitle

        if filename.lowercased().hasSuffix(".epub") || isZIPSignature(data) {
            return try parseEPUB(data: data, fallbackTitle: cleanTitle, sourceURL: url.absoluteString, category: category)
        } else {
            return try parseTXT(data: data, fallbackTitle: cleanTitle, sourceURL: url.absoluteString, category: category)
        }
    }

    // MARK: - TXT Parsing & Smart Chapter Splitting

    func parseTXT(data: Data, fallbackTitle: String, sourceURL: String?, category: String) throws -> ParsedBookResult {
        guard let rawText = Self.decodeTextData(data) else {
            throw BookImportError.unsupportedEncoding
        }

        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        let lines = normalized.components(separatedBy: "\n")
        let chapterRegex = try? NSRegularExpression(
            pattern: #"^\s*(第[零一二三四五六七八九十百千万两0-9]{1,9}[章回节卷集部篇话][^\n]{0,42}|[卷部篇][零一二三四五六七八九十百0-9]{1,5}\s+[^\n]{0,36}|(?:Chapter|CHAPTER)\s+[0-9IVXivx]+[^\n]{0,42}|(?:楔子|序章|序言|前言|引子|尾声|终章|后记|番外[^\n]{0,24}))\s*$"#
        )

        var rawChapters: [(title: String, lines: [String])] = []
        var currentTitle = "序章"
        var currentLines: [String] = []
        var detectedAuthor = "未知作者"

        // Try detecting author in first 25 lines
        for line in lines.prefix(25) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let range = trimmed.range(of: #"^(?:作者|著)[：:\s]+([^\s，。；/|]{1,20})"#, options: .regularExpression) {
                let matchStr = String(trimmed[range])
                if let colonIdx = matchStr.firstIndex(where: { $0 == "：" || $0 == ":" || $0 == " " }) {
                    let candidate = String(matchStr[matchStr.index(after: colonIdx)...]).trimmingCharacters(in: .whitespaces)
                    if !candidate.isEmpty { detectedAuthor = candidate }
                }
            }
        }

        for line in lines {
            let trimmed = line.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{3000}")))
            if trimmed.isEmpty { continue }

            let nsLine = trimmed as NSString
            let range = NSRange(location: 0, length: nsLine.length)
            if trimmed.count <= 48,
               let regex = chapterRegex,
               regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                if !currentLines.isEmpty {
                    rawChapters.append((currentTitle, currentLines))
                }
                currentTitle = trimmed
                currentLines = []
            } else {
                currentLines.append(trimmed)
            }
        }

        if !currentLines.isEmpty {
            rawChapters.append((currentTitle, currentLines))
        }

        // If no chapters detected or single massive chapter, auto-chunk cleanly by ~3000 chars
        if rawChapters.count <= 1 {
            let allParas = rawChapters.first?.lines ?? LibraryStore.splitParagraphs(normalized)
            guard !allParas.isEmpty else { throw BookImportError.emptyContent }
            let totalChars = allParas.reduce(0) { $0 + $1.count }
            if totalChars > 4500 {
                rawChapters = []
                var chunk: [String] = []
                var count = 0
                var part = 1
                for p in allParas {
                    chunk.append(p)
                    count += p.count
                    if count >= 3200 {
                        rawChapters.append(("第 \(part) 节", chunk))
                        chunk = []
                        count = 0
                        part += 1
                    }
                }
                if !chunk.isEmpty {
                    rawChapters.append(("第 \(part) 节", chunk))
                }
            } else {
                rawChapters = [("全文", allParas)]
            }
        }

        let bookId = "book_\(UUID().uuidString.prefix(10))"
        var metas: [ChapterMeta] = []
        var contents: [ChapterContent] = []
        for (idx, item) in rawChapters.enumerated() {
            let chId = String(format: "ch_%04d", idx + 1)
            let charCount = item.lines.reduce(0) { $0 + $1.count }
            metas.append(ChapterMeta(
                id: chId,
                index: idx,
                title: item.title,
                sourceURL: sourceURL,
                characterCount: charCount,
                isDownloaded: true
            ))
            contents.append(ChapterContent(
                id: chId,
                title: item.title,
                paragraphs: item.lines,
                sourceURL: sourceURL
            ))
        }

        let summary = contents.first?.paragraphs.prefix(3).joined(separator: " ") ?? ""
        let (coverHex, accentHex) = LibraryStore.coverPalette(for: fallbackTitle)

        let book = Book(
            id: bookId,
            title: fallbackTitle,
            author: detectedAuthor,
            category: category,
            summary: String(summary.prefix(160)),
            coverColorHex: coverHex,
            coverAccentHex: accentHex,
            sourceURL: sourceURL,
            sourceName: sourceURL == nil ? "本地 TXT 导入" : "直链 TXT 下载",
            addedAt: Date(),
            lastReadAt: nil,
            isPinned: false,
            chapters: metas,
            currentChapterIndex: 0,
            currentCharOffset: 0,
            bookmarks: []
        )

        return ParsedBookResult(book: book, chapters: contents)
    }

    // MARK: - Pure Swift EPUB Parser (ZIP + Compression DEFLATE)

    private func isZIPSignature(_ data: Data) -> Bool {
        data.count >= 4 && data[0] == 0x50 && data[1] == 0x4B && data[2] == 0x03 && data[3] == 0x04
    }

    func parseEPUB(data: Data, fallbackTitle: String, sourceURL: String?, category: String) throws -> ParsedBookResult {
        let entries = try MiniZIPReader.extractEntries(from: data)
        guard !entries.isEmpty else {
            throw BookImportError.invalidEPUB("压缩包为空")
        }

        // 1. Locate OPF path from META-INF/container.xml
        var opfPath: String?
        if let containerData = entries["META-INF/container.xml"],
           let containerXML = Self.decodeTextData(containerData) {
            opfPath = Self.firstCapture(in: containerXML, pattern: #"full-path\s*=\s*["']([^"']+)["']"#)
        }
        if opfPath == nil {
            opfPath = entries.keys.first(where: { $0.lowercased().hasSuffix(".opf") })
        }

        var bookTitle = fallbackTitle
        var bookAuthor = "未知作者"
        var bookSummary = ""
        var orderedChapterPaths: [String] = []
        var ncxTitleMap: [String: String] = [:]

        if let opfPath, let opfData = entries[opfPath], let opfXML = Self.decodeTextData(opfData) {
            let opfBaseDir = (opfPath as NSString).deletingLastPathComponent

            if let t = Self.firstCapture(in: opfXML, pattern: #"<dc:title[^>]*>(.*?)</dc:title>"#), !t.isEmpty {
                bookTitle = Self.decodeHTMLEntities(Self.stripTags(t)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let a = Self.firstCapture(in: opfXML, pattern: #"<dc:creator[^>]*>(.*?)</dc:creator>"#), !a.isEmpty {
                bookAuthor = Self.decodeHTMLEntities(Self.stripTags(a)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let d = Self.firstCapture(in: opfXML, pattern: #"<dc:description[^>]*>(.*?)</dc:description>"#), !d.isEmpty {
                bookSummary = Self.decodeHTMLEntities(Self.stripTags(d)).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            // Parse manifest id -> href
            var manifest: [String: String] = [:]
            let itemTags = Self.allMatches(in: opfXML, pattern: #"<item\b[^>]+>"#)
            for tag in itemTags {
                guard let id = Self.firstCapture(in: tag, pattern: #"\bid\s*=\s*["']([^"']+)["']"#),
                      let href = Self.firstCapture(in: tag, pattern: #"\bhref\s*=\s*["']([^"']+)["']"#) else {
                    continue
                }
                let decodedHref = href.removingPercentEncoding ?? href
                let fullPath = opfBaseDir.isEmpty ? decodedHref : "\(opfBaseDir)/\(decodedHref)"
                manifest[id] = Self.normalizePath(fullPath)
            }

            // Parse NCX for nicer chapter titles if present
            if let ncxPath = manifest.values.first(where: { $0.lowercased().hasSuffix(".ncx") }),
               let ncxData = entries[ncxPath],
               let ncxXML = Self.decodeTextData(ncxData) {
                let ncxDir = (ncxPath as NSString).deletingLastPathComponent
                let navPoints = Self.allMatches(in: ncxXML, pattern: #"<navPoint\b[\s\S]*?</navPoint>"#)
                for np in navPoints {
                    if let label = Self.firstCapture(in: np, pattern: #"<text[^>]*>([\s\S]*?)</text>"#),
                       let src = Self.firstCapture(in: np, pattern: #"<content[^>]*src\s*=\s*["']([^"'#]+)"#) {
                        let cleanSrc = (src.removingPercentEncoding ?? src)
                        let full = Self.normalizePath(ncxDir.isEmpty ? cleanSrc : "\(ncxDir)/\(cleanSrc)")
                        let title = Self.decodeHTMLEntities(Self.stripTags(label)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !title.isEmpty && ncxTitleMap[full] == nil {
                            ncxTitleMap[full] = title
                        }
                    }
                }
            }

            // Parse spine itemrefs
            let spineTags = Self.allMatches(in: opfXML, pattern: #"<itemref\b[^>]+>"#)
            for tag in spineTags {
                if let idref = Self.firstCapture(in: tag, pattern: #"\bidref\s*=\s*["']([^"']+)["']"#),
                   let path = manifest[idref] {
                    orderedChapterPaths.append(path)
                }
            }
        }

        if orderedChapterPaths.isEmpty {
            orderedChapterPaths = entries.keys
                .filter { $0.lowercased().hasSuffix(".xhtml") || $0.lowercased().hasSuffix(".html") || $0.lowercased().hasSuffix(".htm") }
                .sorted()
        }

        var metas: [ChapterMeta] = []
        var contents: [ChapterContent] = []
        var chapterIdx = 0

        for path in orderedChapterPaths {
            guard let chData = entries[path], let html = Self.decodeTextData(chData) else { continue }
            let paragraphs = Self.extractParagraphsFromHTML(html)
            let charCount = paragraphs.reduce(0) { $0 + $1.count }
            if charCount < 20 { continue }

            var chTitle = ncxTitleMap[path]
                ?? Self.firstCapture(in: html, pattern: #"<h[1-3][^>]*>([\s\S]*?)</h[1-3]>"#).map({ Self.decodeHTMLEntities(Self.stripTags($0)).trimmingCharacters(in: .whitespacesAndNewlines) })
                ?? Self.firstCapture(in: html, pattern: #"<title[^>]*>([\s\S]*?)</title>"#).map({ Self.decodeHTMLEntities(Self.stripTags($0)).trimmingCharacters(in: .whitespacesAndNewlines) })
                ?? "第 \(chapterIdx + 1) 章"
            if chTitle.isEmpty || chTitle.lowercased() == "unknown" {
                chTitle = "第 \(chapterIdx + 1) 章"
            }

            let chId = String(format: "ch_%04d", chapterIdx + 1)
            metas.append(ChapterMeta(
                id: chId,
                index: chapterIdx,
                title: chTitle,
                sourceURL: sourceURL,
                characterCount: charCount,
                isDownloaded: true
            ))
            contents.append(ChapterContent(
                id: chId,
                title: chTitle,
                paragraphs: paragraphs,
                sourceURL: sourceURL
            ))
            chapterIdx += 1
        }

        guard !contents.isEmpty else {
            throw BookImportError.invalidEPUB("未能从 EPUB 中提取出正文章节")
        }

        if bookSummary.isEmpty {
            bookSummary = String((contents.first?.paragraphs.prefix(3).joined(separator: " ") ?? "").prefix(160))
        }

        let (coverHex, accentHex) = LibraryStore.coverPalette(for: bookTitle)
        let book = Book(
            id: "book_\(UUID().uuidString.prefix(10))",
            title: bookTitle,
            author: bookAuthor,
            category: category,
            summary: bookSummary,
            coverColorHex: coverHex,
            coverAccentHex: accentHex,
            sourceURL: sourceURL,
            sourceName: sourceURL == nil ? "本地 EPUB 导入" : "直链 EPUB 下载",
            addedAt: Date(),
            lastReadAt: nil,
            isPinned: false,
            chapters: metas,
            currentChapterIndex: 0,
            currentCharOffset: 0,
            bookmarks: []
        )
        return ParsedBookResult(book: book, chapters: contents)
    }

    // MARK: - Encoding & HTML Utilities

    static func decodeTextData(_ data: Data, preferredEncoding: String = "auto") -> String? {
        let lower = preferredEncoding.lowercased()
        if lower.contains("gb") {
            let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            if let s = String(data: data, encoding: gb18030) { return s }
        }
        if lower == "utf-8" || lower == "utf8" {
            if let s = String(data: data, encoding: .utf8) { return s }
        }

        // BOM check
        if data.count >= 3 && data[0] == 0xEF && data[1] == 0xBB && data[2] == 0xBF {
            if let s = String(data: data.dropFirst(3), encoding: .utf8) { return s }
        }
        if data.count >= 2 && ((data[0] == 0xFF && data[1] == 0xFE) || (data[0] == 0xFE && data[1] == 0xFF)) {
            if let s = String(data: data, encoding: .utf16) { return s }
        }

        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }

        let gb18030 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let gbk = String(data: data, encoding: gb18030) {
            return gbk
        }

        let big5 = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.big5.rawValue)))
        if let b5 = String(data: data, encoding: big5) {
            return b5
        }

        return String(data: data, encoding: .isoLatin1)
    }

    static func extractParagraphsFromHTML(_ html: String) -> [String] {
        var cleaned = html
        cleaned = cleaned.replacingOccurrences(of: #"(?is)<script\b[^>]*>[\s\S]*?</script>"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?is)<style\b[^>]*>[\s\S]*?</style>"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?is)<head\b[^>]*>[\s\S]*?</head>"#, with: "", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        cleaned = cleaned.replacingOccurrences(of: #"(?i)</(p|div|li|h[1-6]|section|article|blockquote)>"#, with: "\n", options: .regularExpression)
        cleaned = stripTags(cleaned)
        cleaned = decodeHTMLEntities(cleaned)
        return LibraryStore.splitParagraphs(cleaned)
    }

    static func stripTags(_ input: String) -> String {
        input.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
    }

    static func decodeHTMLEntities(_ input: String) -> String {
        var s = input
        let map: [(String, String)] = [
            ("&nbsp;", " "), ("&#160;", " "), ("&ensp;", " "), ("&emsp;", " "),
            ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"),
            ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"),
            ("&ldquo;", "“"), ("&rdquo;", "”"), ("&lsquo;", "‘"), ("&rsquo;", "’"),
            ("&hellip;", "……"), ("&mdash;", "——"), ("&middot;", "·")
        ]
        for (entity, replacement) in map {
            s = s.replacingOccurrences(of: entity, with: replacement)
        }
        // Numeric entities &#12345; or &#x4E00;
        if let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9a-fA-F]+);"#) {
            let ns = s as NSString
            let matches = regex.matches(in: s, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let codeStr = ns.substring(with: m.range(at: 1))
                let value: UInt32?
                if codeStr.lowercased().hasPrefix("x") {
                    value = UInt32(codeStr.dropFirst(), radix: 16)
                } else {
                    value = UInt32(codeStr, radix: 10)
                }
                if let value, let scalar = UnicodeScalar(value) {
                    s = (s as NSString).replacingCharacters(in: m.range, with: String(scalar))
                }
            }
        }
        return s
    }

    static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
        let ns = text as NSString
        guard let match = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        let r = match.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        return ns.substring(with: r)
    }

    static func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range) }
    }

    static func normalizePath(_ path: String) -> String {
        var components: [String] = []
        for part in path.split(separator: "/") {
            if part == "." || part.isEmpty { continue }
            if part == ".." {
                if !components.isEmpty { components.removeLast() }
            } else {
                components.append(String(part))
            }
        }
        return components.joined(separator: "/")
    }
}

// MARK: - Minimal Pure-Swift ZIP Reader (for EPUB)

private enum MiniZIPReader {
    static func extractEntries(from data: Data) throws -> [String: Data] {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { throw BookImportError.invalidEPUB("文件不完整") }

        // Locate End of Central Directory (EOCD) signature 0x06054b50
        let minOffset = max(0, count - 65557)
        var eocdOffset: Int?
        var i = count - 22
        while i >= minOffset {
            if bytes[i] == 0x50 && bytes[i+1] == 0x4B && bytes[i+2] == 0x05 && bytes[i+3] == 0x06 {
                eocdOffset = i
                break
            }
            i -= 1
        }
        guard let eocd = eocdOffset else {
            throw BookImportError.invalidEPUB("未找到 ZIP 中央目录")
        }

        let totalEntries = Int(readUInt16(bytes, eocd + 10))
        let cdOffset = Int(readUInt32(bytes, eocd + 16))
        var cursor = cdOffset
        var result: [String: Data] = [:]

        for _ in 0..<totalEntries {
            guard cursor + 46 <= count,
                  bytes[cursor] == 0x50, bytes[cursor+1] == 0x4B,
                  bytes[cursor+2] == 0x01, bytes[cursor+3] == 0x02 else { break }

            let compressionMethod = readUInt16(bytes, cursor + 10)
            let compressedSize = Int(readUInt32(bytes, cursor + 20))
            let uncompressedSize = Int(readUInt32(bytes, cursor + 24))
            let nameLen = Int(readUInt16(bytes, cursor + 28))
            let extraLen = Int(readUInt16(bytes, cursor + 30))
            let commentLen = Int(readUInt16(bytes, cursor + 32))
            let localHeaderOffset = Int(readUInt32(bytes, cursor + 42))

            guard cursor + 46 + nameLen <= count else { break }
            let nameData = Data(bytes[(cursor + 46)..<(cursor + 46 + nameLen)])
            let entryName = String(data: nameData, encoding: .utf8) ?? ""
            cursor += 46 + nameLen + extraLen + commentLen

            if entryName.isEmpty || entryName.hasSuffix("/") { continue }
            guard localHeaderOffset + 30 <= count,
                  bytes[localHeaderOffset] == 0x50, bytes[localHeaderOffset+1] == 0x4B,
                  bytes[localHeaderOffset+2] == 0x03, bytes[localHeaderOffset+3] == 0x04 else { continue }

            let localNameLen = Int(readUInt16(bytes, localHeaderOffset + 26))
            let localExtraLen = Int(readUInt16(bytes, localHeaderOffset + 28))
            let dataStart = localHeaderOffset + 30 + localNameLen + localExtraLen
            let dataEnd = dataStart + compressedSize
            guard dataEnd <= count else { continue }

            let payload = Data(bytes[dataStart..<dataEnd])
            if compressionMethod == 0 {
                result[entryName] = payload
            } else if compressionMethod == 8 {
                if let inflated = inflateRawDeflate(payload, expectedSize: max(uncompressedSize, compressedSize * 4)) {
                    result[entryName] = inflated
                }
            }
        }
        return result
    }

    private static func inflateRawDeflate(_ data: Data, expectedSize: Int) -> Data? {
        var bufferSize = max(expectedSize + 64, 4096)
        for _ in 0..<4 {
            var dest = [UInt8](repeating: 0, count: bufferSize)
            let decodedSize = data.withUnsafeBytes { srcPtr -> Int in
                guard let base = srcPtr.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return 0 }
                return compression_decode_buffer(&dest, bufferSize, base, data.count, nil, COMPRESSION_ZLIB)
            }
            if decodedSize > 0 && decodedSize < bufferSize {
                return Data(dest.prefix(decodedSize))
            }
            bufferSize *= 4
            if bufferSize > 64 * 1024 * 1024 { break }
        }
        return nil
    }

    private static func readUInt16(_ b: [UInt8], _ o: Int) -> UInt16 {
        UInt16(b[o]) | (UInt16(b[o+1]) << 8)
    }

    private static func readUInt32(_ b: [UInt8], _ o: Int) -> UInt32 {
        UInt32(b[o]) | (UInt32(b[o+1]) << 8) | (UInt32(b[o+2]) << 16) | (UInt32(b[o+3]) << 24)
    }
}
