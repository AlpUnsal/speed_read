import Foundation
import Combine
import UIKit

class RSVPViewModel: ObservableObject {
    // MARK: - Published Properties
    @Published var currentWord: String = ""
    @Published var currentIndex: Int = 0 {
        didSet {
            // Moving anywhere else (scrub, skip, contents) drops the card.
            if let shown = chapterBreak, currentIndex != shown.startIndex {
                chapterBreak = nil
            }
        }
    }
    @Published var isPlaying: Bool = false
    @Published var wordsPerMinute: Double = 300
    @Published var progress: Double = 0
    @Published var isLoading: Bool = false
    @Published var isInsideDialogue: Bool = false
    @Published var scrollResetID = UUID()
    @Published var externalNavigationID = UUID()

    // Callback to persist progress externally (e.g. to LibraryManager)
    var onProgressUpdate: ((Int, Double) -> Void)?

    // Callback to persist a position snapshot externally (e.g. to LibraryManager)
    var onSnapshotRecorded: ((PositionSnapshot) -> Void)?

    // MARK: - Position History
    // Live in-memory history for the current document, seeded from the loaded
    // document so ChapterListView can render it. Persistence is one-way
    // (view model -> LibraryManager via onSnapshotRecorded).
    @Published var positionHistory: [PositionSnapshot] = []

    // Departure index override for the next goToIndex call — set by callers
    // (like scrub-start) where currentIndex gets mutated by lightweight
    // updates before goToIndex actually runs.
    private var pendingDepartureIndex: Int? = nil

    // Sustained-reading tracking (reading-checkpoint snapshots)
    private var wordsReadSinceLastCheckpoint = 0
    private var lastSequentialIndex: Int? = nil

    // Internal (not private): NormalReadingView uses the same threshold for
    // reading-mode scroll jumps so the two modes never disagree on "big jump".
    let jumpSnapshotThreshold = 100
    // Keep in sync with ReadingDocument.recordPositionSnapshot
    private let historyDedupeWindow = 50
    private let historyCap = 10
    
    // MARK: - Navigation Properties
    @Published var navigationPoints: [NavigationPoint] = [] {
        didSet { rebuildChapterBreaks() }
    }

    // MARK: - Chapter Breaks
    /// The title card on screen between two chapters, nil the rest of the
    /// time. While it shows, `currentIndex` sits on the new chapter's first
    /// word and `currentWord` still holds the old chapter's last word.
    @Published private(set) var chapterBreak: ChapterBreak?
    private(set) var chapterBreaks: [Int: ChapterBreak] = [:]
    /// Sorted start indices of `chapterBreaks`: where the peek wheel draws
    /// its chapter dividers, so the wheel and the title card agree.
    private(set) var chapterBreakStarts: [Int] = []
    /// How much longer than usual the last word of a chapter stays up.
    private let chapterEndHoldMs: Double = 450
    /// Extra time for a chapter's first word: the stretch while it's still
    /// hidden behind the card's fade-out, plus a short anchor beat (about
    /// half a word) so the eye settles before the rhythm picks up.
    private var chapterStartHoldMs: Double {
        let anchorMs = min(160, max(80, 0.5 * 60_000 / max(1, wordsPerMinute)))
        return ChapterBreak.wordRevealDelay * 1000 + anchorMs
    }
    private var holdNextWord = false

    private func rebuildChapterBreaks() {
        chapterBreaks = ChapterBreak.plan(points: navigationPoints, paragraphs: paragraphs)
        chapterBreakStarts = chapterBreaks.keys.sorted()
    }
    @Published var currentNavigationPoint: NavigationPoint?
    
    // MARK: - Word Layout Data
    struct WordLayoutData: Equatable {
        let word: String
        let fontSize: CGFloat
        let orpOffset: CGFloat
    }
    
    // MARK: - Sliding Window Virtualization
    // For very large documents (1M+ words), we only keep a window of words in memory
    private let windowRadius = 2500  // 2500 words before + 2500 words after = 5000 total (Aggressive Preloading)
    @Published var windowStartIndex: Int = 0
    @Published var visibleLayoutData: [WordLayoutData] = []
    
    // Font settings for lazy computation
    private var fontName: String = "EBGaramond-Regular"
    private var fontSizeMultiplier: CGFloat = 1.0
    
    // MARK: - Raw Word Storage (strings only, minimal memory)
    @Published var words: [String] = []
    @Published var originalText: String = ""
    @Published var wordRanges: [Range<String.Index>] = []

    // Paragraph boundaries over `words` — single source of truth for reading
    // mode. Produced by the same tokenization pass as `words`, so paragraph
    // word indices can never drift from RSVP's indices.
    @Published var paragraphs: [ParagraphTokenization] = [] {
        didSet {
            rebuildChapterBreaks()
            rebuildParagraphEnds()
            rebuildSceneBreaks()
        }
    }

    // MARK: - Scene Breaks
    /// Word index of each scene-break paragraph ("* * *", ". . .") → the
    /// first index of its run, so break lines in a row count as one break.
    private var sceneBreakRuns: [Int: Int] = [:]

    private func rebuildSceneBreaks() {
        var runs: [Int: Int] = [:]
        for paragraph in paragraphs
        where !paragraph.isEmpty && paragraph.wordCount == 1
            && TextTokenizer.isSceneBreak(paragraph: paragraph.paragraphText) {
            let index = paragraph.wordStartIndex
            runs[index] = runs[index - 1] ?? index
        }
        sceneBreakRuns = runs
    }

    /// Set while the current word is a scene break: the start of its run, so
    /// the mark animates once per break, not once per line of it.
    var sceneBreakID: Int? { sceneBreakRuns[currentIndex] }

    /// How long a scene break holds, from the last word leaving to the next
    /// word: under a second (0.8 s at 300 wpm), a touch longer when reading
    /// slowly. Long enough to register as a reset, short enough not to stall.
    /// The mark times its own fade-out from this.
    var sceneBreakSeconds: Double {
        min(1.0, max(0.75, 0.6 + 60.0 / wordsPerMinute))
    }

    // MARK: - Paragraph Ends
    /// Last word index of each paragraph → that paragraph's word count.
    private var paragraphEnds: [Int: Int] = [:]
    /// Paragraphs this short (quick back-and-forth) get half the beat.
    private let shortParagraphWords = 10

    private func rebuildParagraphEnds() {
        var ends: [Int: Int] = [:]
        ends.reserveCapacity(paragraphs.count)
        for paragraph in paragraphs where !paragraph.isEmpty && paragraph.wordCount > 0 {
            ends[paragraph.wordStartIndex + paragraph.wordCount - 1] = paragraph.wordCount
        }
        paragraphEnds = ends
    }

    /// A light extra beat on a paragraph's last word, on top of its
    /// punctuation pause, so a new paragraph reads as one without breaking
    /// the flow. Only after a finished sentence (a page break mid-sentence
    /// gets nothing), and not where a speaker change already pauses or a
    /// chapter break takes over.
    private func paragraphEndBeatMs(for word: String, dialogueMs: Double) -> Double {
        guard let count = paragraphEnds[currentIndex],
              chapterBreaks[currentIndex + 1] == nil,
              dialogueMs == 0,
              TextTokenizer.endsSentence(word) else { return 0 }
        // About one extra word's time: felt, but well short of a stop.
        let beat = max(120, 60000.0 / wordsPerMinute)
        return count < shortParagraphWords ? beat * 0.5 : beat
    }
    
    private var timer: Timer?
    private var lastReadingSaveTime: Date = .distantPast

    // MARK: - Constants
    let minWPM: Double = 100
    let maxWPM: Double = 1000
    
    // MARK: - Computed Properties
    var totalWords: Int {
        words.count
    }
    
    var intervalMs: Double {
        return 60000.0 / wordsPerMinute
    }
    
    // Window info for gesture-based scrolling
    var windowEndIndex: Int {
        min(windowStartIndex + visibleLayoutData.count, words.count)
    }
    
    // Navigation computed properties
    var currentSectionLabel: String {
        currentSectionLabel(at: currentIndex) ?? ""
    }
    
    func currentSectionLabel(at index: Int) -> String? {
        guard !navigationPoints.isEmpty else {
            let pageNum = PageChunker.pageNumber(for: index)
            let totalPages = PageChunker.pageCount(for: words.count)
            return "Page \(pageNum) of \(totalPages)"
        }
        
        let point = navigationPoints.first { $0.contains(wordIndex: index) }
        
        if let current = point {
            if current.type == .chapter {
                return current.title
            } else if let idx = navigationPoints.firstIndex(where: { $0.id == current.id }) {
                return "Page \(idx + 1) of \(navigationPoints.count)"
            }
        }
        return nil
    }
    
    var isFirstSection: Bool {
        guard let current = currentNavigationPoint,
              let index = navigationPoints.firstIndex(where: { $0.id == current.id }) else {
            return currentIndex == 0
        }
        return index == 0
    }
    
    var isLastSection: Bool {
        guard let current = currentNavigationPoint,
              let index = navigationPoints.firstIndex(where: { $0.id == current.id }) else {
            return currentIndex >= words.count - 1
        }
        return index == navigationPoints.count - 1
    }
    
    // Percentage formatting
    var bookProgressPercentage: Int {
        if totalWords == 0 { return 0 }
        return Int((Double(currentIndex + 1) / Double(totalWords)) * 100)
    }
    
    var chapterProgressPercentage: Int {
        let defaultPercent = bookProgressPercentage
        
        guard !navigationPoints.isEmpty, let current = currentNavigationPoint else {
            return defaultPercent // Fallback if no true chapters
        }
        
        // Find the index of the current navigation point
        if let currentIdx = navigationPoints.firstIndex(where: { $0.id == current.id }) {
            let chapterStart = current.wordStartIndex
            var chapterEnd = totalWords
            
            // If there's a next point, the chapter ends right before it
            if currentIdx < navigationPoints.count - 1 {
                chapterEnd = navigationPoints[currentIdx + 1].wordStartIndex
            }
            
            let chapterLength = chapterEnd - chapterStart
            if chapterLength <= 0 { return 100 } // Safety
            
            let wordsReadInChapter = (currentIndex + 1) - chapterStart
            
            // Calculate percentage and clamp between 0 and 100
            let percentage = Int((Double(wordsReadInChapter) / Double(chapterLength)) * 100)
            return max(0, min(100, percentage))
        }
        
        return defaultPercent
    }
    
    // MARK: - Debug
    let id = UUID()
    
    // MARK: - Initialization
    init() {}
    
    // MARK: - Public Methods
    
    /// Load text with sliding window virtualization (best for large documents)
    func loadText(_ text: String, startingAt index: Int = 0,
                  fontName: String = "EBGaramond-Regular",
                  fontSizeMultiplier: CGFloat = 1.0) {
        self.fontName = fontName
        self.fontSizeMultiplier = fontSizeMultiplier
        self.originalText = text
        self.raritySeenCounts = [:]
        self.pacingSpentEMA = 0
        updateDocumentLanguage(for: text)

        // Tokenize (this is relatively fast even for large docs)
        let tokenized = TextTokenizer.tokenizeParagraphs(text)
        self.words = tokenized.words
        self.paragraphs = tokenized.paragraphs
        
        // Skip range calculation for very large documents (saves memory)
        // Ranges are only needed for paragraph highlighting which we're not using in windowed mode
        if words.count < 100000 {
            var ranges: [Range<String.Index>] = []
            var searchStartIndex = text.startIndex
            for word in words {
                if let range = text.range(of: word, options: .literal, range: searchStartIndex..<text.endIndex) {
                    ranges.append(range)
                    searchStartIndex = range.upperBound
                }
            }
            self.wordRanges = ranges
        } else {
            self.wordRanges = []
        }
        
        // Set initial state
        currentIndex = min(index, max(0, words.count - 1))
        currentWord = words.isEmpty ? "" : words[currentIndex]
        isInsideDialogue = TextTokenizer.dialogueState(at: currentIndex, in: words)
        updateProgress()
        
        // Initialize the visible window around the starting position
        updateWindow(around: currentIndex)
    }
    
    /// Async version for UI responsiveness during initial load
    func loadTextAsync(_ text: String, startingAt index: Int = 0,
                       fontName: String = "EBGaramond-Regular",
                       fontSizeMultiplier: CGFloat = 1.0,
                       onComplete: (() -> Void)? = nil) {
        isLoading = true
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let tokenized = TextTokenizer.tokenizeParagraphs(text)

            DispatchQueue.main.async {
                guard let self = self else { return }
                self.fontName = fontName
                self.fontSizeMultiplier = fontSizeMultiplier
                self.originalText = text
                self.raritySeenCounts = [:]
                self.pacingSpentEMA = 0
                self.updateDocumentLanguage(for: text)
                self.words = tokenized.words
                self.paragraphs = tokenized.paragraphs
                self.wordRanges = [] // Skip ranges for async load (large docs)
                
                self.currentIndex = min(index, max(0, self.words.count - 1))
                self.currentWord = self.words.isEmpty ? "" : self.words[self.currentIndex]
                self.isInsideDialogue = TextTokenizer.dialogueState(at: self.currentIndex, in: self.words)
                self.updateProgress()
                self.updateWindow(around: self.currentIndex)
                
                self.isLoading = false
                onComplete?()
            }
        }
    }
    
    /// Update the visible window of layout data around a center index
    func updateWindow(around centerIndex: Int) {
        let start = max(0, centerIndex - windowRadius)
        let end = min(words.count, centerIndex + windowRadius)
        
        // Only recompute if window actually moved significantly
        let currentCenter = windowStartIndex + visibleLayoutData.count / 2
        let moved = abs(centerIndex - currentCenter)
        
        // Threshold: only update if we moved more than 50 words from center
        // This prevents constant recomputation during small scrolls
        if !visibleLayoutData.isEmpty && moved < 50 && start >= windowStartIndex && end <= windowEndIndex {
            return
        }
        
        windowStartIndex = start
        
        // Compute layout data only for the visible window
        let cache = FontMetricsCache.shared
        visibleLayoutData = (start..<end).map { i in
            let word = words[i]
            let baseFontSize = WordDisplayView.fontSize(for: word)
            let fontSize = baseFontSize * fontSizeMultiplier
            let orpOffset = cache.orpOffset(for: word, fontName: fontName, fontSize: fontSize)
            return WordLayoutData(word: word, fontSize: fontSize, orpOffset: orpOffset)
        }
    }
    
    /// Get layout data for a specific word index (computes on-demand if needed)
    func layoutData(at index: Int) -> WordLayoutData? {
        guard index >= 0 && index < words.count else { return nil }
        
        // Check if it's in the current window
        let windowIndex = index - windowStartIndex
        if windowIndex >= 0 && windowIndex < visibleLayoutData.count {
            return visibleLayoutData[windowIndex]
        }
        
        // Not in window - compute on-demand
        let word = words[index]
        let baseFontSize = WordDisplayView.fontSize(for: word)
        let fontSize = baseFontSize * fontSizeMultiplier
        let orpOffset = FontMetricsCache.shared.orpOffset(for: word, fontName: fontName, fontSize: fontSize)
        return WordLayoutData(word: word, fontSize: fontSize, orpOffset: orpOffset)
    }
    
    /// Check if an index is the current word
    func isCurrent(_ index: Int) -> Bool {
        index == currentIndex
    }
    
    // MARK: - Playback Controls
    
    func play() {
        guard !words.isEmpty else { return }
        isPlaying = true
        // Resuming from a paused title card goes straight into the chapter.
        if chapterBreak != nil {
            finishChapterBreak()
            return
        }
        scheduleNextWord()
    }

    /// Tapping the title card: start the chapter now instead of waiting.
    func skipChapterBreak() {
        guard chapterBreak != nil else { return }
        timer?.invalidate()
        timer = nil
        finishChapterBreak()
    }

    /// Takes the card down and, if playing, starts on the chapter's first
    /// word after its heading.
    private func finishChapterBreak() {
        guard let shown = chapterBreak else { return }
        chapterBreak = nil
        if currentIndex == shown.startIndex, shown.resumeIndex < words.count {
            currentIndex = shown.resumeIndex
            lastSequentialIndex = currentIndex - 1
            updateProgress()
            updateWindow(around: currentIndex)
        }
        holdNextWord = true
        if isPlaying { scheduleNextWord() }
    }
    
    func pause() {
        let wasPlaying = isPlaying
        isPlaying = false
        timer?.invalidate()
        timer = nil
        // A pause ends a "reading run" — resuming starts a fresh 200-word count
        resetSustainedReadingTracking()

        // Trigger save when paused
        if wasPlaying {
            onProgressUpdate?(currentIndex, wordsPerMinute)
        }
    }
    
    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }
    
    func reset() {
        let departureIndex = pendingDepartureIndex ?? currentIndex
        pendingDepartureIndex = nil
        pause()
        if departureIndex > jumpSnapshotThreshold {
            recordSnapshot(at: departureIndex, kind: .jumpDeparture)
        }
        resetSustainedReadingTracking()
        currentIndex = 0
        currentWord = words.first ?? ""
        scrollResetID = UUID() // Force ScrollView reconstruction
        updateProgress()
        updateWindow(around: 0)
        onProgressUpdate?(currentIndex, wordsPerMinute)
    }
    
    func skipForward(by count: Int = 10) {
        let newIndex = min(currentIndex + count, words.count - 1)
        goToIndex(newIndex)
    }
    
    func skipForward(seconds: Double) {
        let wordsPerSecond = wordsPerMinute / 60.0
        let wordsToSkip = max(1, Int(wordsPerSecond * seconds))
        skipForward(by: wordsToSkip)
    }
    
    func skipBackward(by count: Int = 10) {
        let newIndex = max(currentIndex - count, 0)
        goToIndex(newIndex)
    }
    
    func skipBackward(seconds: Double) {
        let wordsPerSecond = wordsPerMinute / 60.0
        let wordsToSkip = max(1, Int(wordsPerSecond * seconds))
        skipBackward(by: wordsToSkip)
    }
    
    func word(at index: Int) -> String {
        guard index >= 0 && index < words.count else { return "" }
        return words[index]
    }
    
    func goToIndex(_ index: Int) {
        let wasPlaying = isPlaying
        if wasPlaying {
            pause()
        }
        let target = max(0, min(index, words.count - 1))
        let departureIndex = pendingDepartureIndex ?? currentIndex
        pendingDepartureIndex = nil
        if abs(target - departureIndex) > jumpSnapshotThreshold {
            recordSnapshot(at: departureIndex, kind: .jumpDeparture)
        }
        resetSustainedReadingTracking()

        currentIndex = target
        if currentIndex < words.count {
            currentWord = words[currentIndex]
            // Checking just the landing word leaves the toggle stale when it
            // carries no quote — reconstruct from position instead.
            isInsideDialogue = TextTokenizer.dialogueState(at: currentIndex, in: words)
        }
        updateProgress()
        updateWindow(around: currentIndex)
        checkAndTriggerFigure(at: currentIndex)
        externalNavigationID = UUID()
    }

    /// Lightweight update that doesn't trigger window re-computation
    /// Used during scrolling to keep the index in sync without lag
    func updateIndexOnly(_ index: Int) {
        currentIndex = max(0, min(index, words.count - 1))
        if currentIndex < words.count {
            currentWord = words[currentIndex]
        }
        updateProgress()
    }

    /// Lightweight update for reading mode scroll tracking.
    /// Updates currentIndex, progress, and currentNavigationPoint (efficiently).
    /// Debounced save ensures position persists without disk thrash.
    func updateIndexForReading(_ index: Int, forceSave: Bool = false) {
        let clamped = max(0, min(index, words.count - 1))

        let indexChanged = clamped != currentIndex
        if indexChanged {
            currentIndex = clamped
            if words.isEmpty {
                progress = 0
            } else {
                progress = Double(currentIndex) / Double(words.count)
            }

            // Efficient navigation point update: check current first, then neighbors, then full scan
            if let current = currentNavigationPoint, current.contains(wordIndex: clamped) {
                // Still in same section — no update needed
            } else if let current = currentNavigationPoint,
                      let idx = navigationPoints.firstIndex(where: { $0.id == current.id }) {
                if idx + 1 < navigationPoints.count && navigationPoints[idx + 1].contains(wordIndex: clamped) {
                    currentNavigationPoint = navigationPoints[idx + 1]
                } else if idx - 1 >= 0 && navigationPoints[idx - 1].contains(wordIndex: clamped) {
                    currentNavigationPoint = navigationPoints[idx - 1]
                } else {
                    currentNavigationPoint = navigationPoints.first { $0.contains(wordIndex: clamped) }
                }
            } else {
                currentNavigationPoint = navigationPoints.first { $0.contains(wordIndex: clamped) }
            }
        }

        // Save logic: forceSave always triggers (even if index unchanged),
        // otherwise debounce to every 0.5 seconds during active scrolling
        if forceSave {
            lastReadingSaveTime = Date()
            onProgressUpdate?(currentIndex, wordsPerMinute)
        } else if indexChanged {
            let now = Date()
            if now.timeIntervalSince(lastReadingSaveTime) >= 0.5 {
                lastReadingSaveTime = now
                onProgressUpdate?(currentIndex, wordsPerMinute)
            }
        }
    }
    
    // MARK: - Private Methods

    /// How many times each rare word has been displayed in this document.
    /// Feeds the smart-pacing familiarity decay: a rare word earns a full
    /// pause on first sight, none by its sixth. Persisted per document via
    /// seedRarityFamiliarity/rarityFamiliaritySnapshot; counts are capped
    /// so long books don't accumulate meaninglessly large values.
    private var raritySeenCounts: [String: Int] = [:]
    private static let raritySeenCap = 12

    /// Current counts, for persisting into ReadingDocument.
    var rarityFamiliaritySnapshot: [String: Int] { raritySeenCounts }

    /// Restore familiarity from a document's persisted counts, gently faded
    /// by time away — like real memory: after a week, a learned word drops
    /// to a ~35% pause; it never fades below a count of 2 (60% pause), and
    /// words seen only once keep their full pause. Call after loadText,
    /// which resets the counts.
    func seedRarityFamiliarity(_ counts: [String: Int], lastReadDate: Date?) {
        guard !counts.isEmpty else { return }
        var faded = counts
        if let last = lastReadDate {
            let days = Date().timeIntervalSince(last) / 86_400
            if days >= 7 {
                let halvings = days >= 30 ? 2 : 1
                faded = counts.mapValues { max(min($0, 2), $0 >> halvings) }
            }
        }
        raritySeenCounts = faded
    }

    /// Detected document language ("en", "tr", ...) and the matching device
    /// spell-check dictionary ("en_US", ...). When no dictionary matches,
    /// rarity pauses are disabled for the document rather than checked
    /// against the wrong language; length pauses still apply.
    private var documentLanguageCode: String?
    private var spellCheckLanguage: String?

    private func updateDocumentLanguage(for text: String) {
        documentLanguageCode = TextTokenizer.detectLanguage(of: text)
        spellCheckLanguage = TextTokenizer.spellCheckLanguage(matching: documentLanguageCode)
        if documentLanguageCode?.hasPrefix("en") == true {
            TextTokenizer.prepareZipfTable()
        }
    }

    /// Smoothed smart-pacing *demand* in ms per word (EMA over roughly the
    /// last 25 words), measured before the budget scale so the guard
    /// converges applied spend to the budget rather than overshooting.
    private var pacingSpentEMA: Double = 0

    /// Extra ms for rare and long words (smart pacing). Counts the rare-word
    /// sighting as a side effect, so call it exactly once per displayed word.
    ///
    /// Budget guard: in jargon-dense text (technical PDFs) most words are
    /// "rare" and the extras would compound into a lower effective WPM. Once
    /// the rolling spend exceeds ~7% of the base interval, new extras scale
    /// down proportionally — with a floor so first-sight rare words never
    /// vanish entirely. Plain stretches let the budget recover.
    private func smartPacingDelayMs(for word: String) -> Double {
        guard SettingsManager.shared.smartPacing else { return 0 }
        var extra = TextTokenizer.lengthDelay(for: word, wpm: wordsPerMinute)
        if let language = spellCheckLanguage,
           let key = TextTokenizer.rarityKey(for: word, languageCode: documentLanguageCode) {
            // English documents get graded weights from the Zipf table;
            // other languages (and English before the table loads) keep the
            // binary dictionary signal.
            let weight: Double
            if documentLanguageCode?.hasPrefix("en") == true,
               let graded = TextTokenizer.gradedRarityWeight(key, language: language) {
                weight = graded
            } else {
                weight = TextTokenizer.isRareWord(key, language: language) ? 1.0 : 0.0
            }
            if weight >= 0.05 {
                let count = raritySeenCounts[key, default: 0]
                raritySeenCounts[key] = min(count + 1, Self.raritySeenCap)
                extra += TextTokenizer.rarityDelay(wpm: wordsPerMinute, seenCount: count) * weight
            }
        }
        extra *= SettingsManager.shared.smartPacingIntensity.multiplier

        let budgetPerWord = (60000.0 / wordsPerMinute) * 0.07
        let scale = pacingSpentEMA <= budgetPerWord
            ? 1.0
            : max(0.25, budgetPerWord / pacingSpentEMA)
        pacingSpentEMA += 0.04 * (extra - pacingSpentEMA)
        return extra * scale
    }

    private func scheduleNextWord() {
        guard isPlaying, currentIndex < words.count else {
            if currentIndex >= words.count {
                pause()
            }
            return
        }
        
        let word = words[currentIndex]
        currentWord = word
        updateDialogueState(for: word)

        // A scene break holds on its mark; earlier lines of a run pass
        // straight on so the whole run is one break.
        let delay: Double
        if let run = sceneBreakRuns[currentIndex] {
            delay = sceneBreakRuns[currentIndex + 1] == run ? 0.01 : sceneBreakSeconds
        } else {
            delay = wordDelaySeconds(for: word)
        }

        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            self?.advanceToNextWord()
        }
    }

    private func wordDelaySeconds(for word: String) -> Double {
        let nextWord = currentIndex + 1 < words.count ? words[currentIndex + 1] : nil
        let pauseMs = TextTokenizer.pauseDelay(for: word, wpm: wordsPerMinute)
        let dialogueMs = TextTokenizer.dialogueTransitionDelay(currentWord: word, nextWord: nextWord, wpm: wordsPerMinute)
        let pacingMs = smartPacingDelayMs(for: word)
        // The last word of a chapter lingers so the ending can land.
        var holdMs = chapterBreaks[currentIndex + 1] != nil ? chapterEndHoldMs : 0
        holdMs += paragraphEndBeatMs(for: word, dialogueMs: dialogueMs)
        if holdNextWord {
            holdMs += chapterStartHoldMs
            holdNextWord = false
        }
        return (pauseMs + dialogueMs + pacingMs + holdMs) / 1000.0
    }

    private func advanceToNextWord() {
        currentIndex += 1
        trackSequentialReading(newIndex: currentIndex)
        updateProgress()
        
        // Check if a figure should be shown at this index (auto-popup + auto-pause)
        let newlyTriggered = checkAndTriggerFigure(at: currentIndex)
        if newlyTriggered {
            pause()
            return  // Stop advancing — user will resume manually
        }

        // Tutorial checkpoint gate — pauses with the previous word still
        // displayed. Unlike figures, gates are one-shot and never re-arm.
        if let gate = shouldAdvance, !gate(currentIndex) {
            pause()
            return
        }

        // A new chapter: show its title card, then carry on by itself.
        if let upcoming = chapterBreaks[currentIndex] {
            chapterBreak = upcoming
            onProgressUpdate?(currentIndex, wordsPerMinute)
            timer = Timer.scheduledTimer(withTimeInterval: upcoming.displaySeconds,
                                         repeats: false) { [weak self] _ in
                self?.finishChapterBreak()
            }
            return
        }

        // Checkpoint every 50 words
        if currentIndex % 50 == 0 {
            onProgressUpdate?(currentIndex, wordsPerMinute)
        }
        
        // Update window periodically during playback
        if currentIndex % 50 == 0 {
            updateWindow(around: currentIndex)
        }
        
        scheduleNextWord()
    }

    /// Track whether the reader is currently inside dialogue (between opening and closing quotes)
    private func updateDialogueState(for word: String) {
        if TextTokenizer.containsClosingQuote(word) {
            isInsideDialogue = false
        } else if TextTokenizer.containsOpeningQuote(word) {
            isInsideDialogue = true
        }
    }

    private func updateProgress() {
        if words.isEmpty {
            progress = 0
        } else {
            progress = Double(currentIndex) / Double(words.count)
        }
        // Update current navigation point
        currentNavigationPoint = navigationPoints.first { $0.contains(wordIndex: currentIndex) }
    }
    
    // MARK: - Navigation Methods
    
    /// Set navigation points for the document
    func setNavigationPoints(_ points: [NavigationPoint]) {
        self.navigationPoints = points
        currentNavigationPoint = navigationPoints.first { $0.contains(wordIndex: currentIndex) }
    }

    // MARK: - Position History Methods

    /// Seed the live history from the loaded document
    func setPositionHistory(_ history: [PositionSnapshot]) {
        positionHistory = history
    }

    /// Records a `.jumpDeparture` snapshot for a reading-mode scroll session
    /// that ended far from where it started. The caller (NormalReadingView)
    /// compares the session delta against `jumpSnapshotThreshold`.
    func recordReadingJumpSnapshot(departureIndex: Int) {
        recordSnapshot(at: departureIndex, kind: .jumpDeparture)
    }

    /// Explicitly mark `index` as the departure point for the next jump.
    /// Used by callers (like scrub-start) where currentIndex will be mutated
    /// by intermediate lightweight updates before goToIndex is called.
    func markDepartureForNextJump(_ index: Int) {
        pendingDepartureIndex = index
    }

    /// ~8-word snippet starting at `index`, for display in history rows
    private func snippet(at index: Int) -> String {
        guard index >= 0, index < words.count else { return "" }
        let end = min(index + 8, words.count)
        return words[index..<end].map { RaisedText.displayed($0, showMarkers: false) }.joined(separator: " ")
    }

    /// Record a snapshot into the live history (same dedupe/cap as
    /// ReadingDocument.recordPositionSnapshot) and forward it for persistence.
    private func recordSnapshot(at index: Int, kind: PositionSnapshot.Kind) {
        guard index >= 0, index < words.count else { return }
        let snap = PositionSnapshot(
            wordIndex: index,
            kind: kind,
            sectionLabel: currentSectionLabel(at: index),
            snippet: snippet(at: index)
        )
        positionHistory.removeAll { abs($0.wordIndex - snap.wordIndex) < historyDedupeWindow }
        positionHistory.insert(snap, at: 0)
        if positionHistory.count > historyCap {
            positionHistory = Array(positionHistory.prefix(historyCap))
        }
        onSnapshotRecorded?(snap)
    }

    /// Called on every forward playback tick. Records a reading-checkpoint
    /// snapshot after ~200 words of continuous forward reading, so genuine
    /// reading progress survives even if the user later reads from a wrong spot.
    private func trackSequentialReading(newIndex: Int) {
        if let last = lastSequentialIndex, newIndex == last + 1 {
            wordsReadSinceLastCheckpoint += 1
        } else {
            wordsReadSinceLastCheckpoint = 1
        }
        lastSequentialIndex = newIndex

        if wordsReadSinceLastCheckpoint >= 200 {
            // Snapshot the START of the run — that's where a lost user wants to return
            recordSnapshot(at: max(0, newIndex - wordsReadSinceLastCheckpoint), kind: .readingCheckpoint)
            wordsReadSinceLastCheckpoint = 0  // re-arm; dedupe window prevents spam
        }
    }

    private func resetSustainedReadingTracking() {
        wordsReadSinceLastCheckpoint = 0
        lastSequentialIndex = nil
    }
    
    // MARK: - Playback Gate

    /// Optional external gate — the playback loop asks this closure before
    /// advancing past a given index; returning false pauses instead. Nil (the
    /// default) means always advance, so normal documents are unaffected.
    /// Used by TutorialController for the gated first-run tutorial.
    var shouldAdvance: ((Int) -> Bool)? = nil

    // MARK: - Figure Annotations

    @Published var figureAnnotations: [FigureAnnotation] = []
    
    /// Set when reading crosses a figure's word index for the first time (auto-popup trigger)
    @Published var figureToShow: FigureAnnotation? = nil
    
    /// IDs of figures the user has explicitly dismissed — won't auto-show again
    /// unless the reader navigates back before the figure's word index
    private var dismissedFigureIds: Set<UUID> = []
    
    /// Last index at which we checked for a new figure (avoids re-triggering)
    private var lastFigureTriggerIndex: Int = -1
    
    func setFigureAnnotations(_ figures: [FigureAnnotation]) {
        self.figureAnnotations = figures
        dismissedFigureIds = []
        lastFigureTriggerIndex = -1
        figureToShow = nil
    }
    
    /// Trigger a specific figure to show manually (e.g. from a menu).
    func showKnownFigure(_ figure: FigureAnnotation) {
        pause()
        figureToShow = figure
    }
    
    /// Call this when the user explicitly dismisses the figure overlay
    func dismissCurrentFigure() {
        if let f = figureToShow {
            dismissedFigureIds.insert(f.id)
        }
        figureToShow = nil
    }
    
    /// Check if a new figure should be shown at the current word index.
    /// Called from the timer loop so figures pop up the moment reading reaches them.
    /// Returns `true` if it newly triggered a figure to pull up (so the reader should pause).
    @discardableResult
    private func checkAndTriggerFigure(at index: Int) -> Bool {
        guard !figureAnnotations.isEmpty else { return false }
        // Don't re-check the same index
        guard index != lastFigureTriggerIndex else { return false }
        lastFigureTriggerIndex = index
        
        var newlyTriggered = false
        
        // Find a figure whose wordIndex we just crossed (within a small look-behind window)
        let lookBehind = 5
        for figure in figureAnnotations {
            let wi = figure.wordIndex
            guard wi > 0 else { continue }
            // Trigger when we first arrive at or just past the figure's word index
            if index >= wi && index <= wi + lookBehind {
                if !dismissedFigureIds.contains(figure.id) {
                    if figureToShow?.id != figure.id {
                        figureToShow = figure
                        newlyTriggered = true
                    }
                }
            }
            // If we navigated back before a dismissed figure, un-dismiss it
            if index < wi {
                dismissedFigureIds.remove(figure.id)
            }
        }
        
        return newlyTriggered
    }
    
    /// Jump to the next section (chapter/page)
    @discardableResult
    func jumpToNextSection() -> Bool {
        guard !navigationPoints.isEmpty else { return false }
        
        if let current = currentNavigationPoint,
           let currentIdx = navigationPoints.firstIndex(where: { $0.id == current.id }),
           currentIdx < navigationPoints.count - 1 {
            var nextIdx = currentIdx + 1
            // Sitting on a heading-only group entry ("PART II"): its first
            // chapter is only a few words away — go to the chapter after it.
            if isTinyGroupHeader(currentIdx), nextIdx + 1 < navigationPoints.count {
                nextIdx += 1
            }
            goToIndex(navigationPoints[nextIdx].wordStartIndex)
            return true
        }
        return false
    }

    /// A navigation point that only holds a heading (e.g. "PART I") and heads
    /// deeper entries — not a place to stop when stepping between chapters.
    private func isTinyGroupHeader(_ idx: Int) -> Bool {
        guard idx + 1 < navigationPoints.count else { return false }
        let point = navigationPoints[idx]
        return point.wordCount < ChapterCleaner.minWords
            && (navigationPoints[idx + 1].level ?? 1) > (point.level ?? 1)
    }
    
    /// Jump to the previous section (chapter/page)
    @discardableResult
    func jumpToPreviousSection() -> Bool {
        guard !navigationPoints.isEmpty else { return false }
        
        if let current = currentNavigationPoint,
           let currentIdx = navigationPoints.firstIndex(where: { $0.id == current.id }) {
            // If we're past the start of current chapter, go to its start
            if currentIndex > current.wordStartIndex + 10 {
                goToIndex(current.wordStartIndex)
                return true
            }
            // Otherwise go to previous chapter
            if currentIdx > 0 {
                var prevIdx = currentIdx - 1
                // Step over a heading-only group entry to the previous chapter.
                if isTinyGroupHeader(prevIdx), prevIdx > 0 {
                    prevIdx -= 1
                }
                goToIndex(navigationPoints[prevIdx].wordStartIndex)
                return true
            }
        }
        return false
    }
    
    /// Jump to a specific navigation point
    func jumpToNavigationPoint(_ point: NavigationPoint) {
        goToIndex(point.wordStartIndex)
    }
}
