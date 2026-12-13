import Foundation
import ZIPFoundation
import OSLog

class DOCXParser {
    
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "SpeedRead", category: "DOCXParser")
    
    /// Parse result containing text and navigation points
    struct ParseResult {
        let text: String
        let navigationPoints: [NavigationPoint]
        let title: String?
    }
    
    /// Parse DOCX and return text only (backward compatible)
    static func parse(url: URL) -> String? {
        return parseWithHeadings(url: url)?.text
    }
    
    /// Parse DOCX and return both text and heading navigation points
    static func parseWithHeadings(url: URL) -> ParseResult? {
        let fileManager = FileManager.default
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        
        do {
            // Unzip the DOCX file
            try fileManager.createDirectory(at: tempDir, withIntermediateDirectories: true, attributes: nil)
            try fileManager.unzipItem(at: url, to: tempDir)
            
            // Locate word/document.xml
            let documentXMLURL = tempDir.appendingPathComponent("word/document.xml")
            
            guard let xmlData = try? Data(contentsOf: documentXMLURL) else {
                logger.error("Could not find word/document.xml")
                try? fileManager.removeItem(at: tempDir)
                return nil
            }
            
            let parser = DOCXContentParser(data: xmlData)
            let (text, headings) = parser.parse()
            
            // Cleanup
            try? fileManager.removeItem(at: tempDir)
            
            // Unwrapping citation markers never changes word counts.
            guard let extractedText = text.map({ RaisedText.applyNoteGate($0, hasNoteEvidence: parser.sawNoteReference) }) else { return nil }
            
            // Convert headings to NavigationPoints
            let words = TextTokenizer.tokenize(extractedText)
            var navigationPoints: [NavigationPoint] = []
            
            for (i, heading) in headings.enumerated() {
                let startIndex = heading.wordIndex
                let endIndex: Int
                
                if i + 1 < headings.count {
                    endIndex = headings[i + 1].wordIndex
                } else {
                    endIndex = words.count
                }
                
                guard endIndex > startIndex else { continue }
                
                let point = NavigationPoint(
                    title: heading.title,
                    wordStartIndex: startIndex,
                    wordEndIndex: endIndex,
                    type: .heading,
                    level: heading.level
                )
                navigationPoints.append(point)
            }
            
            // Try to extract title from docProps/core.xml
            var extractedTitle: String? = nil
            let coreXMLURL = tempDir.appendingPathComponent("docProps/core.xml")
            if let coreXMLData = try? Data(contentsOf: coreXMLURL),
               let coreXMLString = String(data: coreXMLData, encoding: .utf8) {
                // Quick regex to grab dc:title
                if let range = coreXMLString.range(of: "(?<=<dc:title>).*?(?=</dc:title>)", options: .regularExpression) {
                    let rawTitle = String(coreXMLString[range])
                    let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        extractedTitle = trimmed
                    }
                }
            }
            
            return ParseResult(text: extractedText, navigationPoints: navigationPoints, title: extractedTitle)
            
        } catch {
            logger.error("DOCX parsing failed: \(error.localizedDescription)")
            try? fileManager.removeItem(at: tempDir)
            return nil
        }
    }
}

// MARK: - XML Parser

/// Internal heading representation
private struct DOCXHeading {
    let title: String
    let level: Int
    let wordIndex: Int
}

private class DOCXContentParser: NSObject, XMLParserDelegate {
    private let data: Data
    private var extractedText = ""
    private var currentText = ""
    private var inTextElement = false
    
    // Heading detection
    private var headings: [DOCXHeading] = []
    private var currentParagraphStyle: String?
    private var currentParagraphText = ""
    private var currentWordIndex = 0
    private var paragraphStartWordIndex = 0

    // Superscript/subscript runs (w:vertAlign). Consecutive runs with the same
    // alignment are collected (Word often splits "1,2" across runs) and
    // rendered by RaisedText when a normal run or the paragraph follows.
    private var runVertAlign: RaisedText.Kind?
    private var runText = ""
    private var pendingRaised = ""
    private var pendingKind: RaisedText.Kind = .superscript
    private var skipLeadingSpace = false
    private var footnoteCount = 0
    private var endnoteCount = 0
    private(set) var sawNoteReference = false
    
    init(data: Data) {
        self.data = data
    }
    
    func parse() -> (String?, [DOCXHeading]) {
        let parser = XMLParser(data: data)
        parser.delegate = self
        parser.parse()
        return (extractedText.isEmpty ? nil : extractedText, headings)
    }
    
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String : String] = [:]) {
        // Start of paragraph - track position
        if elementName == "w:p" || elementName.hasSuffix(":p") {
            paragraphStartWordIndex = currentWordIndex
            currentParagraphText = ""
            currentParagraphStyle = nil
        }
        
        // Detect paragraph style (Heading1, Heading2, Title, etc.)
        if elementName == "w:pStyle" || elementName.hasSuffix(":pStyle") {
            currentParagraphStyle = attributeDict["w:val"]
        }
        
        // w:t identifies a text run
        if elementName == "w:t" || elementName.hasSuffix(":t") {
            inTextElement = true
            currentText = ""
        }

        if elementName == "w:r" {
            runVertAlign = nil
            runText = ""
        }
        if elementName == "w:vertAlign" {
            switch attributeDict["w:val"] {
            case "superscript": runVertAlign = .superscript
            case "subscript": runVertAlign = .`subscript`
            default: runVertAlign = nil
            }
        }
        // Word draws the footnote/endnote number itself; the XML has no text.
        if elementName == "w:footnoteReference" || elementName == "w:endnoteReference" {
            flushRaised()
            sawNoteReference = true
            let label: String
            if elementName == "w:footnoteReference" {
                footnoteCount += 1
                label = String(footnoteCount)
            } else {
                endnoteCount += 1
                label = Self.roman(endnoteCount)
            }
            emitRaised(label, kind: .superscript, isNote: true)
        }
    }

    private static func roman(_ n: Int) -> String {
        let table: [(Int, String)] = [(10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var n = n, out = ""
        for (v, s) in table { while n >= v { out += s; n -= v } }
        return out
    }

    private func appendText(_ string: String) {
        var string = Substring(string)
        if skipLeadingSpace {
            string = string.drop { $0 == " " || $0 == "\t" }
            if string.isEmpty { return }
            skipLeadingSpace = false
        }
        extractedText += string
        currentParagraphText += string
    }

    private func flushRaised() {
        guard !pendingRaised.isEmpty else { return }
        let raw = pendingRaised
        pendingRaised = ""
        emitRaised(raw, kind: pendingKind, isNote: false)
    }

    private func emitRaised(_ raw: String, kind: RaisedText.Kind, isNote: Bool) {
        let rendered = RaisedText.render(raw, kind: kind, before: currentParagraphText, isNoteLink: isNote)
        if rendered.glue {
            while let last = currentParagraphText.last, last == " " || last == "\t" {
                currentParagraphText.removeLast()
                if extractedText.last == last { extractedText.removeLast() }
            }
        }
        extractedText += rendered.text
        currentParagraphText += rendered.text
        skipLeadingSpace = rendered.glueNext
    }
    
    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if inTextElement {
            currentText += string
        }
    }
    
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "w:t" {
            runText += currentText
            inTextElement = false
        } else if elementName.hasSuffix(":t") {
            // Other text elements (e.g. m:t in equations) aren't in a w:r.
            flushRaised()
            appendText(currentText)
            inTextElement = false
        }

        if elementName == "w:r" {
            if let kind = runVertAlign {
                if !pendingRaised.isEmpty && kind != pendingKind { flushRaised() }
                pendingKind = kind
                pendingRaised += runText
            } else if !runText.isEmpty {
                flushRaised()
                appendText(runText)
            }
            runText = ""
            runVertAlign = nil
        }

        // End of paragraph
        if elementName == "w:p" || elementName.hasSuffix(":p") {
            flushRaised()
            skipLeadingSpace = false
            extractedText += "\n\n"

            // Count words once over the whole paragraph — runs concatenate
            // with no separator and Word splits single words across runs, so
            // per-run counting overcounts and drifts every heading index
            // after it.
            currentWordIndex += TextTokenizer.tokenize(currentParagraphText).count
            
            // Check if this paragraph is a heading
            if let style = currentParagraphStyle, !currentParagraphText.isEmpty {
                let level = headingLevel(from: style)
                if level > 0 {
                    let heading = DOCXHeading(
                        title: currentParagraphText.trimmingCharacters(in: .whitespacesAndNewlines),
                        level: level,
                        wordIndex: paragraphStartWordIndex
                    )
                    headings.append(heading)
                }
            }
        }
    }
    
    /// Convert Word style to heading level
    private func headingLevel(from style: String) -> Int {
        let lowercased = style.lowercased()
        
        // Title is level 1
        if lowercased == "title" { return 1 }
        
        // Heading1, Heading2, etc.
        if lowercased.hasPrefix("heading") {
            let number = lowercased.dropFirst("heading".count)
            if let level = Int(number), level >= 1 && level <= 6 {
                return level
            }
        }
        
        // h1, h2, etc.
        if lowercased.hasPrefix("h") && lowercased.count == 2 {
            let number = lowercased.dropFirst(1)
            if let level = Int(number), level >= 1 && level <= 6 {
                return level
            }
        }
        
        return 0
    }
}

