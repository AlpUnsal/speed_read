import Foundation
import PDFKit
import Vision
import UIKit
import UniformTypeIdentifiers
import OSLog

struct DocumentParser {
    
    // Create a logger for this subsystem
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SpeedRead", category: "DocumentParser")
    
    /// Parse document at URL and return extracted text
    static func parse(url: URL) -> String? {
        return parseWithNavigation(url: url)?.text
    }
    
    /// Parse result containing text and navigation points
    /// Bump when parsing changes the TEXT of a format in a way worth
    /// re-reading existing books for. Books imported with an older version
    /// are re-parsed from their original file in the background
    /// (LibraryManager.upgradeTextFromOriginals).
    /// 2: superscripts/subscripts kept as real characters (RaisedText).
    static let currentVersion = 2

    struct ParseResult {
        let text: String
        let navigationPoints: [NavigationPoint]
        let title: String?
        let figures: [FigureAnnotation]
        let figureImages: [String: UIImage]
        
        init(text: String, navigationPoints: [NavigationPoint], title: String?, figures: [FigureAnnotation] = [], figureImages: [String: UIImage] = [:]) {
            self.text = text
            self.navigationPoints = navigationPoints
            self.title = title
            self.figures = figures
            self.figureImages = figureImages
        }
    }
    
    /// Parse document at URL and return text with navigation points
    static func parseWithNavigation(url: URL) -> ParseResult? {
        guard let raw = parseRaw(url: url) else { return nil }
        let ext = url.pathExtension.lowercased()
        return cleanUp(raw, isPDF: ext == "pdf", keepNavigationAsIs: ext == "docx")
    }

    /// Format-specific parsing, before boilerplate stripping.
    private static func parseRaw(url: URL) -> ParseResult? {
        let fileExtension = url.pathExtension.lowercased()
        
        switch fileExtension {
        case "txt":
            if let text = parseTXT(url: url) {
                return ParseResult(text: text, navigationPoints: [], title: nil)
            }
            return nil
        case "pdf":
            return parsePDF(url: url)
        case "docx":
            if let result = DOCXParser.parseWithHeadings(url: url) {
                return ParseResult(text: result.text, navigationPoints: result.navigationPoints, title: result.title)
            }
            return nil
        case "rtf":
            if let text = parseRTF(url: url) {
                return ParseResult(text: text, navigationPoints: [], title: nil)
            }
            return nil
        case "epub":
            if let result = EPUBParser.parseWithChapters(url: url) {
                return ParseResult(text: result.text, navigationPoints: result.chapters, title: result.title)
            }
            return nil
        default:
            return nil
        }
    }

    /// Shared post-processing for every format: strip Project Gutenberg
    /// boilerplate (so the book opens at its real start), then make sure the
    /// chapter list is clean — detecting headings or falling back to pages
    /// when the format supplied none.
    /// - keepNavigationAsIs: DOCX headings come from real heading styles and
    ///   may legitimately be short — don't merge or reshape them.
    /// Re-runs the current chapter pipeline on a book's *stored* text, for
    /// books imported by an older version whose original file is no longer
    /// reachable. The source format isn't stored, so it is inferred from the
    /// old navigation: `.section` entries only ever came from PDF outlines,
    /// `.chapter` from EPUB TOCs; `.heading` came from the old heuristic
    /// detector (or DOCX styles) and `.page` from the word-count fallback.
    static func reprocessStoredText(_ storedText: String, navigationPoints old: [NavigationPoint]) -> ParseResult {
        // Older TXT imports kept CRLF line endings, which hide paragraph
        // breaks from the Gutenberg stripper and heading detector. Only
        // whitespace changes; callers remap positions by matching words.
        let text = normalizeLineEndings(storedText)
        let structural = old.filter { $0.type == .chapter || $0.type == .section }
        if !structural.isEmpty {
            let isPDF = structural.contains { $0.type == .section }
            return cleanUp(ParseResult(text: text, navigationPoints: old, title: nil), isPDF: isPDF)
        }
        // Headings from the old detector are what this is meant to improve,
        // so detect afresh; keep the old headings (normalized) only when the
        // new detector finds nothing better (e.g. DOCX heading styles).
        let fresh = cleanUp(ParseResult(text: text, navigationPoints: [], title: nil), isPDF: false)
        let freshHasChapters = fresh.navigationPoints.filter { $0.type != .page }.count >= 2
        let oldHeadings = old.filter { $0.type == .heading }
        if freshHasChapters || oldHeadings.isEmpty {
            return fresh
        }
        return cleanUp(ParseResult(text: text, navigationPoints: oldHeadings, title: nil), isPDF: false)
    }

    private static func cleanUp(_ raw: ParseResult, isPDF: Bool, keepNavigationAsIs: Bool = false) -> ParseResult {
        var text = raw.text
        var points = raw.navigationPoints.filter { $0.type != .page }
        var figures = raw.figures
        var knownWordCount: Int?

        if let stripped = GutenbergCleaner.strip(text: text, navigationPoints: points) {
            text = stripped.text
            points = stripped.navigationPoints
            knownWordCount = stripped.keptWords
            // Figures carry word indices too — shift them with the text.
            figures = figures.compactMap { f in
                let idx = f.wordIndex - stripped.removedPrefixWords
                guard idx >= 0, idx < stripped.keptWords else { return nil }
                return FigureAnnotation(id: f.id, wordIndex: idx, caption: f.caption, imageFileName: f.imageFileName)
            }
        }

        if !points.isEmpty && !keepNavigationAsIs {
            let totalWords: Int
            if isPDF {
                let tokenized = TextTokenizer.tokenizeParagraphs(text)
                totalWords = tokenized.words.count
                let starts = Set(tokenized.paragraphs.filter { !$0.isEmpty }.map(\.wordStartIndex))
                points = ChapterCleaner.snapToTitles(points, words: tokenized.words, paragraphStarts: starts)
            } else {
                totalWords = knownWordCount ?? TextTokenizer.tokenizeParagraphs(text).words.count
            }
            points = ChapterCleaner.normalize(points, totalWords: totalWords)
        }
        if points.isEmpty {
            if isPDF { text = HeadingDetector.splitRunInChapterLabels(text) }
            points = HeadingDetector.createNavigationPoints(from: text)
        }
        if points.isEmpty {
            points = PageChunker.createPages(from: text)
        }
        return ParseResult(text: text, navigationPoints: points, title: raw.title,
                           figures: figures, figureImages: raw.figureImages)
    }
    
    /// Parse and Save directly to Inbox (Crash Prevention Strategy)
    /// Returns the UUID of the saved document
    static func parseAndSave(url: URL) -> UUID? {
        // logger.debug("DocumentParser: Starting parseAndSave...")
        
        var savedID: UUID?
        
        autoreleasepool {
            // 1. Parse (using existing method)
            if let result = parseWithNavigation(url: url) {
                let title = result.title ?? url.deletingPathExtension().lastPathComponent
                // logger.debug("DocumentParser: Parsing complete. Text: \(result.text.count)")
                
                // 2. Create Document
                let newDoc = ReadingDocument(
                    name: title,
                    content: result.text,
                    navigationPoints: result.navigationPoints
                )
                
                // 3. Save to Inbox
                // logger.debug("DocumentParser: Saving to Inbox...")
                LibraryManager.saveToInbox(newDoc, content: result.text)
                
                savedID = newDoc.id
                
                // logger.debug("DocumentParser: Saved UUID: \(newDoc.id)")
            } else {
                // logger.error("DocumentParser: Parsing returned nil")
            }
        }
        
        return savedID
    }
    
    // MARK: - TXT Parser
    private static func parseTXT(url: URL) -> String? {
        var text: String?
        if let utf8 = try? String(contentsOf: url, encoding: .utf8) {
            text = utf8
        } else if let data = try? Data(contentsOf: url) {
            text = String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1)
        }
        // Windows/old-Mac line endings: paragraphs are split on "\n\n", so
        // CRLF text would otherwise read as one giant paragraph.
        return text.map(normalizeLineEndings)
    }

    /// CRLF / CR → LF, and whitespace-only lines → empty, so paragraph
    /// breaks are always exactly "\n\n". (Swift treats "\r\n" as a single
    /// Character, so `contains("\r")` would miss it — check scalars.)
    static func normalizeLineEndings(_ text: String) -> String {
        var t = text
        if t.unicodeScalars.contains("\r") {
            t = t.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        }
        return t.replacingOccurrences(of: "[ \t\u{00A0}]+\n", with: "\n", options: .regularExpression)
    }
    
    // MARK: - PDF Parser
    // MARK: - PDF Parser
    // MARK: - PDF Parser
    // MARK: - PDF Parser
    private static func parsePDF(url: URL) -> ParseResult? {
        // Use the dedicated PDFParsingService
        // Now returns (text: String, navigationPoints: [NavigationPoint])
        var finalResult: ParseResult?
        
        // Wrap in autoreleasepool to ensure PDFKit memory is released BEFORE we return
        autoreleasepool {
            // logger.debug("DocumentParser: Calling PDFParsingService...")
            let (text, navigationPoints, title, figures, figureImages) = PDFParsingService.parsePDF(url: url)
            // logger.debug("DocumentParser: PDF Service returned text length: \(text.count)")
            
            if !text.isEmpty {
                finalResult = ParseResult(text: text, navigationPoints: navigationPoints, title: title, figures: figures, figureImages: figureImages)
            } else {
                logger.error("DocumentParser: Empty text!")
            }
        }
        
        if finalResult != nil {
            // logger.debug("DocumentParser: Returning result (Autoreleasepool drained)")
        }
        
        return finalResult
    }
    
    // MARK: - DOCX Parser
    private static func parseDOCX(url: URL) -> String? {
        return DOCXParser.parse(url: url)
    }
    
    
    // MARK: - RTF Parser
    private static func parseRTF(url: URL) -> String? {
        do {
            let data = try Data(contentsOf: url)
            let attributedString = try NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.rtf],
                documentAttributes: nil
            )
            return RaisedText.applyNoteGate(normalizeLineEndings(renderRTFRaisedText(attributedString)),
                                            hasNoteEvidence: false)
        } catch {
            logger.error("RTF parsing error: \(error.localizedDescription)")
            return nil
        }
    }
    
    /// RTF \\super / \\sub / \\up runs as real super/subscript characters.
    private static func renderRTFRaisedText(_ attributed: NSAttributedString) -> String {
        let superscriptKey = NSAttributedString.Key("NSSuperScript")
        let ns = attributed.string as NSString
        var out = ""
        var pending = ""
        var pendingKind: RaisedText.Kind = .superscript
        var skipLeadingSpace = false
        func flush() {
            guard !pending.isEmpty else { return }
            let rendered = RaisedText.render(pending, kind: pendingKind, before: out)
            if rendered.glue { while let last = out.last, last == " " || last == "\t" { out.removeLast() } }
            out += rendered.text
            skipLeadingSpace = rendered.glueNext
            pending = ""
        }
        attributed.enumerateAttributes(in: NSRange(location: 0, length: ns.length)) { attrs, range, _ in
            let piece = ns.substring(with: range)
            var kind: RaisedText.Kind?
            if let level = (attrs[superscriptKey] as? NSNumber)?.intValue, level != 0 {
                kind = level > 0 ? .superscript : .`subscript`
            } else if let offset = (attrs[.baselineOffset] as? NSNumber)?.doubleValue, abs(offset) > 0.5 {
                kind = offset > 0 ? .superscript : .`subscript`
            }
            if let kind, !piece.contains("\n") {
                if !pending.isEmpty && kind != pendingKind { flush() }
                pendingKind = kind
                pending += piece
            } else {
                flush()
                var text = Substring(piece)
                if skipLeadingSpace {
                    text = text.drop { $0 == " " || $0 == "\t" }
                    if !text.isEmpty { skipLeadingSpace = false }
                }
                out += text
            }
        }
        flush()
        return out
    }

    // MARK: - EPUB Parser
    private static func parseEPUB(url: URL) -> String? {
        return EPUBParser.parse(url: url)
    }
    
    // MARK: - HTML Extraction Helper
    static func extractTextFromHTML(_ html: String) -> String {
        return HTMLHelper.extractTextFromHTML(html)
    }
}
