import Foundation
import ZIPFoundation
import OSLog

class EPUBParser {

    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SpeedRead", category: "EPUBParser")

    /// Parse result containing text and chapter navigation
    struct ParseResult {
        let text: String
        let chapters: [NavigationPoint]
        let title: String?
    }

    /// One entry of the book's table of contents, in TOC order.
    struct TOCEntry {
        let title: String
        /// Standardized absolute path of the target content file.
        let filePath: String
        let fragment: String?
        /// 1 = top level; nested entries (e.g. chapters inside a Part) are deeper.
        let level: Int
    }

    /// Parse EPUB and return text only (backward compatible)
    static func parse(url: URL) -> String? {
        return parseWithChapters(url: url)?.text
    }

    /// Parse EPUB and return both text and chapter navigation points
    static func parseWithChapters(url: URL) -> ParseResult? {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fileManager.removeItem(at: tempDir) }

        do {
            // Unzip the EPUB file
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
            try fileManager.unzipItem(at: url, to: tempDir)
        } catch {
            logger.error("EPUB unzip failed: \(error.localizedDescription)")
            return nil
        }

        // 1. Find the OPF file path from META-INF/container.xml
        let containerURL = tempDir.appendingPathComponent("META-INF/container.xml")
        guard let containerData = try? Data(contentsOf: containerURL),
              let opfPath = ContainerXMLParser(data: containerData).parse(), !opfPath.isEmpty else {
            logger.error("Could not find OPF path in container.xml")
            return nil
        }

        // 2. Parse the OPF file to get manifest and spine
        let opfURL = tempDir.appendingPathComponent(opfPath)
        let opfBaseURL = opfURL.deletingLastPathComponent()
        guard let opfData = try? Data(contentsOf: opfURL) else {
            logger.error("Could not read OPF file at \(opfURL.path)")
            return nil
        }
        let opf = OPFParser(data: opfData).parse()

        func resolve(_ href: String, relativeTo base: URL) -> URL? {
            // Hrefs are URL references (may be percent-encoded, may contain "..").
            let withoutFragment = href.components(separatedBy: "#").first ?? href
            guard !withoutFragment.isEmpty else { return nil }
            if let u = URL(string: withoutFragment, relativeTo: base) {
                return u.standardizedFileURL
            }
            let decoded = withoutFragment.removingPercentEncoding ?? withoutFragment
            return base.appendingPathComponent(decoded).standardizedFileURL
        }

        // 3. Table of contents: EPUB 3 nav document first, then EPUB 2 NCX.
        var toc: [TOCEntry] = []
        if let navItem = opf.manifest.values.first(where: { $0.properties.contains("nav") }),
           let navURL = resolve(navItem.href, relativeTo: opfBaseURL),
           let navData = try? Data(contentsOf: navURL) {
            toc = NavDocumentParser(data: navData) { href in
                resolve(href, relativeTo: navURL.deletingLastPathComponent())?.path
            }.parse()
        }
        if toc.isEmpty {
            let ncxItem = opf.spineTocId.flatMap { opf.manifest[$0] }
                ?? opf.manifest.values.first(where: { $0.href.lowercased().hasSuffix(".ncx") || $0.mediaType == "application/x-dtbncx+xml" })
            if let ncxItem, let ncxURL = resolve(ncxItem.href, relativeTo: opfBaseURL),
               let ncxData = try? Data(contentsOf: ncxURL) {
                toc = NCXParser(data: ncxData) { href in
                    resolve(href, relativeTo: ncxURL.deletingLastPathComponent())?.path
                }.parse()
            }
        }

        var tocIndicesByFile: [String: [Int]] = [:]
        for (i, entry) in toc.enumerated() {
            tocIndicesByFile[entry.filePath, default: []].append(i)
        }

        // 4. Extract text from each spine file in order, tracking word indices
        var fullText = ""
        var sawNoteLink = false
        var currentWordIndex = 0
        /// TOC-driven starts: (toc index, word index)
        var tocStarts: [(tocIndex: Int, wordIndex: Int)] = []
        /// Per-file starts, used only when the TOC is missing or matches nothing.
        var fileStarts: [(wordIndex: Int, wordCount: Int, heading: String?)] = []

        let markerPattern = try! NSRegularExpression(
            pattern: "[ \\t]*axilomarker(\\d+)axilo[ \\t]*",
            options: .caseInsensitive
        )

        for idref in opf.spine {
            guard let item = opf.manifest[idref],
                  let fileURL = resolve(item.href, relativeTo: opfBaseURL) else { continue }
            guard let data = try? Data(contentsOf: fileURL),
                  let content = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                logger.warning("Could not read chapter: \(item.href)")
                continue
            }

            let entryIndices = tocIndicesByFile[fileURL.path] ?? []
            var processedHTML = content

            // Inject a marker before each element a TOC fragment points at, so
            // its position survives text extraction.
            for tocIndex in entryIndices {
                guard let fragment = toc[tocIndex].fragment, !fragment.isEmpty else { continue }
                let escaped = NSRegularExpression.escapedPattern(for: fragment)
                let pattern = "(<[^>]*\\s(?:id|name)\\s*=\\s*[\"']\(escaped)[\"'][^>]*>)"
                guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
                let ns = processedHTML as NSString
                guard let match = regex.firstMatch(in: processedHTML, range: NSRange(location: 0, length: ns.length)) else { continue }
                let marker = " axilomarker\(tocIndex)axilo "
                processedHTML = ns.replacingCharacters(in: NSRange(location: match.range.location, length: 0), with: marker)
            }

            let (text, fileHasNoteLinks) = HTMLHelper.extractTextFromHTMLStructuredWithNotes(processedHTML)
            if fileHasNoteLinks { sawNoteLink = true }
            let nsText = text as NSString
            let matches = markerPattern.matches(in: text, range: NSRange(location: 0, length: nsText.length))

            var fileTocStarts: [(tocIndex: Int, wordIndex: Int)] = []
            var placed = Set<Int>()
            for match in matches {
                guard let tocIndex = Int(nsText.substring(with: match.range(at: 1))), !placed.contains(tocIndex) else { continue }
                let textBefore = nsText.substring(to: match.range.location)
                let cleanBefore = markerPattern.stringByReplacingMatches(
                    in: textBefore,
                    range: NSRange(location: 0, length: (textBefore as NSString).length),
                    withTemplate: " "
                )
                let wordsBefore = TextTokenizer.tokenize(cleanBefore).count
                fileTocStarts.append((tocIndex, currentWordIndex + wordsBefore))
                placed.insert(tocIndex)
            }
            // Entries targeting the whole file — or whose fragment wasn't
            // found — start at the top of the file.
            for tocIndex in entryIndices where !placed.contains(tocIndex) {
                fileTocStarts.append((tocIndex, currentWordIndex))
            }

            // Remove all markers from text, preserving paragraph breaks
            var cleanText = markerPattern.stringByReplacingMatches(
                in: text,
                range: NSRange(location: 0, length: nsText.length),
                withTemplate: " "
            )
            cleanText = cleanText.replacingOccurrences(of: " {2,}", with: " ", options: .regularExpression)
            // Where a marker sat on its own line, its removal leaves runs like
            // "\n\n \n\n" — collapse to one paragraph break.
            cleanText = cleanText.replacingOccurrences(
                of: "\n[ \t]*(\n[ \t]*)+", with: "\n\n", options: .regularExpression
            )

            let cleanWords = TextTokenizer.tokenize(cleanText)
            tocStarts.append(contentsOf: fileTocStarts)

            if !cleanWords.isEmpty {
                fileStarts.append((currentWordIndex, cleanWords.count, firstHeading(in: content)))
                fullText += cleanText.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n"
                currentWordIndex += cleanWords.count
            }
        }

        // Unwrapping citation markers never changes word counts, so the
        // chapter indices computed above still hold.
        let trimmedText = RaisedText.applyNoteGate(fullText, hasNoteEvidence: sawNoteLink)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else { return nil }
        let totalWords = currentWordIndex

        var points: [NavigationPoint] = []
        if !tocStarts.isEmpty {
            // Stable order: by word position, ties keep TOC order.
            let ordered = tocStarts.sorted {
                $0.wordIndex != $1.wordIndex ? $0.wordIndex < $1.wordIndex : $0.tocIndex < $1.tocIndex
            }
            points = ordered.map {
                NavigationPoint(
                    title: toc[$0.tocIndex].title,
                    wordStartIndex: $0.wordIndex,
                    wordEndIndex: $0.wordIndex,
                    type: .chapter,
                    level: toc[$0.tocIndex].level
                )
            }
        } else {
            // No usable TOC: one section per content file, named from its
            // first heading when it has one.
            var untitled = 0
            points = fileStarts.map { file in
                let title: String
                if let heading = file.heading {
                    title = heading
                } else {
                    untitled += 1
                    title = "Section \(untitled)"
                }
                return NavigationPoint(title: title, wordStartIndex: file.wordIndex,
                                       wordEndIndex: file.wordIndex, type: .chapter, level: 1)
            }
        }

        // Ends are provisional; DocumentParser normalizes the list after
        // boilerplate stripping.
        var chapters = points.enumerated().map { i, p in
            NavigationPoint(title: p.title, wordStartIndex: p.wordStartIndex,
                            wordEndIndex: i + 1 < points.count ? points[i + 1].wordStartIndex : totalWords,
                            type: p.type, level: p.level)
        }

        // A single section for a huge book is useless — try heading detection.
        let usableCount = chapters.count > 8 ? chapters.count : ChapterCleaner.normalize(chapters, totalWords: totalWords).count
        if usableCount <= 2 && trimmedText.count > 50000 {
            let headings = HeadingDetector.createNavigationPoints(from: trimmedText)
            if headings.count > usableCount {
                chapters = headings
            }
        }

        return ParseResult(text: trimmedText, chapters: chapters, title: opf.title)
    }

    /// Text of the first <h1>–<h3> in a content file, if short enough to be a title.
    private static func firstHeading(in html: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "<h([1-3])\\b[^>]*>(.*?)</h\\1\\s*>",
            options: [.caseInsensitive, .dotMatchesLineSeparators]
        ) else { return nil }
        let ns = html as NSString
        guard let match = regex.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let inner = ns.substring(with: match.range(at: 2))
            .replacingOccurrences(of: "<br[^>]*>", with: " ", options: [.regularExpression, .caseInsensitive])
        let text = HTMLHelper.extractTextFromHTMLStructured("<div>\(inner)</div>")
        let title = ChapterCleaner.collapseWhitespace(text)
        guard !title.isEmpty, title.count <= 120 else { return nil }
        return title
    }
}

// MARK: - XML Parsers

private class ContainerXMLParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var opfPath: String?

    init(data: Data) {
        self.data = data
    }

    func parse() -> String? {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return opfPath
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        if elementName == "rootfile" || elementName.hasSuffix(":rootfile"),
           opfPath == nil, let fullPath = attributeDict["full-path"] {
            self.opfPath = fullPath
        }
    }
}

private class OPFParser: NSObject, XMLParserDelegate {
    struct ManifestItem {
        let href: String
        let mediaType: String
        let properties: [String]
    }
    struct Result {
        let manifest: [String: ManifestItem] // id -> item
        let spine: [String]                  // idrefs in reading order
        let spineTocId: String?              // <spine toc="..."> (NCX id)
        let title: String?
    }

    private let data: Data
    private var manifest: [String: ManifestItem] = [:]
    private var spine: [String] = []
    private var spineTocId: String?

    private var title: String?
    private var inTitle = false
    private var currentTitleText = ""

    init(data: Data) {
        self.data = data
    }

    func parse() -> Result {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()

        let trimmedTitle = title.map(ChapterCleaner.collapseWhitespace)
        return Result(manifest: manifest, spine: spine, spineTocId: spineTocId,
                      title: (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        let name = elementName.lowercased()

        if name == "item" || name.hasSuffix(":item") {
            if let id = attributeDict["id"], let href = attributeDict["href"] {
                manifest[id] = ManifestItem(
                    href: href,
                    mediaType: attributeDict["media-type"] ?? "",
                    properties: (attributeDict["properties"] ?? "").split(separator: " ").map(String.init)
                )
            }
        }

        if name == "spine" || name.hasSuffix(":spine") {
            spineTocId = attributeDict["toc"]
        }

        if name == "itemref" || name.hasSuffix(":itemref") {
            if let idref = attributeDict["idref"] {
                spine.append(idref)
            }
        }

        if name == "dc:title" || name == "title" {
            inTitle = true
            currentTitleText = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTitle {
            currentTitleText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = elementName.lowercased()
        if name == "dc:title" || name == "title" {
            inTitle = false
            if title == nil {
                title = currentTitleText
            }
        }
    }
}

/// Parser for the NCX table of contents (EPUB 2). Preserves TOC order and
/// nesting — parent navPoints (e.g. "Part I", "Epilogue") are kept, not
/// overwritten by their children.
private class NCXParser: NSObject, XMLParserDelegate {
    private let data: Data
    private let resolve: (String) -> String?

    private struct Pending {
        var title = ""
        var src: String?
        var depth: Int
        var labelDone = false
    }
    /// Entries in preorder; filled in as each navPoint's label/content are seen.
    private var ordered: [Pending] = []
    private var openStack: [Int] = []
    private var inText = false
    private var inNavMap = false

    init(data: Data, resolve: @escaping (String) -> String?) {
        self.data = data
        self.resolve = resolve
    }

    func parse() -> [EPUBParser.TOCEntry] {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return ordered.compactMap { p in
            let title = ChapterCleaner.collapseWhitespace(p.title)
            guard let src = p.src, !title.isEmpty, let path = resolve(src) else { return nil }
            let fragment = src.contains("#") ? src.components(separatedBy: "#").last : nil
            return EPUBParser.TOCEntry(title: title, filePath: path,
                                       fragment: fragment?.removingPercentEncoding ?? fragment,
                                       level: p.depth)
        }
    }

    private func local(_ name: String) -> String {
        (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        switch local(elementName) {
        case "navmap":
            inNavMap = true
        case "navpoint" where inNavMap:
            openStack.append(ordered.count)
            ordered.append(Pending(depth: openStack.count))
        case "text":
            if let i = openStack.last, !ordered[i].labelDone { inText = true }
        case "content":
            if let i = openStack.last, ordered[i].src == nil { ordered[i].src = attributeDict["src"] }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inText, let i = openStack.last {
            ordered[i].title += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        switch local(elementName) {
        case "text":
            if inText, let i = openStack.last { ordered[i].labelDone = true }
            inText = false
        case "navpoint" where inNavMap:
            _ = openStack.popLast()
        case "navmap":
            inNavMap = false
        default:
            break
        }
    }
}

/// Parser for the EPUB 3 navigation document: reads `<nav epub:type="toc">`,
/// whose nested `<ol><li><a href>` lists give TOC order and depth.
private class NavDocumentParser: NSObject, XMLParserDelegate {
    private let data: Data
    private let resolve: (String) -> String?

    private var navDepth = 0          // >0 while inside the toc <nav>
    private var olDepth = 0
    private var currentHref: String?
    private var currentText = ""
    private var inAnchor = false
    private var entries: [EPUBParser.TOCEntry] = []

    init(data: Data, resolve: @escaping (String) -> String?) {
        self.data = data
        self.resolve = resolve
    }

    func parse() -> [EPUBParser.TOCEntry] {
        // Nav docs are XHTML; named HTML entities would break XMLParser.
        var source = String(data: data, encoding: .utf8) ?? ""
        source = source.replacingOccurrences(of: "&nbsp;", with: "\u{00A0}")
        source = source.replacingOccurrences(
            of: "&(?!amp;|lt;|gt;|quot;|apos;|#)[a-zA-Z]+;", with: " ", options: .regularExpression)
        let parser = XMLParser(data: source.data(using: .utf8) ?? data)
        parser.delegate = self
        parser.parse()
        return entries
    }

    private func local(_ name: String) -> String {
        (name.split(separator: ":").last.map(String.init) ?? name).lowercased()
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        let name = local(elementName)
        if name == "nav" {
            if navDepth > 0 {
                navDepth += 1
            } else {
                let type = attributeDict["epub:type"] ?? attributeDict["type"] ?? ""
                let role = attributeDict["role"] ?? ""
                if type.split(separator: " ").contains("toc") || role == "doc-toc" {
                    navDepth = 1
                }
            }
            return
        }
        guard navDepth > 0 else { return }
        switch name {
        case "ol":
            olDepth += 1
        case "a":
            inAnchor = true
            currentHref = attributeDict["href"]
            currentText = ""
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inAnchor { currentText += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let name = local(elementName)
        if name == "nav", navDepth > 0 {
            navDepth -= 1
            return
        }
        guard navDepth > 0 else { return }
        switch name {
        case "ol":
            olDepth -= 1
        case "a":
            inAnchor = false
            let title = ChapterCleaner.collapseWhitespace(currentText)
            if let href = currentHref, !title.isEmpty, let path = resolve(href) {
                let fragment = href.contains("#") ? href.components(separatedBy: "#").last : nil
                entries.append(EPUBParser.TOCEntry(
                    title: title, filePath: path,
                    fragment: fragment?.removingPercentEncoding ?? fragment,
                    level: max(1, olDepth)))
            }
            currentHref = nil
        default:
            break
        }
    }
}
